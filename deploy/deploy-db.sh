#!/usr/bin/env bash
###############################################################################
# 3tapp DB Tier Deployment Script
#
# Installs and configures MariaDB for the 3tapp application.
# Run on the DB host as root: sudo ./deploy-db.sh
#
# What this script does:
#   1. Detects OS (RHEL vs Ubuntu)
#   2. Installs MariaDB server
#   3. Deploys 3tapp MariaDB configuration
#   4. Enables and starts MariaDB
#   5. Secures the installation (removes test DB, anonymous users)
#   6. Creates the application database and tables (init.sql)
#   7. Creates the application database user with host-specific grants
#   8. Opens firewall port for DB_PORT
#   9. Runs health checks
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
check_db_password

log_info "=== 3tapp DB Tier Deployment ==="
log_info "DB Host: ${DB_HOST}"
log_info "DB Port: ${DB_PORT}"
log_info "DB Name: ${DB_NAME}"
log_info "DB User: ${DB_USER}"
log_info "Deploy Mode: ${DEPLOY_MODE}"

# --- Install MariaDB ---------------------------------------------------------

log_info "Installing MariaDB server..."
if [ "$OS_FAMILY" = "rhel" ]; then
    install_packages mariadb-server mariadb
elif [ "$OS_FAMILY" = "debian" ]; then
    install_packages mariadb-server mariadb-client
fi

# --- Deploy configuration ----------------------------------------------------

log_info "Deploying MariaDB configuration..."
if [ "$OS_FAMILY" = "rhel" ]; then
    MARIADB_CNF="/etc/my.cnf.d/3tapp-server.cnf"
elif [ "$OS_FAMILY" = "debian" ]; then
    MARIADB_CNF="/etc/mysql/mariadb.conf.d/99-3tapp-server.cnf"
fi
cp "${SCRIPT_DIR}/../db/mariadb-server.cnf" "$MARIADB_CNF"
# Apply configured port (overrides the default 3306 in the template)
sed -i "s/^port = .*/port = ${DB_PORT}/" "$MARIADB_CNF"
log_ok "Configuration deployed to ${MARIADB_CNF} (port=${DB_PORT})"

# --- Enable and start MariaDB ------------------------------------------------

systemctl enable mariadb
systemctl restart mariadb
log_ok "MariaDB enabled and started"

# Wait for MariaDB to be ready
log_info "Waiting for MariaDB to accept connections..."
for i in $(seq 1 10); do
    if mysqladmin ping --silent 2>/dev/null; then
        log_ok "MariaDB is ready"
        break
    fi
    if [ "$i" -eq 10 ]; then
        log_error "MariaDB did not become ready in time"
        exit 1
    fi
    sleep 1
done

# --- Secure installation -----------------------------------------------------

log_info "Securing MariaDB installation..."

# Remove anonymous users, test database, and disallow remote root login.
# This replicates mysql_secure_installation non-interactively.
mysql -u root <<'SECURE_SQL'
DELETE FROM mysql.user WHERE User='';
DELETE FROM mysql.user WHERE User='root' AND Host NOT IN ('localhost', '127.0.0.1', '::1');
DROP DATABASE IF EXISTS test;
DELETE FROM mysql.db WHERE Db='test' OR Db='test\\_%';
FLUSH PRIVILEGES;
SECURE_SQL
log_ok "MariaDB installation secured"

# --- Initialize database and schema ------------------------------------------

log_info "Initializing application database and schema..."
mysql -u root < "${SCRIPT_DIR}/../db/init.sql"
log_ok "Database '${DB_NAME}' and tables created"

# --- Create application user with host-specific grants -----------------------

log_info "Creating application database user..."

# Escape single quotes in DB_PASS for safe SQL interpolation.
DB_PASS_ESCAPED="${DB_PASS//\'/\\\'}"

# Resolve a host value to its IP address (if it's a FQDN).
# Adds both the original value and the resolved IP to GRANT_HOSTS.
resolve_and_add_grant_host() {
    local host_val="$1"
    GRANT_HOSTS+=("$host_val")
    # If the value looks like a FQDN (contains a dot and is not an IP),
    # also resolve it and grant for the IP address.
    if [[ "$host_val" =~ [a-zA-Z] ]]; then
        local resolved_ip
        resolved_ip=$(getent ahosts "$host_val" 2>/dev/null | awk 'NR==1{print $1}')
        if [ -n "$resolved_ip" ] && [ "$resolved_ip" != "$host_val" ]; then
            GRANT_HOSTS+=("$resolved_ip")
            log_info "Resolved ${host_val} -> ${resolved_ip} (granting both)"
        fi
    fi
}

