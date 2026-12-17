#!/bin/bash
set -euo pipefail

: "${PHOENIX_REDIS_HOST:=redis}"
: "${PHOENIX_REDIS_PORT:=6379}"
: "${PHOENIX_CTSMS_HTTP:=http://ctsms:8080}"
: "${PHOENIX_PUBLIC_URL:=http://localhost:8888}"
: "${PHOENIX_SIGNUP_INSTANCE_NAME:=signup}"

PHOENIX_CTSMS_HTTP="${PHOENIX_CTSMS_HTTP%/}"
SIGNUP_DIR=/ctsms/bulk_processor/CTSMS/BulkProcessor/Projects/WebApps/Signup
CFG="${SIGNUP_DIR}/config.cfg"
PROD="${SIGNUP_DIR}/production.yml"
SETTINGS="${SIGNUP_DIR}/settings.yml"

for f in "$CFG" "$PROD" "$SETTINGS"; do
  if [ ! -f "$f" ]; then
    echo "Missing Signup config: ${f}" >&2
    exit 1
  fi
done

set_cfg() {
  local key="$1" value="$2"
  KEY="$key" VALUE="$value" perl -i -pe '
    BEGIN { $k = $ENV{KEY}; $v = $ENV{VALUE}; $done = 0; }
    if (!$done && /^\Q$k\E\s*=/) {
      $_ = "$k = $v\n";
      $done = 1;
    }
  ' "$CFG"
  if ! grep -qE "^${key}[[:space:]]*=" "$CFG"; then
    echo "${key} = ${value}" >> "$CFG"
  fi
}

set_cfg ctsmsrestapi_uri "${PHOENIX_CTSMS_HTTP}/rest"
# no REST API user: Signup fetches its settings from ctsms with the default site of settings.yml (its signup users have
# PROBAND_SIGNUP; the cron user has no permission for that)
set_cfg ctsmsrestapi_username ""
set_cfg ctsmsrestapi_password ""
set_cfg ctsmsrestapi_realm "api"
set_cfg screenloglevel "INFO"

# the logins of the signup users, stored by db-init
for secret in "${CTSMS_SECRETS:-/ctsms/secrets}"/signup/my_department_signup_*; do
  [ -f "$secret" ] || continue
  name="$(basename "$secret")"
  sed -r -i "s|^( +)password: '${name}'|\\1secret: 'signup/${name}'|" "$SETTINGS"
done

REDIS_SERVER="${PHOENIX_REDIS_HOST}:${PHOENIX_REDIS_PORT}" COOKIE_SECURE="${PHOENIX_SIGNUP_COOKIE_SECURE:-0}" perl -i -pe '
  if (/^(\s*)sock:/) { $_ = "$1server: \"$ENV{REDIS_SERVER}\"\n"; }
  elsif (/^(\s*)server:/) { $_ = "$1server: \"$ENV{REDIS_SERVER}\"\n"; }
  elsif (/^logger:/) { $_ = "logger: \"console\"\n"; }
  # the container serves plain http (port 3000): a Secure session cookie would not come back from a browser on
  # another machine. PHOENIX_SIGNUP_COOKIE_SECURE=1 keeps it, for a TLS proxy in front.
  elsif (/^session_secure:/) { $_ = "session_secure: $ENV{COOKIE_SECURE}\n"; }
' "$PROD"

tmp="$(mktemp)"
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    ctsms_base_uri:*) printf "ctsms_base_uri: '%s'\n" "$PHOENIX_PUBLIC_URL" ;;
    signup_instance_name:*) printf "signup_instance_name: '%s'\n" "$PHOENIX_SIGNUP_INSTANCE_NAME" ;;
    *) printf '%s\n' "$line" ;;
  esac
done < "$SETTINGS" > "$tmp"
mv "$tmp" "$SETTINGS"

echo "Starting Signup (REST=${PHOENIX_CTSMS_HTTP}/rest, Redis=${PHOENIX_REDIS_HOST}:${PHOENIX_REDIS_PORT})."
exec "$@"
