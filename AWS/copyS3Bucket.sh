#!/usr/bin/env bash
set -euo pipefail

# Copy ALL objects from one S3 bucket (optionally restricted to a prefix) to another.
# This performs a full copy (overwriting destination objects unconditionally) rather than a sync.
# Assumes: Buckets are NOT versioned (requirement given) and destination already exists.
# Region is fixed to ap-southeast-2.
# Integrity Verification (optional):
#   Set VERIFY=1 to compare source/destination object counts (and report missing/extra keys).
#   Set VERIFY_ETAG=1 to additionally compare ETags for keys present in both (NOTE: multipart uploads have non-MD5 ETags and may appear as mismatches).
#   Set MAX_REPORT=<N> to limit how many detailed mismatch/missing/extra lines are echoed (default 20).
#
# Usage:
#   copy_s3_bucket.sh <source-bucket> <destination-bucket> [prefix]
#   copy_s3_bucket.sh -h|--help
#
# Features:
#   - Optional prefix (copies only that subtree, preserving same key paths)
#   - Overwrites any existing destination keys
#   - DRY_RUN=1 environment variable for a dry run (uses aws --dryrun)
#   - Bucket existence validation
#   - Optional integrity verification (counts + optional ETag)
#
# Exit codes:
#   1 usage error
#   2 source == destination
#   3 source bucket missing/inaccessible
#   4 destination bucket missing/inaccessible
#   5 copy failure
#   6 verification failure (counts mismatch, missing/extra keys, or ETag mismatches when requested)
#
# Edge considerations:
#   Keys containing tabs would break the TSV join (rare for S3; if you ever need to handle exotic keys, we could switch to null-delimited JSON processing).
#   Very large buckets: Verification doubles listing time and memory for the key lists; we can switch to streaming diff if needed later.
#   Multipart uploads: ETags not a pure MD5; mismatches may be benign if source/dest chunking differs.
#
# Examples:
#   ./copy_s3_bucket.sh my-src-bucket my-dst-bucket
#   ./copy_s3_bucket.sh my-src-bucket my-dst-bucket some/prefix/
#   DRY_RUN=1 VERIFY=1 ./copy_s3_bucket.sh my-src-bucket my-dst-bucket
#   VERIFY=1 VERIFY_ETAG=1 ./copy_s3_bucket.sh my-src-bucket my-dst-bucket

REGION="ap-southeast-2"

usage() {
  cat <<USAGE >&2
Usage: $0 <source-bucket> <destination-bucket> [prefix]
       $0 -h|--help

Copies ALL (non-versioned) objects from source to destination, overwriting any existing ones.
Region: ${REGION}
Environment:
  DRY_RUN=1       Perform a dry run (no changes)
  VERIFY=1        Verify object counts & report missing/extra keys
  VERIFY_ETAG=1   Verify counts AND compare ETags (implies VERIFY)
  MAX_REPORT=N    Max lines of detailed diff output (default 20)

Exit codes:
  1 usage error | 2 same buckets | 3 source inaccessible | 4 destination inaccessible | 5 copy failure | 6 verification failure
Examples:
  $0 src-bucket dst-bucket
  DRY_RUN=1 $0 src-bucket dst-bucket a/prefix/
  VERIFY=1 $0 src-bucket dst-bucket
  VERIFY=1 VERIFY_ETAG=1 $0 src-bucket dst-bucket
USAGE
  exit 1
}

# Accept help early
if [[ ${1:-} == "-h" || ${1:-} == "--help" ]]; then
  usage
fi

SRC_BUCKET="${1:-}"; DST_BUCKET="${2:-}"; PREFIX="${3:-}";
[[ -z "$SRC_BUCKET" || -z "$DST_BUCKET" ]] && usage
[[ "$SRC_BUCKET" == "$DST_BUCKET" ]] && { echo "Source and destination must differ." >&2; exit 2; }

# Bucket existence checks
if ! aws --region "$REGION" s3api head-bucket --bucket "$SRC_BUCKET" 2>/dev/null; then
  echo "Source bucket '$SRC_BUCKET' not accessible in region $REGION" >&2
  exit 3
fi
if ! aws --region "$REGION" s3api head-bucket --bucket "$DST_BUCKET" 2>/dev/null; then
  echo "Destination bucket '$DST_BUCKET' not accessible in region $REGION" >&2
  exit 4
fi

# Build URIs
if [[ -n "$PREFIX" ]]; then
  CLEAN_PREFIX="${PREFIX#/}"
  SRC_URI="s3://$SRC_BUCKET/$CLEAN_PREFIX"
  DST_URI="s3://$DST_BUCKET/$CLEAN_PREFIX"
else
  SRC_URI="s3://$SRC_BUCKET"
  DST_URI="s3://$DST_BUCKET"
fi

ARGS=(--region "$REGION" --recursive --only-show-errors)
[[ "${DRY_RUN:-}" == "1" ]] && ARGS+=(--dryrun)

START_TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
echo "Region : $REGION" >&2
echo "Source : $SRC_URI" >&2
echo "Dest   : $DST_URI" >&2
[[ "${DRY_RUN:-}" == "1" ]] && echo "Mode   : DRY RUN" >&2
[[ "${VERIFY_ETAG:-}" == "1" && "${VERIFY:-}" != "1" ]] && VERIFY=1  # ETag verify implies counts verify
[[ "${VERIFY:-}" == "1" ]] && echo "Post-copy verification: counts" >&2
[[ "${VERIFY_ETAG:-}" == "1" ]] && echo "Post-copy verification: ETags" >&2
echo "Start  : $START_TS" >&2

