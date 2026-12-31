#!/usr/bin/env bash
# Sets up a new AlmaLinux 10 host, up to its secrets and its data. RUNBOOK.md, "Set up a new host", has the steps
# around it. Run as root, in a copy of this checkout with `caddy`, `news-backend.jar` and `news-scraper.jar` in it.
# It starts only Postgres. Running it again is safe while the services are stopped: data, secrets and passwords stay.
set -euo pipefail

APP_USER=rene
APPS=/srv/mostreadnews
BACKUP_HOME=/var/lib/dbbackup
PG_BIN=/usr/pgsql-19/bin
PG_HOME=/var/lib/pgsql/19
PG_CONF=/etc/news-postgres
SERVICES=(caddy light-python-fetcher news-backend news-scraper)

step() { printf '\n== %s\n' "$*"; }
fail() { echo "STOPPED: $*" >&2; exit 1; }
as_app() { (cd / && runuser -u "$APP_USER" -- "$@"); }
sql() { (cd / && runuser -u postgres -- psql -Xq -v ON_ERROR_STOP=1 "$@"); }

check_before() {
  [[ $EUID == 0 ]] || fail "run it with sudo."
  [[ $(uname -n) == news-prod ]] || fail "this is $(uname -n). For a new host: hostnamectl set-hostname news-prod"
  [[ -s /home/$APP_USER/.ssh/authorized_keys ]] || fail "$APP_USER has no SSH key here, and this turns passwords off."
  local each
  for each in caddy news-backend.jar news-scraper.jar; do [[ -s $each ]] || fail "$each is not in $PWD."; done
  for each in "${SERVICES[@]}"; do
    if systemctl is-active -q "$each"; then fail "$each is running. This is for a host that is not live."; fi
  done
}

packages() {
  step "Packages"
  dnf install -y -q epel-release dnf-plugins-core
  dnf config-manager --set-enabled crb
  rpm -q pgdg-redhat-repo > /dev/null || dnf install -y -q \
    https://download.postgresql.org/pub/repos/yum/reporpms/EL-10-x86_64/pgdg-redhat-repo-latest.noarch.rpm
  dnf config-manager --set-disabled 'pgdg1[0-8]' 2> /dev/null || true
  dnf install -y -q firewalld fail2ban cronie git rsync tar hostname jq rclone zstd openssl langpacks-en python3-pip \
    java-25-openjdk-headless ImageMagick ImageMagick-heic postgresql19-server postgresql19-contrib
  # The package brings the user, the unit and the folders. Its program is replaced, and must never come back.
  rpm -q caddy > /dev/null || dnf install -y -q caddy
  grep -qx 'exclude=caddy' /etc/dnf/dnf.conf || echo 'exclude=caddy' >> /etc/dnf/dnf.conf
}

system() {
  step "The system"
  timedatectl set-timezone UTC
  # Without this folder the journal is in memory only.
  mkdir -p /var/log/journal
  systemd-tmpfiles --create --prefix /var/log/journal
  systemctl restart systemd-journald
  journalctl --flush
  # The first file wins, and the provider's own may allow passwords.
  local ssh=/etc/ssh/sshd_config.d/01-no-passwords.conf
  printf '%s no\n' PasswordAuthentication KbdInteractiveAuthentication PermitRootLogin > "$ssh"
  chmod 600 "$ssh"
  sshd -t
  systemctl reload sshd
  systemctl enable -q --now firewalld crond
  firewall-cmd -q --permanent --add-service=ssh --add-service=http --add-service=https
  firewall-cmd -q --permanent --remove-service=cockpit
  firewall-cmd -q --reload
  printf '[sshd]\nenabled = true\n' > /etc/fail2ban/jail.d/sshd.conf
  systemctl enable -q fail2ban
  systemctl restart fail2ban
  if [[ -e /etc/selinux/config ]]; then
    sed -i 's/^SELINUX=.*/SELINUX=permissive/' /etc/selinux/config
    setenforce 0 || true
  fi
  echo "Open: $(firewall-cmd --list-services)"
}

edge_and_images() {
  step "Caddy and ImageMagick"
  install -m 755 caddy /usr/bin/caddy
  install -m 644 Caddyfile /etc/caddy/Caddyfile
  install -d -m 755 /etc/systemd/system/caddy.service.d
  install -m 644 systemd/caddy.service.d/override.conf /etc/systemd/system/caddy.service.d/
  caddy version
  install -m 644 imagemagick/policy.xml /etc/ImageMagick-7/policy.xml
  magick -size 9x9 xc:red avif:/dev/null
  if magick -size 9x9 xc:red png:/dev/null 2> /dev/null; then fail "the policy lets ImageMagick write PNG."; fi
}