# Determine which host(s) the app user connects from based on deployment mode.
GRANT_HOSTS=()
case "$DEPLOY_MODE" in
    1)
        # All-in-one: app connects from localhost or from the machine's own IP
        # (deploy scripts and Python may connect via the configured IP, not localhost)
        LOCAL_IP=$(hostname -I | awk '{print $1}')
        GRANT_HOSTS=("localhost" "127.0.0.1")
        if [ -n "$LOCAL_IP" ]; then
            GRANT_HOSTS+=("$LOCAL_IP")
        fi
        # Also grant for the configured WEB_HOST value if it differs
        if [ "$WEB_HOST" != "localhost" ] && [ "$WEB_HOST" != "127.0.0.1" ] && [ "$WEB_HOST" != "$LOCAL_IP" ]; then
            resolve_and_add_grant_host "$WEB_HOST"
        fi
        ;;
    2)
        # Two-tier: web+app combined, connects from WEB_HOST
        resolve_and_add_grant_host "$WEB_HOST"
        # Also grant localhost if DB is on the same host
        if [ "$WEB_HOST" = "$DB_HOST" ]; then
            GRANT_HOSTS+=("localhost" "127.0.0.1")
        fi
        ;;
    3)
        # Three-tier: app tier connects from APP_HOST
        resolve_and_add_grant_host "$APP_HOST"
        ;;
esac

# Remove duplicate entries from GRANT_HOSTS
GRANT_HOSTS=($(printf '%s\n' "${GRANT_HOSTS[@]}" | sort -u))

for grant_host in "${GRANT_HOSTS[@]}"; do
    # CREATE OR REPLACE handles both new installs and re-deploys with password changes.
    # On new install: creates the user. On re-deploy: drops and re-creates with current password.
    mysql -u root <<GRANT_SQL
CREATE OR REPLACE USER '${DB_USER}'@'${grant_host}' IDENTIFIED BY '${DB_PASS_ESCAPED}';
GRANT SELECT, INSERT, UPDATE ON ${DB_NAME}.* TO '${DB_USER}'@'${grant_host}';
GRANT_SQL
    log_ok "Granted SELECT, INSERT, UPDATE for '${DB_USER}'@'${grant_host}'"
done

mysql -u root -e "FLUSH PRIVILEGES;"

# --- Update app_info with DB tier details ------------------------------------

DB_HOSTNAME=$(hostname)
DB_IP=$(hostname -I | awk '{print $1}')
STACK_NAME_ESCAPED="${STACK_NAME//\'/\\\'}"
DB_HOSTNAME_ESCAPED="${DB_HOSTNAME//\'/\\\'}"

mysql -u root <<UPDATE_SQL
USE ${DB_NAME};
UPDATE app_info SET
    stack_name = '${STACK_NAME_ESCAPED}',
    hostname = '${DB_HOSTNAME_ESCAPED}',
    ip_address = '${DB_IP}',
    port = ${DB_PORT},
    last_updated = NOW()
WHERE tier = 'db';
UPDATE_SQL
log_ok "Updated app_info with DB tier details"

# --- SELinux and Firewall ------------------------------------------------------

disable_selinux
disable_firewall

# --- Health checks ------------------------------------------------------------

log_info "Running health checks..."
check_service_health mariadb

# Verify the application user can connect
for grant_host in "${GRANT_HOSTS[@]}"; do
    if mysql -u "$DB_USER" -p"$DB_PASS" -h "$grant_host" -e "USE ${DB_NAME}; SELECT COUNT(*) FROM app_info;" &>/dev/null; then
        log_ok "Application user '${DB_USER}'@'${grant_host}' can connect and query"
    else
        log_warn "Application user '${DB_USER}'@'${grant_host}' connection test failed (expected when grant host differs from this machine)"
    fi
done

# --- Summary ------------------------------------------------------------------

log_info "=== DB Tier Deployment Complete ==="
log_info "Database: ${DB_NAME}"
log_info "User: ${DB_USER}"
log_info "Port: ${DB_PORT}"
log_info "Grants: ${GRANT_HOSTS[*]}"
log_info "Config: $([ "$OS_FAMILY" = "rhel" ] && echo "/etc/my.cnf.d/3tapp-server.cnf" || echo "/etc/mysql/mariadb.conf.d/99-3tapp-server.cnf")"
