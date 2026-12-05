#!/bin/bash
# CI helper: wait until the db-init container of the compose stack has exited, print its log and fail unless it
# exited with 0. db-init writes its credentials ("Username: phoenix") before it creates the users, so that line does
# not mean it is finished: a step started then (e.g. render-tooltips.sh creating the Signup users) races with it.
# Usage: ci-wait-db-init.sh [timeout seconds, default 1200] [log file, default /tmp/phoenix-db-init.log]
set -euo pipefail

timeout_secs="${1:-1200}"
log_file="${2:-/tmp/phoenix-db-init.log}"

init_id="$(docker compose ps -aq db-init | head -n 1)"
if [ -z "$init_id" ]; then
  echo "db-init did not start" >&2
  exit 1
fi

# docker wait blocks until the container has exited and prints its exit code
code="$(timeout "$timeout_secs" docker wait "$init_id" | tr -d '[:space:]')" || code=""

docker compose logs db-init | tee "$log_file"
if [ -z "$code" ]; then
  echo "db-init did not finish within ${timeout_secs}s" >&2
  exit 1
fi
if [ "$code" != "0" ]; then
  echo "db-init exited with status ${code}" >&2
  exit 1
fi
