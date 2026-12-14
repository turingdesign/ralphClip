#!/bin/bash
# {{CODE}} word-count gate — SCAFFOLD STUB (created by charter-intake.rex).
# TODO: set MIN and the glob for your deliverables, e.g. content/*.md
MIN=0     # 0 = stub passes always; set e.g. 300 to enforce
total=$(cat "$RALPHCLIP_WORKING_DIR"/content/*.md 2>/dev/null | wc -w)
echo "[{{CODE}}-wordcount] total words in content/: $total (min: $MIN)"
if [ "$total" -lt "$MIN" ]; then
  echo "FAIL: below minimum word count"
  exit 1
fi
echo "<promise>COMPLETE</promise>"
