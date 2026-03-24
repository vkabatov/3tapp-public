#!/usr/bin/env bash
###############################################################################
# 3tapp App Tier Deployment Script
#
# Installs and configures the app tier Flask API with Gunicorn (HTTPS).
# Run on the app host as root: sudo ./deploy-app.sh
#
# What this script does:
#   1.  Detects OS (RHEL vs Ubuntu)
#   2.  Installs Python 3 and pip
#   3.  Creates application user and directories
#   4.  Copies app tier code to APP_DIR/app/
#   5.  Deploys wildcard certificates
#   6.  Sets up Python virtual environment and installs dependencies
#   7.  Copies config.env to APP_DIR/deploy/ (for systemd EnvironmentFile)
#   8.  Installs and enables systemd service
#   9.  Opens firewall port for APP_PORT
#   10. Registers app tier info in the DB
#   11. Runs health checks
###############################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source shared functions and configuration
source "${SCRIPT_DIR}/functions.sh"
load_config

# --- Pre-flight checks -------------------------------------------------------

require_root
detect_os
detect_mode

# In modes 1 and 2, app tier is merged into web tier. Skip standalone deployment.
# Check this BEFORE cert/prereq checks to avoid failures on machines that don't need them.
if [ "$DEPLOY_MODE" -eq 1 ]; then
    log_info "Mode 1 (All-in-One): App tier logic is embedded in web tier. Skipping standalone app deployment."
    exit 0
fi
if [ "$DEPLOY_MODE" -eq 2 ]; then
    log_info "Mode 2 (Two-Tier): App tier logic is embedded in web tier. Skipping standalone app deployment."
    exit 0
fi

check_certificates
check_db_password

log_info "=== 3tapp App Tier Deployment ==="
log_info "App Host: ${APP_HOST}"
log_info "App Port: ${APP_PORT}"
log_info "DB Host: ${DB_HOST}"
log_info "DB Port: ${DB_PORT}"
log_info "Deploy Mode: ${DEPLOY_MODE}"

# --- Install prerequisites ---------------------------------------------------

log_info "Installing prerequisites..."
check_python

if [ "$OS_FAMILY" = "rhel" ]; then
    install_packages python3 python3-pip python3-devel gcc
elif [ "$OS_FAMILY" = "debian" ]; then
    install_packages python3 python3-pip python3-venv python3-dev build-essential
fi

# --- Create application user and directories ---------------------------------

create_app_user
create_app_dirs
mkdir -p "${APP_DIR}/deploy"

# --- Copy application code ---------------------------------------------------

log_info "Deploying app tier code..."
cp "${SCRIPT_DIR}/../app/app.py"           "${APP_DIR}/app/"
cp "${SCRIPT_DIR}/../app/requirements.txt" "${APP_DIR}/app/"
cp "${SCRIPT_DIR}/../app/gunicorn.conf.py" "${APP_DIR}/app/"
chown -R "${APP_USER}:${APP_USER}" "${APP_DIR}/app/"
log_ok "App tier code deployed to ${APP_DIR}/app/"

# --- Copy config.env for systemd EnvironmentFile -----------------------------

cp "${SCRIPT_DIR}/config.env" "${APP_DIR}/deploy/config.env"
chmod 640 "${APP_DIR}/deploy/config.env"
chown "root:${APP_USER}" "${APP_DIR}/deploy/config.env"
log_ok "config.env deployed to ${APP_DIR}/deploy/ (mode 640)"

# --- Deploy certificates -----------------------------------------------------

deploy_certificates

# The app tier Gunicorn process runs as APP_USER and needs read access to certs.
# Grant read permission on the private key to the app user via ACL (preferred)
# or by adding the user to the key file's group and setting group-readable.
if [ "$OS_FAMILY" = "rhel" ]; then
    KEY_PATH="/etc/pki/tls/private/privkey.pem"
elif [ "$OS_FAMILY" = "debian" ]; then
    KEY_PATH="/etc/ssl/private/privkey.pem"
fi

if command -v setfacl &>/dev/null; then
    setfacl -m "u:${APP_USER}:r" "$KEY_PATH"
    log_ok "Certificate read access granted to ${APP_USER} (ACL)"
else
    # Fallback: set group ownership to APP_USER's group and make group-readable
    chgrp "${APP_USER}" "$KEY_PATH"
    chmod 640 "$KEY_PATH"
    log_ok "Certificate read access granted to ${APP_USER} (group ownership)"
fi

# --- Set up Python virtual environment ---------------------------------------

log_info "Setting up Python virtual environment..."
setup_python_venv "${APP_DIR}/app/venv" "${APP_DIR}/app/requirements.txt"
chown -R "${APP_USER}:${APP_USER}" "${APP_DIR}/app/venv"

# --- Install and start systemd service ---------------------------------------

install_service "3tapp-app.service"
enable_service "3tapp-app.service"

# --- SELinux and Firewall ------------------------------------------------------

disable_selinux
disable_firewall

# --- Register app tier in DB --------------------------------------------------

log_info "Registering app tier in database..."
APP_HOSTNAME=$(hostname)
APP_IP=$(hostname -I | awk '{print $1}')

# Connect to DB and update app_info. Values are passed via environment
# variables to avoid shell-to-Python injection issues.
# This may fail if DB is not yet deployed -- warn but don't fail.
if REG_DB_HOST="$DB_HOST" REG_DB_PORT="$DB_PORT" REG_DB_USER="$DB_USER" \
   REG_DB_PASS="$DB_PASS" REG_DB_NAME="$DB_NAME" REG_STACK="$STACK_NAME" \
   REG_HOSTNAME="$APP_HOSTNAME" REG_IP="$APP_IP" REG_PORT="$APP_PORT" \
   "${APP_DIR}/app/venv/bin/python3" -c "
import os, pymysql
conn = pymysql.connect(
    host=os.environ['REG_DB_HOST'],
    port=int(os.environ['REG_DB_PORT']),
    user=os.environ['REG_DB_USER'],
    password=os.environ['REG_DB_PASS'],
    database=os.environ['REG_DB_NAME'],
    charset='utf8mb4',
)
with conn.cursor() as cur:
    cur.execute(
        'UPDATE app_info SET stack_name=%s, hostname=%s, ip_address=%s, '
        'port=%s, last_updated=NOW() WHERE tier=%s',
        (os.environ['REG_STACK'], os.environ['REG_HOSTNAME'],
         os.environ['REG_IP'], int(os.environ['REG_PORT']), 'app')
    )
conn.commit()
conn.close()
" 2>/dev/null; then
    log_ok "App tier registered in database"
else
    log_warn "Could not register app tier in database (DB may not be deployed yet)"
fi

# --- Health checks ------------------------------------------------------------

log_info "Running health checks..."
check_service_health "3tapp-app.service"

# Wait briefly for Gunicorn to start, then test the endpoint
sleep 2
check_http_health "https://127.0.0.1:${APP_PORT}/health" "App tier /health"

# --- Summary ------------------------------------------------------------------

log_info "=== App Tier Deployment Complete ==="
log_info "Listening: 0.0.0.0:${APP_PORT} (HTTPS)"
log_info "Code: ${APP_DIR}/app/"
log_info "Venv: ${APP_DIR}/app/venv/"
log_info "Service: 3tapp-app.service"
log_info "DB target: ${DB_HOST}:${DB_PORT}"
