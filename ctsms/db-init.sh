#!/bin/bash
set -euo pipefail

: "${PHOENIX_DBSERVER:=db}"
: "${PHOENIX_DBPORT:=5432}"
: "${PHOENIX_DBUSER:=ctsms}"
: "${PHOENIX_DBNAME:=ctsms}"
: "${PHOENIX_DBPASS:=ctsms}"
: "${PHOENIX_DEFAULT_LOCALE:=}"
: "${PHOENIX_DEMO_DATA:=false}"
: "${PHOENIX_TITLE_DATA:=false}"
: "${PHOENIX_BANK_DATA:=false}"
: "${PHOENIX_POSTAL_DATA:=false}"
: "${PHOENIX_ICD_DATA:=false}"
: "${PHOENIX_OPS_DATA:=false}"
: "${PHOENIX_ASP_DATA:=false}"
: "${PHOENIX_PUBLIC_URL:=http://localhost:8888}"
: "${PHOENIX_CTSMS_HTTP:=http://ctsms:8080}"

MARKER=/ctsms/external_files/.phoenix_initialized
CRED_FILE=/credentials/login.txt
SECRETS_DIR="${CTSMS_SECRETS:-/ctsms/secrets}"
# the labels in CRED_FILE
CRED_PASSWORD='Password'
CRED_DEPARTMENT='Department passphrase (my_department)'
CRED_CRON='Cron user password (my_department_cron)'

export PGPASSWORD="$PHOENIX_DBPASS"

/usr/local/bin/set-properties.sh

# dbtool needs exploded WAR jars from the running ctsms container's webapps —
# this init container has its own CATALINA_BASE. Point it at a local explode
# of ROOT.war shipped in this image.
export CATALINA_BASE=/usr/local/tomcat
if [ ! -d "$CATALINA_BASE/webapps/ROOT/WEB-INF/lib" ]; then
  echo "Exploding ROOT.war for dbtool classpath..."
  mkdir -p "$CATALINA_BASE/webapps/ROOT"
  cd "$CATALINA_BASE/webapps/ROOT"
  unzip -q -o ../ROOT.war
fi

sql() {
  psql -h "$PHOENIX_DBSERVER" -p "$PHOENIX_DBPORT" -U "$PHOENIX_DBUSER" -d "$PHOENIX_DBNAME" -v ON_ERROR_STOP=1 -Atc "$1"
}

user_exists() {
  local count
  count="$(sql "SELECT COUNT(*) FROM users WHERE name = '$1';")" || exit 1
  [ "$count" != "0" ]
}

department_exists() {
  local count
  count="$(sql "SELECT COUNT(*) FROM department WHERE name_l10n_key = 'my_department';")" || exit 1
  [ "$count" != "0" ]
}

# The marker file is written when the first run is complete. Later, a step that fails is reported, but must not keep the
# rest of the stack from starting (e.g. the admin changed the department passphrase). In the first run it stops the run;
# the next start continues it.
problem() {
  if [ -f "$MARKER" ]; then
    echo "WARNING: $1" >&2
    return 0
  fi
  echo "ERROR: $1" >&2
  return 1
}

run_dbtool() {
  /ctsms/dbtool.sh "$@"
}

