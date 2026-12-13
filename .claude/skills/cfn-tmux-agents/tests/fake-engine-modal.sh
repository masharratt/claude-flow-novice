#!/usr/bin/env bash
# Fake engine that opens a startup update modal (codex-cli shape). Real TUIs
# drop keys that arrive before they read input, so this fake always loses the
# FIRST key it gets. Then: "2" (Skip) or Escape shows the banner; Enter picks
# "1. Update now" and the engine exits 69 the way codex-cli did live
# (BUG codex-update-at-launch 2026-12-13: "2" was lost, Enter updated).
printf '  Update available! 0.1 -> 0.2\n'
printf '  1. Update now (runs npm install -g)\n'
printf '  2. Skip\n'
printf '  enter continue · esc skip\n'
IFS= read -rsn1 _lost
IFS= read -rsn1 k
case "$k" in
  2|$'\e') printf 'AGENTS-TEST-BANNER modal-cleared\n'; exec cat ;;
  "") printf 'Updating Codex via npm install -g @openai/codex...\n'; exit 69 ;;
  *) exit 5 ;;
esac
