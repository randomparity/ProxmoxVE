#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: tteck (tteckster) | Co-Author: Slaviša Arežina (tremor021), remz1337
# Hardening: dedicated user, generated admin password, build --optimized
# License: MIT | https://github.com/community-scripts/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/keycloak/keycloak

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

JAVA_VERSION=21 setup_java
PG_VERSION=16 setup_postgresql

msg_info "Configuring PostgreSQL"
DB_NAME="keycloak"
DB_USER="keycloak"
DB_PASS="$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | cut -c1-25)"
$STD sudo -u postgres psql -c "CREATE USER $DB_USER WITH PASSWORD '$DB_PASS';"
$STD sudo -u postgres psql -c "CREATE DATABASE $DB_NAME WITH OWNER $DB_USER ENCODING 'UTF8';"
$STD sudo -u postgres psql -c "GRANT ALL PRIVILEGES ON DATABASE $DB_NAME TO $DB_USER;"
{
  echo "Keycloak-Credentials"
  echo "Database User: $DB_USER"
  echo "Database Password: $DB_PASS"
  echo "Database Name: $DB_NAME"
} >>~/keycloak.creds
msg_ok "Configured PostgreSQL"

fetch_and_deploy_gh_release "keycloak_app" "keycloak/keycloak" "prebuild" "latest" "/opt/keycloak" "keycloak-*.tar.gz"

msg_info "Configuring Keycloak"
JAVA_HOME="/usr/lib/jvm/temurin-21-jdk-amd64"
# Dedicated unprivileged service account (home = install dir for kcadm/data writes)
if ! id keycloak &>/dev/null; then
  useradd --system --home-dir /opt/keycloak --shell /usr/sbin/nologin keycloak
fi

cat <<EOF >/opt/keycloak/conf/keycloak.conf
db=postgres
db-username=$DB_USER
db-password=$DB_PASS
db-url=jdbc:postgresql://localhost/$DB_NAME
http-enabled=true
health-enabled=true
metrics-enabled=true
# Testing default: don't enforce a fixed hostname. For a reverse proxy,
# comment the next line and set hostname + proxy-headers below.
hostname-strict=false
#hostname=keycloak.example.com
#proxy-headers=xforwarded
EOF
chown -R keycloak:keycloak /opt/keycloak
chmod 600 /opt/keycloak/conf/keycloak.conf

# Bake build-time options into the image once -> fast, optimized startups
$STD runuser -u keycloak -- env JAVA_HOME="$JAVA_HOME" /opt/keycloak/bin/kc.sh build --db=postgres
msg_ok "Configured Keycloak"

msg_info "Creating Admin User"
ADMIN_USER="admin"
ADMIN_PASS="$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | cut -c1-25)"
# Transient start with bootstrap creds: this seeds the master-realm admin in
# the DB, after which the bootstrap variables are never needed again.
runuser -u keycloak -- env JAVA_HOME="$JAVA_HOME" \
  KC_BOOTSTRAP_ADMIN_USERNAME="$ADMIN_USER" \
  KC_BOOTSTRAP_ADMIN_PASSWORD="$ADMIN_PASS" \
  /opt/keycloak/bin/kc.sh start --optimized &>/tmp/kc-bootstrap.log &
KC_PID=$!

for _ in $(seq 1 60); do
  if runuser -u keycloak -- env JAVA_HOME="$JAVA_HOME" \
    /opt/keycloak/bin/kcadm.sh config credentials \
    --server http://localhost:8080 --realm master \
    --user "$ADMIN_USER" --password "$ADMIN_PASS" &>/dev/null; then
    break
  fi
  sleep 5
done
kill "$KC_PID" &>/dev/null || true
wait "$KC_PID" 2>/dev/null || true
{
  echo ""
  echo "Keycloak-Admin"
  echo "Admin User: $ADMIN_USER"
  echo "Admin Password: $ADMIN_PASS"
} >>~/keycloak.creds
msg_ok "Created Admin User"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/keycloak.service
[Unit]
Description=Keycloak
Requires=postgresql.service
After=network-online.target postgresql.service
Wants=network-online.target

[Service]
Type=exec
User=keycloak
Group=keycloak
WorkingDirectory=/opt/keycloak
Environment="JAVA_HOME=$JAVA_HOME"
ExecStart=/opt/keycloak/bin/kc.sh start --optimized
ExecStop=/opt/keycloak/bin/kc.sh stop
Restart=on-failure
RestartSec=5
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now keycloak
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
