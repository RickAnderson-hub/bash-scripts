#!/usr/bin/env bash
# List truly empty (non‑versioned or versioned) buckets from file
while read -r bucket; do
  [ -z "$bucket" ] && continue
  # Quick current object check
  kc=$(aws s3api list-objects-v2 --bucket "$bucket" --max-keys 1 --query 'KeyCount' --output text 2>/dev/null || echo ERR)
  [ "$kc" != "0" ] && continue
  # Check versions / delete markers (handles versioned buckets)
  vc=$(aws s3api list-object-versions --bucket "$bucket" --max-items 1 \
        --query 'length(Versions)+length(DeleteMarkers)' --output text 2>/dev/null || echo 0)
  if [ "$vc" = "0" ]; then
    echo "$bucket"
  fi
done < bucketList
