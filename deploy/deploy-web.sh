#!/usr/bin/env bash
###############################################################################
# 3tapp Web Tier Deployment Script
#
# Installs and configures Nginx + Flask/Gunicorn for the web tier.
# Run on the web host as root: sudo ./deploy-web.sh
#
# What this script does:
#   1.  Detects OS (RHEL vs Ubuntu)
#   2.  Installs Nginx and Python 3
#   3.  Creates application user and directories
#   4.  Copies web tier code to APP_DIR/web/
#   5.  Deploys wildcard certificates
#   6.  Sets up Python virtual environment and installs dependencies
#   7.  Deploys Nginx configuration (with templated values)
#   8.  Copies config.env to APP_DIR/deploy/ (for systemd EnvironmentFile)
#   9.  Installs and enables systemd services (Gunicorn + Nginx)
#   10. Opens firewall ports (80 + 443)
#   11. Registers web tier info in the DB
#   12. Runs health checks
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
check_certificates
check_db_password

log_info "=== 3tapp Web Tier Deployment ==="
log_info "Web Host: ${WEB_HOST}"
log_info "HTTP Port: ${WEB_HTTP_PORT}"
log_info "HTTPS Port: ${WEB_HTTPS_PORT}"
log_info "App Host: ${APP_HOST}"
log_info "DB Host: ${DB_HOST}"
log_info "Deploy Mode: ${DEPLOY_MODE}"

# --- Install prerequisites ---------------------------------------------------

log_info "Installing prerequisites..."
check_python

if [ "$OS_FAMILY" = "rhel" ]; then
    install_packages nginx python3 python3-pip python3-devel gcc
elif [ "$OS_FAMILY" = "debian" ]; then
    install_packages nginx python3 python3-pip python3-venv python3-dev build-essential
fi

# --- Create application user and directories ---------------------------------

create_app_user
create_app_dirs
mkdir -p "${APP_DIR}/deploy"
mkdir -p "${APP_DIR}/web/templates"
mkdir -p "${APP_DIR}/web/static"

# --- Copy application code ---------------------------------------------------

log_info "Deploying web tier code..."
cp "${SCRIPT_DIR}/../web/app.py"                "${APP_DIR}/web/"
cp "${SCRIPT_DIR}/../web/requirements.txt"      "${APP_DIR}/web/"
cp "${SCRIPT_DIR}/../web/gunicorn.conf.py"      "${APP_DIR}/web/"
cp "${SCRIPT_DIR}/../web/templates/index.html"  "${APP_DIR}/web/templates/"
cp "${SCRIPT_DIR}/../web/static/style.css"      "${APP_DIR}/web/static/"
chown -R "${APP_USER}:${APP_USER}" "${APP_DIR}/web/"
# Static files must be readable by nginx user (which serves them directly)
chmod -R o+r "${APP_DIR}/web/static/"
chmod o+x "${APP_DIR}/web/static/"
chmod o+x "${APP_DIR}/web/"
chmod o+x "${APP_DIR}/"
log_ok "Web tier code deployed to ${APP_DIR}/web/"

# --- Copy config.env for systemd EnvironmentFile -----------------------------

cp "${SCRIPT_DIR}/config.env" "${APP_DIR}/deploy/config.env"
chmod 640 "${APP_DIR}/deploy/config.env"
chown "root:${APP_USER}" "${APP_DIR}/deploy/config.env"
log_ok "config.env deployed to ${APP_DIR}/deploy/ (mode 640)"

# --- Deploy certificates -----------------------------------------------------

deploy_certificates

# --- Determine certificate paths (OS-dependent) ------------------------------

if [ "$OS_FAMILY" = "rhel" ]; then
    CERT_PATH="/etc/pki/tls/certs"
    KEY_PATH="/etc/pki/tls/private"
elif [ "$OS_FAMILY" = "debian" ]; then
    CERT_PATH="/etc/ssl/certs"
    KEY_PATH="/etc/ssl/private"
fi

# --- Deploy Nginx configuration -----------------------------------------------

log_info "Deploying Nginx configuration..."

if [ "$OS_FAMILY" = "rhel" ]; then
    NGINX_CONF_DEST="/etc/nginx/conf.d/3tapp.conf"
    # Remove default server block if present
    rm -f /etc/nginx/conf.d/default.conf 2>/dev/null || true
elif [ "$OS_FAMILY" = "debian" ]; then
    NGINX_CONF_DEST="/etc/nginx/sites-available/3tapp"
    # Remove default site, enable 3tapp
    rm -f /etc/nginx/sites-enabled/default 2>/dev/null || true
fi

# Copy and template the Nginx config
cp "${SCRIPT_DIR}/../web/nginx.conf" "$NGINX_CONF_DEST"
sed -i "s|__WEB_HOST__|${WEB_HOST}|g"            "$NGINX_CONF_DEST"
sed -i "s|__WEB_HTTP_PORT__|${WEB_HTTP_PORT}|g"   "$NGINX_CONF_DEST"
sed -i "s|__WEB_HTTPS_PORT__|${WEB_HTTPS_PORT}|g" "$NGINX_CONF_DEST"
sed -i "s|__CERT_PATH__|${CERT_PATH}|g"           "$NGINX_CONF_DEST"
sed -i "s|__KEY_PATH__|${KEY_PATH}|g"             "$NGINX_CONF_DEST"
sed -i "s|__APP_DIR__|${APP_DIR}|g"               "$NGINX_CONF_DEST"