# A signup user per language: user name and password are stored as secret signup/<user> (volume signup_secrets), where Signup
# reads them and ctsms updates them after a password change of the user. The secret is written first, so an interrupted
# run still has the password. A user deleted later (its secret is there) is not created again.
ensure_signup_users() {
  local dept_pass="$1"
  local lang name secret password
  local perms="INVENTORY_VIEW_USER_DEPARTMENT,STAFF_DETAIL_IDENTITY,COURSE_VIEW_USER_DEPARTMENT,TRIAL_SIGNUP,PROBAND_SIGNUP,USER_ACTIVE_USER,INPUT_FIELD_VIEW,MASS_MAIL_SIGNUP,INVENTORY_NO_SEARCH,STAFF_NO_SEARCH,COURSE_NO_SEARCH,TRIAL_NO_SEARCH,PROBAND_NO_SEARCH,USER_NO_SEARCH,INPUT_FIELD_NO_SEARCH,MASS_MAIL_NO_SEARCH,DEPARTMENT_NO_ACCESS,DEPARTMENT_NO_SEARCH"
  for lang in en de es; do
    name="my_department_signup_${lang}"
    secret="${SECRETS_DIR}/signup/${name}"
    if user_exists "$name"; then
      if [ ! -f "$secret" ]; then
        # created by an earlier version of this script, with the user name as password
        if ! printf 'username=%s\npassword=%s\n' "$name" "$name" | run_dbtool -ss "signup/${name}"; then
          problem "the login of signup user ${name} could not be stored."
          continue
        fi
        echo "WARNING: the password of ${name} is its user name. Please change it in the User module; Signup gets the new one." >&2
      fi
      continue
    fi
    if [ -f "$secret" ] && [ -f "$MARKER" ]; then
      echo "Signup user ${name} was deleted and is not created again (to create it, delete ${secret} first)."
      continue
    fi
    if [ -z "$dept_pass" ]; then
      problem "signup user ${name} is missing and the department passphrase is not in ${CRED_FILE}."
      continue
    fi
    echo "Creating signup user ${name}..."
    if [ ! -f "$secret" ]; then
      password="$(rand_string 'a-zA-Z0-9' 32)"
      if ! printf 'username=%s\npassword=%s\n' "$name" "$password" | run_dbtool -ss "signup/${name}"; then
        problem "the login of signup user ${name} could not be stored, the user is not created."
        continue
      fi
    fi
    password="$(sed -n 's/^password=//p' "$secret" | head -n 1)"
    if ! run_dbtool -cu -dlk my_department -dp "$dept_pass" -u "$name" -p "$password" -ul "$lang" -pp "$perms"; then
      user_exists "$name" || rm -f "$secret"
      problem "signup user ${name} could not be created (department passphrase changed?)."
    fi
  done
}

credential() {
  [ -f "$CRED_FILE" ] || return 0
  sed -n "s/^$1: //p" "$CRED_FILE" | head -n 1 | tr -d '\r'
}

# tr gets SIGPIPE when head exits; that status is expected under pipefail.
rand_string() {
  local charset="$1" len="$2" out
  out="$(LC_ALL=C tr -dc "$charset" </dev/urandom | head -c "$len" || true)"
  if [ "${#out}" -ne "$len" ]; then
    echo "failed to generate ${len}-character random string" >&2
    exit 1
  fi
  printf '%s' "$out"
}

