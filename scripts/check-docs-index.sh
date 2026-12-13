#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

INDEX_DOC="docs/README.md"
ERRORS=0
fail() {
  echo "[check-docs-index] ERROR: $*" >&2
  ERRORS=$((ERRORS + 1))
}

# 1. Root AGENTS.md exists and respects slim size/line budget
if [[ ! -f "AGENTS.md" ]]; then
  fail "Root AGENTS.md is missing."
else
  AGENTS_LINES=$(wc -l < "AGENTS.md" | tr -d ' ')
  AGENTS_BYTES=$(wc -c < "AGENTS.md" | tr -d ' ')
  if [[ "$AGENTS_LINES" -gt 140 ]]; then
    fail "Root AGENTS.md has ${AGENTS_LINES} lines (limit: <= 140 lines). Move details into docs/ or scoped AGENTS.md files."
  fi
  if [[ "$AGENTS_BYTES" -gt 8192 ]]; then
    fail "Root AGENTS.md is ${AGENTS_BYTES} bytes (limit: <= 8192 bytes). Move details into docs/ or scoped AGENTS.md files."
  fi
  if ! grep -Fq "$INDEX_DOC" "AGENTS.md"; then
    fail "Root AGENTS.md must reference ${INDEX_DOC}."
  fi
fi

# 2. apps/AGENTS.md exists and references docs/design/README.md
if [[ ! -f "apps/AGENTS.md" ]]; then
  fail "Scoped apps/AGENTS.md is missing."
elif ! grep -Fq "docs/design/README.md" "apps/AGENTS.md"; then
  fail "apps/AGENTS.md must reference docs/design/README.md."
fi

# 3. Verify master index exists and all governed doc files are registered
if [[ ! -f "$INDEX_DOC" ]]; then
  fail "Master index ${INDEX_DOC} is missing."
else
  DISCOVERED_DOCS=$(
    {
      find . -maxdepth 1 -type f -name '*.md'
      [[ -d docs ]] && find docs -type f -name '*.md'
      [[ -d deploy ]] && find deploy -maxdepth 1 -type f -name '*.md'
      [[ -f apps/docs/README.md ]] && echo "./apps/docs/README.md"
      [[ -d examples ]] && find examples -type f -name 'README.md'
      find . -mindepth 2 -type f -name 'AGENTS.md' \
        -not -path '*/node_modules/*' \
        -not -path '*/target/*' \
        -not -path '*/.git/*'
    } | sed 's|^\./||' | sort -u
  )

  DOC_COUNT=0
  while IFS= read -r doc; do
    [[ -z "$doc" ]] && continue
    [[ "$doc" == ".github/PULL_REQUEST_TEMPLATE.md" ]] && continue
    DOC_COUNT=$((DOC_COUNT + 1))
    if ! grep -Fq "\`$doc\`" "$INDEX_DOC" && ! grep -Fq "($doc)" "$INDEX_DOC"; then
      fail "Unregistered doc file not found in ${INDEX_DOC}: $doc"
    fi
  done <<< "$DISCOVERED_DOCS"

  # 4. Structural quality checks: broken relative links, duplicate numbered headings, and max line-length guard
  if command -v python3 >/dev/null 2>&1; then
    STRICT_LINES="${ORBIT_STRICT_DOC_LINES:-1}"
    if ! DISCOVERED_DOCS="$DISCOVERED_DOCS" python3 - "$INDEX_DOC" "$STRICT_LINES" <<'PYEOF'
import os
import re
import sys

index_doc = sys.argv[1]
strict_lines = sys.argv[2] == "1"
docs = [line.strip() for line in os.environ.get("DISCOVERED_DOCS", "").splitlines() if line.strip()]
docs.extend([".github/PULL_REQUEST_TEMPLATE.md", ".github/SUPPORT.md"])

link_re = re.compile(r"(?:!?\[(?:[^\[\]]|\[[^\]]*\])*\]|\])\(([^)]+)\)")
heading_re = re.compile(r"^##\s+(\d+)\.\s")
errors = []

for doc in sorted(set(docs)):
    if not os.path.isfile(doc):
        continue
    with open(doc, encoding="utf-8", errors="replace") as fh:
        lines = fh.readlines()

    base = os.path.dirname(doc)
    in_fence = False
    seen_h2_nums = set()

    for idx, line in enumerate(lines, 1):
        stripped = line.strip()
        if stripped.startswith("```"):
            in_fence = not in_fence
            continue
        if in_fence:
            continue

        # Duplicate numbered level-2 headings (e.g., two `## 5.` sections)
        hm = heading_re.match(line)
        if hm:
            num = hm.group(1)
            if num in seen_h2_nums:
                errors.append(f"Duplicate numbered heading `## {num}.` in {doc}:{idx}")
            seen_h2_nums.add(num)

        # Relative markdown links must resolve to existing files or directories
        for lm in link_re.finditer(line):
            raw_target = lm.group(1).strip().strip("<>")
            if not raw_target or raw_target.startswith(
                ("http://", "https://", "mailto:", "#", "orbit://")
            ):
                continue
            target_path = raw_target.split("#", 1)[0].split("?", 1)[0]
            if not target_path:
                continue
            resolved = os.path.normpath(os.path.join(base, target_path))
            if not os.path.exists(resolved):
                errors.append(
                    f"Broken relative link in {doc}:{idx}: `{raw_target}` (resolved: `{resolved}`)"
                )

        if strict_lines and len(line.encode("utf-8")) > 4096:
            errors.append(
                f"Oversized single line ({len(line.encode('utf-8'))} bytes > 4096) in {doc}:{idx}"
            )

if errors:
    for err in errors:
        print(f"[check-docs-index] ERROR: {err}", file=sys.stderr)
    sys.exit(1)
PYEOF
    then
      ERRORS=$((ERRORS + 1))
    fi
  fi
fi

if [[ "$ERRORS" -gt 0 ]]; then
  echo "[check-docs-index] FAILED with ${ERRORS} error(s)." >&2
  exit 1
fi

echo "[check-docs-index] PASS: AGENTS.md (${AGENTS_LINES} lines, ${AGENTS_BYTES} bytes), ${DOC_COUNT} governed docs verified against ${INDEX_DOC}."
