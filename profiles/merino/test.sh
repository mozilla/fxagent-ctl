#!/usr/bin/env bash
# Runs on the runner, as agent.
set -euo pipefail
source /etc/agent-env.sh
docker info > /dev/null
cd /home/agent/merino-py && moon run ':#quality'
