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

status=""
waited=0
while :; do
  status="$(docker inspect -f '{{.State.Status}}' "$init_id" 2>/dev/null || true)"
  if [ "$status" = "exited" ] || [ "$status" = "dead" ]; then
    break
  fi
  if [ "$waited" -ge "$timeout_secs" ]; then
    break
  fi
  echo "waiting for db-init... (${waited}s, ${status:-unknown})"
  sleep 10
  waited=$((waited + 10))
done

docker compose logs db-init | tee "$log_file"
if [ "$status" != "exited" ]; then
  echo "db-init did not finish within ${timeout_secs}s (status ${status:-unknown})" >&2
  exit 1
fi
code="$(docker inspect -f '{{.State.ExitCode}}' "$init_id" | tr -d '[:space:]')"
if [ "$code" != "0" ]; then
  echo "db-init exited with status ${code}" >&2
  exit 1
fi
