#!/bin/bash
# moon: the version that the repo's .prototools pins. Runners differ in CPU, so the download takes this one's build.
set -euo pipefail
v="$(sed -n 's/^moon *= *"\([0-9.]*\)".*/\1/p' "$SETUP_REPO/.prototools" 2>/dev/null | head -1)"
[ -n "$v" ] || { echo "no moon version in $SETUP_REPO/.prototools" >&2; exit 1; }
[ "$(/usr/local/bin/moon --version 2>/dev/null | awk '{print $NF}')" = "$v" ] \
  || curl -fsSL "https://github.com/moonrepo/moon/releases/download/v$v/moon_cli-$(uname -m)-unknown-linux-gnu.tar.xz" \
     | tar xJ -C /usr/local/bin --strip-components=1 --wildcards '*/moon' '*/moonx'
/usr/local/bin/moon --version