# The steps after the users exist run on every start and can be repeated, so an installation created before them, or a
# first run that stopped in between, gets them too:
# - the JWT of the cron user as secret (volume secrets), for the job dispatcher (dbtool -rwj -asd cron) and -as logins;
# - config-default install/sql (e.g. the site names and the site jobs, which need a user as their author).
post_user_steps() {
  local cron_password
  # the database password as secret (volume secrets), for config values secret:database_password;
  # kept in step with PHOENIX_DBPASS:
  if [ ! -f "$SECRETS_DIR/database_password" ] || [ "$(cat "$SECRETS_DIR/database_password")" != "$PHOENIX_DBPASS" ]; then
    (umask 077 && printf '%s' "$PHOENIX_DBPASS" > "$SECRETS_DIR/database_password")
    chmod 640 "$SECRETS_DIR/database_password"
  fi
  if [ ! -f "$SECRETS_DIR/cron/my_department" ]; then
    cron_password="$(credential "$CRED_CRON")"
    if [ -z "$cron_password" ] || ! run_dbtool -cjwt cron/my_department -u "my_department_cron" -p "$cron_password"; then
      problem "the JWT of the cron user could not be stored: run /ctsms/dbtool.sh -cjwt cron/my_department -u my_department_cron"
    fi
  fi
  # config-default install/sql again, now that users exist: e.g. the site names (BUNDLE_TEXT), whose first revision needs a user as its author.
  # The files only insert what is missing, so the earlier run in db-migrate.sh does not matter.
  if [ -d /ctsms/install/sql ]; then
    for sql in /ctsms/install/sql/*.sql; do
      if [ -f "$sql" ]; then
        echo "Applying $sql ..."
        psql -h "$PHOENIX_DBSERVER" -p "$PHOENIX_DBPORT" -U "$PHOENIX_DBUSER" -d "$PHOENIX_DBNAME" -v ON_ERROR_STOP=1 -f "$sql"
      fi
    done
  fi
}

if [ -f "$MARKER" ]; then
  echo "Init already completed previously."
  if [ -f "$CRED_FILE" ]; then
    cat "$CRED_FILE"
  fi
  ensure_signup_users "$(credential "$CRED_DEPARTMENT")"
  post_user_steps
  exit 0
fi

echo "Waiting for ctsms..."
for i in $(seq 1 90); do
  if curl -fsS "${PHOENIX_CTSMS_HTTP}/" >/dev/null 2>&1; then
    break
  fi
  sleep 5
done
curl -fsS "${PHOENIX_CTSMS_HTTP}/" >/dev/null

clear_ctsms_caches() {
  echo "Clearing caches on ctsms..."
  curl -fsS -X POST "${PHOENIX_CTSMS_HTTP}/rest/tools/clearresourcebundlecache" >/dev/null || true
  curl -fsS -X POST "${PHOENIX_CTSMS_HTTP}/rest/tools/clearhibernatecache" >/dev/null || true
  curl -fsS -X POST "${PHOENIX_CTSMS_HTTP}/rest/tools/cleanjavaclasses" >/dev/null || true
}

load_master_data() {
  echo "Loading master data via dbtool..."
  # Skip forced re-init when production tables were already populated (partial re-run).
  CRITERION_COUNT="$(psql -h "$PHOENIX_DBSERVER" -p "$PHOENIX_DBPORT" -U "$PHOENIX_DBUSER" -d "$PHOENIX_DBNAME" -Atc \
    "SELECT COUNT(*) FROM criterion_restriction;" 2>/dev/null || echo 0)"
  if [ "${CRITERION_COUNT:-0}" = "0" ]; then
    run_dbtool -i -f
  else
    echo "Production init rows already present; skipping dbtool -i -f."
  fi

  run_dbtool -icp /ctsms/master_data/criterion_property_definitions.csv
  run_dbtool -ipd /ctsms/master_data/permission_definitions.csv
  run_dbtool -imi /ctsms/master_data/mime.types -e ISO-8859-1
  run_dbtool -ims /ctsms/master_data/mime.types -e ISO-8859-1
  run_dbtool -imc /ctsms/master_data/mime.types -e ISO-8859-1
  run_dbtool -imt /ctsms/master_data/mime.types -e ISO-8859-1
  run_dbtool -imp /ctsms/master_data/mime.types -e ISO-8859-1
  run_dbtool -immm /ctsms/master_data/mime.types -e ISO-8859-1
  run_dbtool -imifi /ctsms/master_data/mime.types -e ISO-8859-1
  run_dbtool -imifv /ctsms/master_data/mime.types -e ISO-8859-1
  run_dbtool -imsi /ctsms/master_data/mime.types -e ISO-8859-1
  run_dbtool -impi /ctsms/master_data/mime.types -e ISO-8859-1
  run_dbtool -imjf /ctsms/master_data/mime.types -e ISO-8859-1
  if /ctsms/dbtool.sh -h 2>&1 | grep -q -- '-imd,'; then
    run_dbtool -imd /ctsms/master_data/mime.types -e ISO-8859-1
  fi
  if /ctsms/dbtool.sh -h 2>&1 | grep -q -- '-imcc'; then
    run_dbtool -imcc /ctsms/master_data/mime.types -e ISO-8859-1 || true
  fi

  if [ "$PHOENIX_TITLE_DATA" = "true" ] || [ "$PHOENIX_TITLE_DATA" = "1" ]; then
    echo "Loading titles..."
    run_dbtool -it /ctsms/master_data/titles.csv -e ISO-8859-1
  else
    echo "Skipping titles (PHOENIX_TITLE_DATA is not true)."
  fi

  if [ "$PHOENIX_BANK_DATA" = "true" ] || [ "$PHOENIX_BANK_DATA" = "1" ]; then
    echo "Loading bank data..."
    run_dbtool -ib /ctsms/master_data/kiverzeichnis_gesamt_de_1347893202433.csv -e ISO-8859-1
  else
    echo "Skipping bank data (PHOENIX_BANK_DATA is not true)."
  fi

  if [ "$PHOENIX_POSTAL_DATA" = "true" ] || [ "$PHOENIX_POSTAL_DATA" = "1" ]; then
    echo "Loading postal data..."
    run_dbtool -ic /ctsms/master_data/countries.txt -e ISO-8859-1
    run_dbtool -iz /ctsms/master_data/streetnames.csv -e utf-8
    run_dbtool -is /ctsms/master_data/streetnames.csv -e utf-8
  else
    echo "Skipping postal data (PHOENIX_POSTAL_DATA is not true)."
  fi

  if [ "$PHOENIX_ICD_DATA" = "true" ] || [ "$PHOENIX_ICD_DATA" = "1" ]; then
    echo "Loading ICD-10 and Alpha-ID..."
    run_dbtool -iis /ctsms/master_data/icd10gm2012syst_claml_20110923.xml -sl de
    run_dbtool -iai /ctsms/master_data/icd10gm2012_alphaid_edv_ascii_20110930.txt -e ISO-8859-1 -isr icd10gm2012syst_claml_20110923
  else
    echo "Skipping ICD-10 and Alpha-ID (PHOENIX_ICD_DATA is not true)."
  fi

  if [ "$PHOENIX_OPS_DATA" = "true" ] || [ "$PHOENIX_OPS_DATA" = "1" ]; then
    echo "Loading OPS..."
    run_dbtool -ios /ctsms/master_data/ops2012syst_claml_20111103.xml -sl de
    run_dbtool -ioc /ctsms/master_data/ops2011alpha_edv_ascii_20111031.txt -osr ops2012syst_claml_20111103
  else
    echo "Skipping OPS (PHOENIX_OPS_DATA is not true)."
  fi

  if [ "$PHOENIX_ASP_DATA" = "true" ] || [ "$PHOENIX_ASP_DATA" = "1" ]; then
    echo "Loading ASP..."
    run_dbtool -ia /ctsms/master_data/asp_register_20240316.xls -e Cp1252
  else
    echo "Skipping ASP (PHOENIX_ASP_DATA is not true)."
  fi
}

# Each step below is skipped if an interrupted run did it already. The department is created after the master data.
if department_exists; then
  echo "Continuing an interrupted init."
else
  load_master_data
fi

# The passwords are saved before anything is created with them, so a continued run still has them.
if [ ! -f "$CRED_FILE" ]; then
  if department_exists; then
    echo "${CRED_FILE} is missing, but the department my_department exists already: its passphrase is not known." >&2
    echo "If this installation is complete, create the file ${MARKER} (volume external_files)." >&2
    exit 1
  fi
  mkdir -p "$(dirname "$CRED_FILE")" "$(dirname "$MARKER")"
  (
    umask 077
    {
      echo "Phoenix CTMS initial setup complete."
      echo "URL: ${PHOENIX_PUBLIC_URL}"
      echo "Username: phoenix"
      echo "${CRED_PASSWORD}: $(rand_string 'a-zA-Z0-9' 16)"
      echo "${CRED_DEPARTMENT}: $(rand_string 'a-zA-Z0-9' 32)"
      echo "${CRED_CRON}: $(rand_string 'a-zA-Z0-9' 16)"
    } > "${CRED_FILE}.tmp"
  )
  mv "${CRED_FILE}.tmp" "$CRED_FILE"
fi
cat "$CRED_FILE"
DEPARTMENT_PASSWORD="$(credential "$CRED_DEPARTMENT")"
USER_PASSWORD="$(credential "$CRED_PASSWORD")"
CRON_PASSWORD="$(credential "$CRED_CRON")"

department_exists || run_dbtool -cd -dlk my_department -dp "$DEPARTMENT_PASSWORD"
user_exists phoenix || run_dbtool -cu -dlk my_department -dp "$DEPARTMENT_PASSWORD" -u "phoenix" -p "$USER_PASSWORD" \
  -pp "INVENTORY_MASTER_ALL_DEPARTMENTS,STAFF_MASTER_ALL_DEPARTMENTS,COURSE_MASTER_ALL_DEPARTMENTS,TRIAL_MASTER_ALL_DEPARTMENTS,PROBAND_MASTER_ALL_DEPARTMENTS,USER_ALL_DEPARTMENTS,INPUT_FIELD_MASTER,MASS_MAIL_MASTER_ALL_DEPARTMENTS,INVENTORY_MASTER_SEARCH,STAFF_MASTER_SEARCH,COURSE_MASTER_SEARCH,TRIAL_MASTER_SEARCH,PROBAND_MASTER_SEARCH,USER_MASTER_SEARCH,INPUT_FIELD_MASTER_SEARCH,MASS_MAIL_MASTER_SEARCH,DEPARTMENT_ALL_DEPARTMENTS,DEPARTMENT_MASTER_SEARCH"

# Signup service users for every language in config-default settings.yml.
ensure_signup_users "$DEPARTMENT_PASSWORD"

# the cron user runs the site jobs (e.g. the weekly duplicate detection) and needs its site profile for them:
user_exists my_department_cron || run_dbtool -cu -dlk my_department -dp "$DEPARTMENT_PASSWORD" -u "my_department_cron" -p "$CRON_PASSWORD" \
  -pp "INVENTORY_MASTER_ALL_DEPARTMENTS,STAFF_MASTER_ALL_DEPARTMENTS,COURSE_MASTER_ALL_DEPARTMENTS,TRIAL_MASTER_ALL_DEPARTMENTS,PROBAND_MASTER_ALL_DEPARTMENTS,USER_ALL_DEPARTMENTS,INPUT_FIELD_MASTER,MASS_MAIL_MASTER_ALL_DEPARTMENTS,INVENTORY_MASTER_SEARCH,STAFF_MASTER_SEARCH,COURSE_MASTER_SEARCH,TRIAL_MASTER_SEARCH,PROBAND_MASTER_SEARCH,USER_MASTER_SEARCH,INPUT_FIELD_MASTER_SEARCH,MASS_MAIL_MASTER_SEARCH,DEPARTMENT_USER_DEPARTMENT,DEPARTMENT_NO_SEARCH"
post_user_steps

if [ "$PHOENIX_DEMO_DATA" = "true" ] || [ "$PHOENIX_DEMO_DATA" = "1" ]; then
  # not again in a continued run
  if [ "$(sql "SELECT (SELECT COUNT(*) FROM trial) + (SELECT COUNT(*) FROM proband);")" = "0" ]; then
    echo "Loading demo data..."
    run_dbtool --load_demo_data || run_dbtool -ldd -f || true
  fi
fi

clear_ctsms_caches

touch "$MARKER"
echo "Init finished. Credentials written to ${CRED_FILE}"
