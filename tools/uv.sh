#!/bin/bash
# uv: installs the Python that the repo's .python-version pins.
set -euo pipefail
[ -x /usr/local/bin/uv ] || curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 sh > /dev/null 2>&1
# The base image points VIRTUAL_ENV at FxA's venv, and uv then warns on each run.
grep -q '^# uv: no FxA venv' /etc/agent-env.sh 2>/dev/null || printf '# uv: no FxA venv (tools/uv.sh).\nunset VIRTUAL_ENV\n' >> /etc/agent-env.sh
/usr/local/bin/uv --version
