#!/usr/bin/env bash
set -euo pipefail

# Delete S3 objects older than a cutoff timestamp (ISO 8601, Zulu) in batches of 1000.
# Usage:
#   cleanup_s3_bucket.sh <bucket-name> [cutoff]
#
# Examples:
#   cleanup_s3_bucket.sh my-bucket 2025-07-07T23:00:00Z
#   cleanup_s3_bucket.sh my-bucket   # (uses embedded default cutoff)
#
# Notes:
# - Requires: aws CLI, jq, split, mktemp
# - Compares timestamps lexicographically (works for ISO 8601 UTC format)
# - Performs hard deletes (NOT a dry-run)

if [[ ${1:-} == "-h" || ${1:-} == "--help" || $# -lt 1 ]]; then
  cat <<USAGE
Usage: $0 <bucket-name> [cutoff]

Arguments:
  bucket-name   S3 bucket to clean (required)
  cutoff        ISO 8601 UTC timestamp (e.g. 2025-07-07T23:00:00Z). Optional; defaults to value embedded in script.

Environment overrides:
  BATCH_SIZE  Number of object keys per delete batch (default 1000, AWS max)

Example:
  $0 my-bucket 2025-07-07T23:00:00Z
USAGE
  exit 0
fi

BUCKET="$1"
# Original hard-coded cutoff preserved as default for backward compatibility
CUTOFF="${2:-2025-07-07T23:00:00Z}"
BATCH_SIZE="${BATCH_SIZE:-1000}" # AWS max is 1000

if [[ $BATCH_SIZE -le 0 || $BATCH_SIZE -gt 1000 ]]; then
  echo "BATCH_SIZE must be between 1 and 1000" >&2
  exit 1
fi

TMP_KEYS="$(mktemp)"
CLEANUP_TMP() { rm -f "$TMP_KEYS" "${TMP_KEYS}"_chunk_* "${TMP_KEYS}"_chunk_*.json 2>/dev/null || true; }
trap CLEANUP_TMP EXIT

echo "Bucket : $BUCKET"
echo "Cutoff : $CUTOFF"
echo "Batch  : $BATCH_SIZE"
echo "Collecting keys older than cutoff..." >&2

TOKEN=""
TOTAL_LISTED=0
while :; do
  if [[ -z "$TOKEN" ]]; then
    PAGE=$(aws s3api list-objects-v2 --bucket "$BUCKET" --output json || true)
  else
    PAGE=$(aws s3api list-objects-v2 --bucket "$BUCKET" --continuation-token "$TOKEN" --output json || true)
  fi

  # If the bucket is empty or access denied, PAGE might be empty/invalid
  if [[ -z "$PAGE" ]]; then
    echo "Warning: Empty or failed response from list-objects-v2" >&2
    break
  fi

  # Append keys older than cutoff
  COUNT_THIS_PAGE=$(echo "$PAGE" | jq -r --arg cutoff "$CUTOFF" '.Contents[]? | select(.LastModified < $cutoff) | .Key' | tee -a "$TMP_KEYS" | wc -l | tr -d ' ')
  TOTAL_LISTED=$((TOTAL_LISTED + COUNT_THIS_PAGE))

  TOKEN=$(echo "$PAGE" | jq -r '.NextContinuationToken // empty')
  [[ -z "$TOKEN" ]] && break
done

echo "Keys eligible for deletion: $TOTAL_LISTED" >&2

if [[ ! -s "$TMP_KEYS" ]]; then
  echo "No objects older than cutoff." >&2
  exit 0
fi

# Safety confirmation if running in an interactive TTY and deleting many objects
if [[ -t 0 && $TOTAL_LISTED -gt 2000 ]]; then
  read -r -p "About to delete $TOTAL_LISTED objects from '$BUCKET'. Continue? (y/N) " ans
  if [[ ! $ans =~ ^[Yy]$ ]]; then
    echo "Aborted." >&2
    exit 1
  fi
fi

echo "Deleting objects..." >&2
# Split respecting configured batch size
split -l "$BATCH_SIZE" "$TMP_KEYS" "${TMP_KEYS}_chunk_"

DELETED=0
FAILED=0
for CHUNK in ${TMP_KEYS}_chunk_*; do
  [[ -s "$CHUNK" ]] || continue
  JSON_PAYLOAD="${CHUNK}.json"
  jq -R -s 'split("\n") | map(select(length>0)) | {Objects: map({Key:.}), Quiet:true}' "$CHUNK" > "$JSON_PAYLOAD"
  if aws s3api delete-objects --bucket "$BUCKET" --delete "file://$JSON_PAYLOAD" >/dev/null; then
    COUNT_CHUNK=$(wc -l < "$CHUNK" | tr -d ' ')
    DELETED=$((DELETED + COUNT_CHUNK))
    echo "Deleted $COUNT_CHUNK (cumulative $DELETED)" >&2
  else
    echo "Failed deleting objects listed in $CHUNK" >&2
    FAILED=$((FAILED + 1))
  fi
done

echo "Summary:" >&2
echo "  Deleted object keys: $DELETED" >&2
echo "  Failed batches     : $FAILED" >&2

if [[ $FAILED -gt 0 ]]; then
  echo "Completed with some failures." >&2
  exit 2
fi

echo "Done." >&2


