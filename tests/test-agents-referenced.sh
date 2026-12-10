#!/usr/bin/env bash
# Every subagent_type literal in skills/hooks/commands must resolve to a live
# agent profile (.claude/agents/**/*.md frontmatter name) or a built-in.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2

BUILTINS="general-purpose Explore Plan claude claude-code-guide statusline-setup web-fetch"

profiles=$(find .claude/agents -name '*.md' -print0 2>/dev/null \
  | xargs -0 sed -s -n '1,12s/^name:[[:space:]]*//p' | tr -d '"\r' | sort -u)

used=$(grep -rhoE --include='*.md' --include='*.sh' --include='*.json' --include='*.ts' --include='*.js' --include='*.py' \
  "subagent_type[\"']?[[:space:]]*[=:][[:space:]]*[\"'][A-Za-z0-9_-]+[\"']" \
  --exclude-dir=tests .claude/skills .claude/hooks .claude/commands 2>/dev/null \
  | sed -E "s/.*[\"']([A-Za-z0-9_-]+)[\"']\$/\1/" | sort -u)

pop=$(printf '%s\n' "$used" | grep -c .)
nprof=$(printf '%s\n' "$profiles" | grep -c .)
if [ "$pop" -eq 0 ] || [ "$nprof" -eq 0 ]; then
  echo "FAIL: zero rows read (used=$pop profiles=$nprof)"; exit 2
fi

missing=()
while IFS= read -r t; do
  [ -z "$t" ] && continue
  case " $BUILTINS " in *" $t "*) continue;; esac
  printf '%s\n' "$profiles" | grep -qxF "$t" || missing+=("$t")
done <<< "$used"

echo "population: used_types=$pop profiles=$nprof"
if [ "${#missing[@]}" -gt 0 ]; then
  echo "FAIL missing=[${missing[*]}] unexpected=[]"; exit 1
fi
echo "PASS missing=[] unexpected=[]"

# Docs under .claude/agents must not recommend archived profiles.
archived=$(find .claude/agents-archive -name '*.md' ! -name README.md -print0 2>/dev/null \
  | xargs -0 sed -s -n '1,12s/^name:[[:space:]]*//p' | tr -d '"\r' | sort -u)
stale=()
while IFS= read -r a; do
  [ -z "$a" ] && continue
  printf '%s\n' "$profiles" | grep -qxF "$a" && continue
  grep -rqw --include='*.md' -e "$a" .claude/agents && stale+=("$a")
done <<< "$archived"
if [ "${#stale[@]}" -gt 0 ]; then
  echo "FAIL stale_doc_refs=[${stale[*]}]"; exit 1
fi
echo "PASS stale_doc_refs=[]"
