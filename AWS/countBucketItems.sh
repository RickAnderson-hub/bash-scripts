#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: $0 <bucket-name>"
  echo "Or: BUCKET=<bucket-name> $0"
  exit 1
}

# Bucket from first arg or BUCKET env var
BUCKET="${1:-${BUCKET:-}}"
[ -z "$BUCKET" ] && usage

COUNT=0
TOKEN=""

while :; do
  if [ -z "$TOKEN" ]; then
    PAGE=$(aws s3api list-objects-v2 --bucket "$BUCKET" --output json)
  else
    PAGE=$(aws s3api list-objects-v2 --bucket "$BUCKET" --continuation-token "$TOKEN" --output json)
  fi

  PAGE_COUNT=$(echo "$PAGE" | jq '.Contents | length')
  COUNT=$((COUNT + PAGE_COUNT))

  TOKEN=$(echo "$PAGE" | jq -r '.NextContinuationToken // empty')
  [ -z "$TOKEN" ] && break
done

echo "$BUCKET has total objects of: $COUNT"

