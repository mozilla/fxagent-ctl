#!/usr/bin/env bash
# Offline check for dashboard/server.py's listen backlog.
#   bash lib/listen-backlog.check.sh
set -u
here="$(cd "$(dirname "$0")" && pwd)"
python3 - "$here/../dashboard" <<'PY'
import sys
sys.path.insert(0, sys.argv[1]); import server
fail = 0
def check(name, want, got):
    global fail
    print(("ok   " if want == got else "FAIL ") + name + ("" if want == got else f": want [{want}] got [{got}]")); fail |= want != got
import inspect
check("the server listens with a backlog of 64, not the default 5, so a poll's burst of connections is not dropped",
      (64, True), (server.Server.request_queue_size, "Server((os.environ" in inspect.getsource(server)))
sys.exit(fail)
PY
