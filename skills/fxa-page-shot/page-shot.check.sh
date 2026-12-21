#!/usr/bin/env bash
# Offline check for page-shot.mjs: arguments, file names and page URLs. Needs no stack and no browser.
set -u
P="$(cd "$(dirname "$0")" && pwd)/page-shot.mjs"
if got="$(node "$P" --self-test 2>&1)"; then echo "ok   page-shot self-test"; echo "all checks pass"
else printf 'FAIL page-shot self-test: %s\n' "$got"; exit 1; fi
