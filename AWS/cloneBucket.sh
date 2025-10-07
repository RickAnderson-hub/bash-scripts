#!/usr/bin/env bash
set -euo pipefail

SRC=docman-ecdm
DST=destination9923
REGION=ap-southeast-2 

echo "Counting source objects..."
SRC_COUNT=$(aws s3 ls "s3://$SRC" --recursive --summarize | awk '/Total Objects:/ {print $3}')
echo "Source count: $SRC_COUNT"

echo "Starting sync..."
aws s3 sync "s3://$SRC" "s3://$DST" --only-show-errors

echo "Counting destination objects..."
DST_COUNT=$(aws s3 ls "s3://$DST" --recursive --summarize | awk '/Total Objects:/ {print $3}')
echo "Destination count: $DST_COUNT"

if [ "$SRC_COUNT" = "$DST_COUNT" ]; then
  echo "Clone OK"
else
  echo "Mismatch"
fi
