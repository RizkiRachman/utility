#!/bin/sh
# validate-pr-body.sh - structural validator for pull request bodies.
#
# Every PR body in this repository (human or agent authored) must carry the
# canonical sections from .github/PULL_REQUEST_TEMPLATE(.agent).md. Agent
# submissions are assembled with jq --rawfile, which preserves real newlines;
# the historical failure mode was a body built with jq --arg and \n escapes,
# which shipped literal backslash-n text and rendered as one unbroken line.
# This validator rejects that class of corruption plus any template residue.
#
# Usage: validate-pr-body.sh FILE
# Exit 0 when the body passes; exit 1 with a per-check report otherwise.
set -u

if [ "$#" -ne 1 ] || [ ! -f "$1" ]; then
  echo "usage: $0 FILE" >&2
  exit 1
fi

BODY="$1"
fail=0

# 1. Required sections, in order-independent presence.
for section in \
  "## Summary" \
  "## Type of Change" \
  "## Key Changes" \
  "## Verification & Test Evidence" \
  "## Review & Operational Checklist" \
  "## Risk & Rollback Plan"
do
  if grep -q "^${section}\$" "$BODY"; then
    echo "PASS: section present: $section"
  else
    echo "FAIL: section missing: $section" >&2
    fail=1
  fi
done

# 2. Every required section carries at least one content line: non-blank,
#    not an HTML comment (template slots are comments until replaced).
for section in \
  "## Summary" \
  "## Type of Change" \
  "## Key Changes" \
  "## Verification & Test Evidence" \
  "## Review & Operational Checklist" \
  "## Risk & Rollback Plan"
do
  # sed ranges from the section header to the next "## " header; grep keeps
  # only non-blank, non-comment lines.
  if sed -n "/^${section}\$/,/^## /p" "$BODY" \
      | grep -vE '^\s*$|^<!--|^-->$|^## ' \
      | grep -q .; then
    echo "PASS: section has content: $section"
  else
    echo "FAIL: section empty: $section" >&2
    fail=1
  fi
done

# 3. At least one ticked checkbox under Type of Change.
sed_block() { sed -n "/^$1\$/,/^## /p" "$BODY"; }
if sed_block "## Type of Change" | grep -q '^- \[x\]'; then
  echo "PASS: Type of Change has at least one ticked option"
else
  echo "FAIL: Type of Change has no ticked option" >&2
  fail=1
fi

# 4. At least one non-empty Key Changes bullet.
if sed_block "## Key Changes" | grep -q '^- .\+'; then
  echo "PASS: Key Changes has at least one non-empty bullet"
else
  echo "FAIL: Key Changes has no non-empty bullet" >&2
  fail=1
fi

# 5. No backslash-n corruption (the jq --arg escape failure). The signature
#    is literal \n text standing in for newlines, i.e. a body with almost no
#    real line breaks. Prose that legitimately discusses \n (docs about the
#    escape bug itself) carries plenty of real newlines and passes.
if grep -q '\\n' "$BODY"; then
  body_lines=$(wc -l < "$BODY")
  if [ "$body_lines" -lt 6 ]; then
    echo "FAIL: body contains literal backslash-n text standing in for newlines (build the payload with jq --rawfile, not --arg)" >&2
    fail=1
  else
    echo "PASS: literal backslash-n occurrences are inside a multi-line body (prose, not corruption)"
  fi
else
  echo "PASS: no literal backslash-n text"
fi

# 6. No unfilled evidence placeholder: the Test Commands block must either
#    contain a command/comment or an explicit N/A note.
if sed_block "## Verification & Test Evidence" | grep -qE '^\s*(bash |sh |\.\/|docker |git |mvn |pytest|cargo |npm |make |# |.*N/A)'; then
  echo "PASS: Verification evidence present"
else
  echo "FAIL: Verification & Test Evidence block has no commands or N/A note" >&2
  fail=1
fi

if [ "$fail" -eq 0 ]; then
  echo "PR body OK: $BODY"
  exit 0
fi
echo "PR body invalid: $BODY" >&2
exit 1
