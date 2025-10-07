#!/usr/bin/env bash
set -euo pipefail

CUTOFF="2025-07-07T23:00:00Z"

# Buckets to process
BUCKETS=(
  "docman-ecdm"
  "docman-staging-dev"
  "docman-staging-test"
  "sc-shared-input"
  "sc-shared-output"
)

echo -e "bucket\tolderThanCutoffCount"

for BUCKET in "${BUCKETS[@]}"; do
  TOKEN=""
  COUNT=0

  while :; do
    if [ -z "$TOKEN" ]; then
      PAGE_JSON=$(aws s3api list-objects-v2 --bucket "$BUCKET" --output json || true)
    else
      PAGE_JSON=$(aws s3api list-objects-v2 --bucket "$BUCKET" --continuation-token "$TOKEN" --output json || true)
    fi

    # If bucket empty or access denied
    if [ -z "${PAGE_JSON}" ]; then
      break
    fi

    PAGE_COUNT=$(echo "$PAGE_JSON" | jq -r --arg cutoff "$CUTOFF" '[.Contents[]? | select(.LastModified < $cutoff)] | length')
    COUNT=$((COUNT + PAGE_COUNT))

    TOKEN=$(echo "$PAGE_JSON" | jq -r '.NextContinuationToken // empty')
    [ -z "$TOKEN" ] && break
  done

  echo -e "${BUCKET}\t${COUNT}"
done