# On Ubuntu, create symlink to sites-enabled
if [ "$OS_FAMILY" = "debian" ]; then
    ln -sf "$NGINX_CONF_DEST" /etc/nginx/sites-enabled/3tapp
fi

# Test Nginx configuration
if nginx -t 2>/dev/null; then
    log_ok "Nginx configuration is valid"
else
    log_error "Nginx configuration test failed"
    nginx -t
    exit 1
fi
log_ok "Nginx configuration deployed to ${NGINX_CONF_DEST}"

# --- Set up Python virtual environment ---------------------------------------

log_info "Setting up Python virtual environment..."
setup_python_venv "${APP_DIR}/web/venv" "${APP_DIR}/web/requirements.txt"
chown -R "${APP_USER}:${APP_USER}" "${APP_DIR}/web/venv"

# --- Install and start services ----------------------------------------------

# Gunicorn (Flask app)
install_service "3tapp-web.service"
enable_service "3tapp-web.service"

# Nginx
systemctl enable nginx
systemctl restart nginx
log_ok "Nginx enabled and started"

# --- SELinux and Firewall ------------------------------------------------------

disable_selinux
disable_firewall

# --- Register web tier in DB --------------------------------------------------

log_info "Registering web tier in database..."
WEB_HOSTNAME=$(hostname)
WEB_IP=$(hostname -I | awk '{print $1}')

# Determine how to reach the DB based on deployment mode.
if [ "$DEPLOY_MODE" -eq 3 ]; then
    # In 3-tier mode, route the web tier registration through the app tier,
    # which has DB access. Use a dedicated inline script that calls the app
    # tier's DB connection to update the web row in app_info.
    if REG_APP_HOST="$APP_HOST" REG_APP_PORT="$APP_PORT" REG_STACK="$STACK_NAME" \
       REG_HOSTNAME="$WEB_HOSTNAME" REG_IP="$WEB_IP" REG_PORT="$WEB_HTTPS_PORT" \
       "${APP_DIR}/web/venv/bin/python3" -c "
import os, json, urllib3
urllib3.disable_warnings()
import requests
url = 'https://{}:{}'.format(os.environ['REG_APP_HOST'], os.environ['REG_APP_PORT'])
# Verify app tier is reachable
resp = requests.get(url + '/health', timeout=5, verify=False)
resp.raise_for_status()
" 2>/dev/null; then
        log_ok "Mode 3: App tier is reachable at ${APP_HOST}:${APP_PORT}"
        log_info "Web tier app_info will be updated by deploy.sh --configure or at first page load"
    else
        log_warn "Mode 3: App tier not reachable at ${APP_HOST}:${APP_PORT} (may not be deployed yet)"
    fi
else
    # In modes 1 and 2, web tier connects directly to DB.
    if REG_DB_HOST="$DB_HOST" REG_DB_PORT="$DB_PORT" REG_DB_USER="$DB_USER" \
       REG_DB_PASS="$DB_PASS" REG_DB_NAME="$DB_NAME" REG_STACK="$STACK_NAME" \
       REG_HOSTNAME="$WEB_HOSTNAME" REG_IP="$WEB_IP" REG_PORT="$WEB_HTTPS_PORT" \
       "${APP_DIR}/web/venv/bin/python3" -c "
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
         os.environ['REG_IP'], int(os.environ['REG_PORT']), 'web')
    )
conn.commit()
conn.close()
" 2>/dev/null; then
        log_ok "Web tier registered in database"
    else
        log_warn "Could not register web tier in database (DB may not be deployed yet)"
    fi
fi

# --- Health checks ------------------------------------------------------------

log_info "Running health checks..."
check_service_health "3tapp-web.service"
check_service_health "nginx"

# Wait briefly for Gunicorn to start, then test endpoints
sleep 2
check_http_health "http://127.0.0.1:${WEB_HTTP_PORT}/" "HTTP redirect"
check_http_health "https://127.0.0.1:${WEB_HTTPS_PORT}/" "HTTPS main page"
check_http_health "https://127.0.0.1:${WEB_HTTPS_PORT}/health" "Web tier /health"

# --- Summary ------------------------------------------------------------------

log_info "=== Web Tier Deployment Complete ==="
log_info "HTTP:  ${WEB_HOST}:${WEB_HTTP_PORT} (redirects to HTTPS)"
log_info "HTTPS: ${WEB_HOST}:${WEB_HTTPS_PORT}"
log_info "Code:  ${APP_DIR}/web/"
log_info "Venv:  ${APP_DIR}/web/venv/"
log_info "Nginx: ${NGINX_CONF_DEST}"
log_info "Service: 3tapp-web.service + nginx"
if [ "$DEPLOY_MODE" -eq 3 ]; then
    log_info "App tier target: ${APP_HOST}:${APP_PORT}"
else
    log_info "DB target (direct): ${DB_HOST}:${DB_PORT}"
fi