echo "Copying ALL objects (force overwrite) ..." >&2
# aws s3 cp will overwrite existing objects; that's intentional for a full copy.
if ! aws s3 cp "$SRC_URI" "$DST_URI" "${ARGS[@]}"; then
  echo "Copy operation failed" >&2
  exit 5
fi

END_TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
echo "End    : $END_TS" >&2
echo "Copy completed successfully." >&2

# -------------------------
# Verification Phase
# -------------------------
if [[ "${VERIFY:-}" == "1" ]]; then
  MAX_REPORT=${MAX_REPORT:-20}
  echo "Starting verification (this can take time for large buckets)..." >&2
  TMP_DIR=$(mktemp -d)
  trap 'rm -rf "$TMP_DIR"' EXIT

  SRC_LIST="$TMP_DIR/src.tsv"
  DST_LIST="$TMP_DIR/dst.tsv"

  list_objects() {
    local bucket=$1; local prefix=$2; local outfile=$3; local token=""; : > "$outfile"
    while :; do
      if [[ -z $token ]]; then
        page=$(aws s3api list-objects-v2 --bucket "$bucket" ${prefix:+--prefix "$prefix"} --region "$REGION" --output json)
      else
        page=$(aws s3api list-objects-v2 --bucket "$bucket" ${prefix:+--prefix "$prefix"} --region "$REGION" --continuation-token "$token" --output json)
      fi
      echo "$page" | jq -r '.Contents[]? | [.Key,.ETag] | @tsv' >> "$outfile"
      token=$(echo "$page" | jq -r '.NextContinuationToken // empty')
      [[ -z $token ]] && break
    done
  }

  PREFIX_ARG="${CLEAN_PREFIX:-}"
  list_objects "$SRC_BUCKET" "$PREFIX_ARG" "$SRC_LIST"
  list_objects "$DST_BUCKET" "$PREFIX_ARG" "$DST_LIST"

  sort "$SRC_LIST" -o "$SRC_LIST"
  sort "$DST_LIST" -o "$DST_LIST"

  SRC_COUNT=$(wc -l < "$SRC_LIST" | tr -d ' ')
  DST_COUNT=$(wc -l < "$DST_LIST" | tr -d ' ')

  echo "Verification summary:" >&2
  echo "  Source object count : $SRC_COUNT" >&2
  echo "  Dest object count   : $DST_COUNT" >&2

  # Missing / extra keys
  MISSING_FILE="$TMP_DIR/missing.tsv"
  EXTRA_FILE="$TMP_DIR/extra.tsv"
  join -t $'\t' -v1 "$SRC_LIST" "$DST_LIST" > "$MISSING_FILE" || true
  join -t $'\t' -v2 "$SRC_LIST" "$DST_LIST" > "$EXTRA_FILE" || true
  MISSING_COUNT=$(wc -l < "$MISSING_FILE" | tr -d ' ')
  EXTRA_COUNT=$(wc -l < "$EXTRA_FILE" | tr -d ' ')
  [[ $MISSING_COUNT -gt 0 ]] && echo "  Missing in dest     : $MISSING_COUNT" >&2
  [[ $EXTRA_COUNT -gt 0 ]] && echo "  Extra in dest       : $EXTRA_COUNT" >&2

  # ETag mismatches if requested
  MISMATCH_COUNT=0
  if [[ "${VERIFY_ETAG:-}" == "1" ]]; then
    JOINED="$TMP_DIR/joined.tsv"
    join -t $'\t' "$SRC_LIST" "$DST_LIST" > "$JOINED" || true
    # joined format: key <tab> etag_src <tab> etag_dst
    MISMATCH_FILE="$TMP_DIR/etag_mismatch.tsv"
    awk -F '\t' 'NF==3 && $2 != $3 {print $0}' "$JOINED" > "$MISMATCH_FILE" || true
    MISMATCH_COUNT=$(wc -l < "$MISMATCH_FILE" | tr -d ' ')
    [[ $MISMATCH_COUNT -gt 0 ]] && echo "  ETag mismatches     : $MISMATCH_COUNT" >&2
  fi

  # Limited reporting
  report_sample() {
    local file=$1; local label=$2; local count=$3
    if [[ $count -gt 0 ]]; then
      echo "--- First up to $MAX_REPORT $label ---" >&2
      head -n "$MAX_REPORT" "$file" >&2
    fi
  }
  report_sample "$MISSING_FILE" "missing keys (key<TAB>etag-src)" "$MISSING_COUNT"
  report_sample "$EXTRA_FILE" "extra keys (key<TAB>etag-dest)" "$EXTRA_COUNT"
  if [[ "${VERIFY_ETAG:-}" == "1" ]]; then
    report_sample "$MISMATCH_FILE" "ETag mismatches (key<TAB>etag-src<TAB>etag-dest)" "$MISMATCH_COUNT"
  fi

  if (( SRC_COUNT != DST_COUNT || MISSING_COUNT > 0 || EXTRA_COUNT > 0 || ( "${VERIFY_ETAG:-}" == "1" && MISMATCH_COUNT > 0 ) )); then
    echo "Verification FAILED." >&2
    echo "(Note: Multipart-uploaded objects may show differing ETags even if content matches.)" >&2
    exit 6
  else
    echo "Verification PASSED (counts${VERIFY_ETAG:+ + ETags})." >&2
  fi
fi


