#!/usr/bin/env bash
set -euo pipefail

# Completely empty (hard delete) all objects from a NON-VERSIONED S3 bucket.
# Uses list-objects-v2 + delete-objects in batches (max 1000 per AWS API).
# Assumes region ap-southeast-2 unless overridden.
# DOES NOT handle versioned buckets (no DeleteMarkers / Versions processing).
#
# Usage:
#   empty_s3_bucket.sh [-y|--yes] [--dry-run] <bucket-name> [region]
#
# Examples:
#   empty_s3_bucket.sh my-bucket             # region defaults to ap-southeast-2, interactive confirm
#   empty_s3_bucket.sh -y my-bucket          # auto-confirm
#   empty_s3_bucket.sh my-bucket us-west-2   # specify region
#   DRY_RUN=1 empty_s3_bucket.sh my-bucket   # environment dry-run
#
# Environment variables:
#   AWS_REGION / AWS_DEFAULT_REGION   If set and no region argument supplied, will be used.
#   DRY_RUN=1                         Do not delete, only list actions.
#   BATCH_SIZE                        (Optional) Maximum keys per delete call (1-1000, default 1000)
#
# Exit codes:
#   0 success (or nothing to delete)
#   1 usage / validation error
#   2 partial failures during deletion
#
# Requirements: aws CLI, jq, mktemp

confirm=yes
force=no
dry_run=${DRY_RUN:-0}
BATCH_SIZE=${BATCH_SIZE:-1000}

if [[ $BATCH_SIZE -le 0 || $BATCH_SIZE -gt 1000 ]]; then
  echo "BATCH_SIZE must be between 1 and 1000" >&2
  exit 1
fi

# ---- Parse flags ----
ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -y|--yes) force=yes; shift ;;
    --dry-run) dry_run=1; shift ;;
    -h|--help)
      sed -n '1,/^confirm=/p' "$0" | sed '$d'
      exit 0
      ;;
    --) shift; break ;;
    -*) echo "Unknown flag: $1" >&2; exit 1 ;;
    *) ARGS+=("$1"); shift ;;
  esac
done

set -- "${ARGS[@]}" "$@"

if [[ $# -lt 1 ]]; then
  echo "Usage: empty_s3_bucket.sh [-y|--yes] [--dry-run] <bucket-name> [region]" >&2
  exit 1
fi

BUCKET=$1
REGION=${2:-${AWS_REGION:-${AWS_DEFAULT_REGION:-ap-southeast-2}}}

if ! command -v aws >/dev/null 2>&1; then
  echo "aws CLI not found in PATH" >&2
  exit 1
fi
if ! command -v jq >/dev/null 2>&1; then
  echo "jq not found in PATH" >&2
  exit 1
fi

# Quick existence / access check (non-fatal if fails; may be empty or restricted)
if ! aws s3api head-bucket --bucket "$BUCKET" --region "$REGION" 2>/dev/null; then
  echo "Warning: head-bucket failed (bucket may not exist or access denied). Continuing to attempt empty." >&2
fi

echo "Bucket : $BUCKET"
echo "Region : $REGION"
echo "Mode   : $([[ $dry_run -eq 1 ]] && echo DRY-RUN || echo DELETE)"
echo "Batch  : $BATCH_SIZE"

if [[ $force == no && $dry_run -eq 0 ]]; then
  read -r -p "This will PERMANENTLY delete ALL objects in s3://$BUCKET. Continue? (y/N) " ans
  if [[ ! $ans =~ ^[Yy]$ ]]; then
    echo "Aborted by user." >&2
    exit 1
  fi
fi

TOTAL_DELETED=0
BATCHES=0
FAILED_BATCHES=0
PAGE_TOKEN=""
TMP_KEYS="$(mktemp)"
TMP_PAYLOAD="$(mktemp)"
trap 'rm -f "$TMP_KEYS" "$TMP_PAYLOAD" ${TMP_KEYS}_sub_* 2>/dev/null || true' EXIT

# Loop until no more contents
while :; do
  if [[ -z $PAGE_TOKEN ]]; then
    PAGE_JSON=$(aws s3api list-objects-v2 --bucket "$BUCKET" --max-keys 1000 --region "$REGION" --output json 2>/dev/null || true)
  else
    PAGE_JSON=$(aws s3api list-objects-v2 --bucket "$BUCKET" --max-keys 1000 --continuation-token "$PAGE_TOKEN" --region "$REGION" --output json 2>/dev/null || true)
  fi

  # Break if no output (perhaps empty or error)
  if [[ -z $PAGE_JSON ]]; then
    break
  fi

  # Extract keys
  echo "$PAGE_JSON" | jq -r '.Contents[]?.Key' > "$TMP_KEYS"
  COUNT_PAGE=$(wc -l < "$TMP_KEYS" | tr -d ' ')

  if [[ $COUNT_PAGE -eq 0 ]]; then
    # No objects in this (maybe first) page => bucket empty
    break
  fi

  echo "Fetched $COUNT_PAGE keys (page $((BATCHES+1)))" >&2

  # Prepare sub-batches
  rm -f ${TMP_KEYS}_sub_* 2>/dev/null || true
  if [[ $COUNT_PAGE -le $BATCH_SIZE ]]; then
    cp "$TMP_KEYS" "${TMP_KEYS}_sub_00"
  else
    # split names like _sub_aa, _sub_ab etc. That's fine; iterate with glob.
    split -l "$BATCH_SIZE" "$TMP_KEYS" "${TMP_KEYS}_sub_"
  fi

  for SUB in ${TMP_KEYS}_sub_*; do
    [[ -s $SUB ]] || continue
    SUB_COUNT=$(wc -l < "$SUB" | tr -d ' ')
    jq -R -s 'split("\n") | map(select(length>0)) | {Objects: map({Key:.}), Quiet:true}' "$SUB" > "$TMP_PAYLOAD"

    if [[ $dry_run -eq 1 ]]; then
      echo "DRY-RUN delete $SUB_COUNT objects (cumulative would be $((TOTAL_DELETED + SUB_COUNT)))" >&2
    else
      if aws s3api delete-objects --bucket "$BUCKET" --region "$REGION" --delete "file://$TMP_PAYLOAD" >/dev/null; then
        TOTAL_DELETED=$(( TOTAL_DELETED + SUB_COUNT ))
        BATCHES=$(( BATCHES + 1 ))
        echo "Deleted $SUB_COUNT (cumulative $TOTAL_DELETED)" >&2
      else
        FAILED_BATCHES=$(( FAILED_BATCHES + 1 ))
        echo "Failed deleting a batch of $SUB_COUNT objects" >&2
      fi
    fi
    rm -f "$SUB" || true
  done

  PAGE_TOKEN=$(echo "$PAGE_JSON" | jq -r '.NextContinuationToken // empty')
  [[ -z $PAGE_TOKEN ]] && break

done

if [[ $dry_run -eq 1 ]]; then
  echo "Dry run complete. Objects that would have been deleted are listed above." >&2
  exit 0
fi

echo "Summary:" >&2
echo "  Deleted objects : $TOTAL_DELETED" >&2
echo "  Delete batches  : $BATCHES" >&2
echo "  Failed batches  : $FAILED_BATCHES" >&2

if [[ $FAILED_BATCHES -gt 0 ]]; then
  echo "Completed with some failures." >&2
  exit 2
fi

echo "Bucket emptied (non-versioned objects)." >&2
exit 0