services() {
  step "The services"
  local dir sidecar=$APPS/light-python-fetcher
  for dir in "" /scraper /backend /backend/releases /backend/logs; do
    install -d -m 755 -o "$APP_USER" -g "$APP_USER" "$APPS$dir"
  done
  # The deploys replace these. The backend's is a link, as its deploy leaves it.
  install -m 644 -o "$APP_USER" -g "$APP_USER" news-scraper.jar "$APPS/scraper/"
  install -m 644 -o "$APP_USER" -g "$APP_USER" news-backend.jar "$APPS/backend/releases/first.jar"
  as_app ln -sfn "$APPS/backend/releases/first.jar" "$APPS/backend/news-backend.jar"

  [[ -d $sidecar/.git ]] || as_app git clone -q https://github.com/reneroost/light-python-fetcher.git "$sidecar"
  [[ -d $sidecar/.venv ]] || as_app python3 -m venv "$sidecar/.venv"
  as_app "$sidecar/.venv/bin/pip" install -q --disable-pip-version-check -r "$sidecar/requirements.txt"

  install -m 644 systemd/news-{backend,scraper}.service "$sidecar/systemd/light-python-fetcher.service" /etc/systemd/system/
  systemctl daemon-reload
  # What the two deploys run, one unit per command.
  for dir in news-scraper news-backend; do
    echo "$APP_USER ALL=(ALL) NOPASSWD: /usr/bin/systemctl restart $dir.service, /usr/bin/systemctl is-active $dir.service"
  done > sudoers.new
  visudo -c -q -f sudoers.new
  install -m 440 sudoers.new /etc/sudoers.d/news-deploy
}

postgres() {
  step "Postgres"
  if [[ ! -s $PG_HOME/data/PG_VERSION ]]; then
    PGSETUP_INITDB_OPTIONS="--encoding=UTF8 --locale=en_US.UTF-8 --locale-provider=icu --icu-locale=en-US \
      --data-checksums --auth-local=peer --auth-host=scram-sha-256" "$PG_BIN/postgresql-19-setup" initdb
  fi
  install -d -m 755 "$PG_CONF"
  install -m 644 postgres/{postgresql,pg_hba,pg_ident}.conf "$PG_CONF/"
  grep -qxF "include '$PG_CONF/postgresql.conf'" "$PG_HOME/data/postgresql.conf" \
    || printf "\ninclude '%s/postgresql.conf'\n" "$PG_CONF" >> "$PG_HOME/data/postgresql.conf"
  if [[ ! -s $PG_CONF/server.crt || ! -s $PG_HOME/server.key ]]; then
    (umask 077 && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 7300 \
      -subj "/CN=news-prod Postgres" -addext "subjectAltName=DNS:localhost,IP:127.0.0.1,IP:::1" \
      -keyout "$PG_HOME/server.key" -out "$PG_HOME/server.crt" 2> /dev/null)
    chown postgres:postgres "$PG_HOME/server.key"
    install -m 644 "$PG_HOME/server.crt" "$PG_CONF/server.crt"
  fi
  systemctl enable -q postgresql-19
  systemctl restart postgresql-19

  sql <<'SQL'
SELECT format('CREATE ROLE %I LOGIN', r) FROM unnest(ARRAY['news_owner', 'news_backend_app', 'news_scraper_app',
  'news_auditor', 'news_backup', 'news_test_owner']) r WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = r) \gexec
ALTER ROLE news_auditor BYPASSRLS CONNECTION LIMIT 2;
ALTER ROLE news_auditor SET default_transaction_read_only = on;
ALTER ROLE news_auditor SET statement_timeout = '60s';
GRANT pg_monitor TO news_auditor;
-- pg_dump reads past row-level security only with BYPASSRLS.
ALTER ROLE news_backup BYPASSRLS CONNECTION LIMIT 2;
ALTER ROLE news_backup SET default_transaction_read_only = on;
GRANT pg_read_all_data TO news_backup;
-- So that a test cannot use up production's connections.
ALTER ROLE news_test_owner CONNECTION LIMIT 15;
SELECT format('CREATE DATABASE %I OWNER %I', d, o) FROM (VALUES ('news', 'news_owner'), ('news_test', 'news_test_owner')) v(d, o)
  WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = d) \gexec
\connect news
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements SCHEMA extensions;
GRANT USAGE ON SCHEMA extensions TO news_auditor;
SQL
}

