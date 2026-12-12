#!/usr/bin/env bash
# Fake Codex TUI for tests. Prints the banner at once, ignores (and drops) any
# typeahead for FAKE_READY_DELAY seconds, then draws the ready placeholder and
# an input line, like Codex switching its tty to raw mode late.
# FAKE_READY_NEVER=1: never shows the placeholder. FAKE_LOG: file receiving each submitted line.
printf 'OpenAI Codex (fake)\n'
stty -echo
sleep "${FAKE_READY_DELAY:-0}"
if [ "${FAKE_READY_NEVER:-0}" = 1 ]; then exec sleep 300; fi
stty -icanon
read -r -t 0.3 -N 100000 _ || true   # drop typeahead
stty icanon echo
printf 'Ask Codex to do anything\n> '
while IFS= read -r line; do
  printf '%s\n' "$line" >> "${FAKE_LOG:-/dev/null}"
  printf 'GOT %s\n> ' "${#line}"
done