# The server is sent the password's SCRAM hash, so the password reaches no log. Nor does the hash reach the
# statistics.
set_password() {
  local hash
  # shellcheck disable=SC2016 # the dollars are the hash's own
  hash=$(printf %s "$2" | python3 -I -c '
import base64, hashlib, hmac, os, sys
salt, rounds = os.urandom(16), 4096
salted = hashlib.pbkdf2_hmac("sha256", sys.stdin.buffer.read(), salt, rounds)
stored = hashlib.sha256(hmac.digest(salted, b"Client Key", "sha256")).digest()
server = hmac.digest(salted, b"Server Key", "sha256")
b64 = lambda raw: base64.b64encode(raw).decode()
print(f"SCRAM-SHA-256${rounds}:{b64(salt)}${b64(stored)}:{b64(server)}")')
  sql <<< "SET pg_stat_statements.track_utility = off; ALTER ROLE $1 PASSWORD '$hash';"
}

# An empty file with its owner and mode, for a person to fill: <path> <mode> <user:group>
secret() { [[ -e $1 ]] || install -m "$2" -o "${3%:*}" -g "${3#*:}" /dev/null "$1"; }

secrets() {
  step "The database's passwords, and the places of the other secrets"
  local service role password file
  install -d -m 700 /etc/spring-env-var
  for service in news-backend news-scraper; do
    role=${service//-/_}_app file=/etc/spring-env-var/$service-secrets
    secret "$file" 600 root:root
    if ! grep -q '^DATABASE_PASSWORD=.' "$file"; then
      password=$(openssl rand -hex 24)
      set_password "$role" "$password"
      cat >> "$file" <<ENV
DATABASE_URL=jdbc:postgresql://localhost:5432/news
DATABASE_USERNAME=$role
DATABASE_PASSWORD=$password
DATABASE_SSL_ROOT_CERT=$PG_CONF/server.crt
ENV
    fi
  done
  if [[ ! -e /root/news-db-passwords ]]; then
    install -m 600 /dev/null /root/news-db-passwords
    for role in news_owner news_auditor news_test_owner; do
      password=$(openssl rand -hex 24)
      set_password "$role" "$password"
      echo "$role $password" >> /root/news-db-passwords
    done
  fi

  secret /etc/caddy/backend.env 600 caddy:caddy
  secret /etc/caddy/.monitor-password 640 root:caddy
  secret /etc/caddy/.my-bookmarks-password 640 root:caddy
  id dbbackup > /dev/null 2>&1 \
    || useradd --system --create-home --home-dir "$BACKUP_HOME" --shell /sbin/nologin dbbackup
  install -d -m 700 -o dbbackup -g dbbackup "$BACKUP_HOME"/.config{,/rclone,/backup}
  secret "$BACKUP_HOME/.config/rclone/rclone.conf" 600 dbbackup:dbbackup
  secret "$BACKUP_HOME/.config/backup/discord-webhook" 600 dbbackup:dbbackup
  secret "$BACKUP_HOME/.config/backup/healthchecks-url" 600 dbbackup:dbbackup
}

backup() {
  step "The backup"
  install -m 755 backup/{news-db-backup,check-backup}.sh /usr/local/bin/
  install -m 644 backup/discord-notify.sh /usr/local/lib/
  install -m 644 backup/news-db-backup.cron /etc/cron.d/news-db-backup
}

check_after() {
  step "Result"
  sql -d news -At -c "SELECT 'Postgres ' || current_setting('server_version') || ', collation ' || datlocale
    FROM pg_database WHERE datname = 'news'"
  (cd / && runuser -u dbbackup -- "$PG_BIN/pg_dump" -U news_backup --schema-only news > /dev/null)
  if [[ -d /etc/selinux ]]; then restorecon -R /etc/caddy /usr/bin/caddy "$PG_CONF" "$PG_HOME" 2> /dev/null || true; fi
  echo "The passwords of news_owner, news_auditor and news_test_owner are in /root/news-db-passwords."
  echo "Still empty, for you to fill:"
  find /etc/caddy "$BACKUP_HOME/.config" -type f -empty -printf '  %p\n'
  echo "And news-scraper's API keys go into /etc/spring-env-var/news-scraper-secrets."
  echo "DONE. Next: the secrets, the data, then the services."
}

main() {
  cd "$(dirname "$(realpath "$0")")"
  check_before
  packages
  system
  edge_and_images
  services
  postgres
  secrets
  backup
  check_after
}

main "$@"
