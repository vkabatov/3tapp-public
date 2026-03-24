#!/usr/bin/env bash
###############################################################################
# 3tapp Cleanup Script
#
# Removes all 3tapp components from the machine: services, application code,
# database, system user, and configuration. Does NOT remove:
#   - This repo (3tapp source code)
#   - Certificates in /root/Downloads/
#   - SSH keys/config
#   - Installed OS packages (unless --remove-packages is used)
#
# Usage: sudo ./cleanup.sh [OPTIONS]
#
#   --remove-packages     Uninstall nginx, mariadb-server, and related packages.
#   --restore-security    Re-enable SELinux (RHEL) and firewall after cleanup.
#
# Flags can be combined: sudo ./cleanup.sh --remove-packages --restore-security
#
# Run on the target machine as root.
###############################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source functions for logging and OS detection (if available)
if [ -f "${SCRIPT_DIR}/functions.sh" ]; then
    source "${SCRIPT_DIR}/functions.sh"
else
    log_info()  { echo "[INFO]  $*"; }
    log_ok()    { echo "[OK]    $*"; }
    log_warn()  { echo "[WARN]  $*"; }
    log_error() { echo "[ERROR] $*"; }
    detect_os() {
        if [ -f /etc/redhat-release ]; then OS_FAMILY="rhel"
        elif [ -f /etc/debian_version ]; then OS_FAMILY="debian"
        else OS_FAMILY="unknown"; fi
    }
fi

# --- Parse arguments ---------------------------------------------------------

REMOVE_PACKAGES=0
RESTORE_SECURITY=0
for arg in "$@"; do
    case "$arg" in
        --remove-packages)  REMOVE_PACKAGES=1 ;;
        --restore-security) RESTORE_SECURITY=1 ;;
        *)
            log_error "Unknown option: $arg"
            echo "Usage: $(basename "$0") [--remove-packages] [--restore-security]"
            exit 1
            ;;
    esac
done

# --- Pre-flight ---------------------------------------------------------------

if [ "$(id -u)" -ne 0 ]; then
    log_error "This script must be run as root (use sudo)."
    exit 1
fi

detect_os

APP_DIR="/opt/3tapp"
APP_USER="threetier"
DB_NAME="threetier"

# Load DB_USER from config.env if available, otherwise use default
DB_USER="threetier_app"
if [ -f "${SCRIPT_DIR}/config.env" ]; then
    source_db_user=$(grep '^DB_USER=' "${SCRIPT_DIR}/config.env" 2>/dev/null | head -1 | cut -d'"' -f2)
    if [ -n "${source_db_user:-}" ]; then
        DB_USER="$source_db_user"
    fi
fi

log_info "============================================="
log_info "  3tapp Cleanup"
log_info "============================================="
log_info "OS: ${OS_FAMILY}"
log_info "Remove packages: ${REMOVE_PACKAGES}"
log_info "Restore security: ${RESTORE_SECURITY}"
log_info ""
log_warn "This will remove ALL 3tapp data, services, and configuration."
log_warn "The repo, certificates (/root/Downloads/), and SSH config will NOT be touched."
log_info ""

# Brief pause so the operator can read the warning
sleep 3

# --- Stop and disable services ------------------------------------------------

log_info "Stopping and disabling services..."
for svc in 3tapp-web.service 3tapp-app.service nginx mariadb; do
    if systemctl is-active --quiet "$svc" 2>/dev/null; then
        systemctl stop "$svc" 2>/dev/null || true
        log_ok "Stopped: ${svc}"
    fi
    if systemctl is-enabled --quiet "$svc" 2>/dev/null; then
        systemctl disable "$svc" 2>/dev/null || true
        log_ok "Disabled: ${svc}"
    fi
done

# --- Remove systemd unit files ------------------------------------------------

log_info "Removing systemd unit files..."
for unit in 3tapp-web.service 3tapp-app.service; do
    if [ -f "/etc/systemd/system/${unit}" ]; then
        rm -f "/etc/systemd/system/${unit}"
        log_ok "Removed: /etc/systemd/system/${unit}"
    fi
done
systemctl daemon-reload 2>/dev/null || true

# --- Remove application directory ---------------------------------------------

log_info "Removing application directory..."
if [ -d "$APP_DIR" ]; then
    rm -rf "$APP_DIR"
    log_ok "Removed: ${APP_DIR}"
else
    log_info "${APP_DIR} does not exist, skipping"
fi

# --- Remove Nginx configuration -----------------------------------------------

log_info "Removing Nginx configuration..."
if [ "$OS_FAMILY" = "rhel" ]; then
    rm -f /etc/nginx/conf.d/3tapp.conf
    log_ok "Removed: /etc/nginx/conf.d/3tapp.conf"
elif [ "$OS_FAMILY" = "debian" ]; then
    rm -f /etc/nginx/sites-enabled/3tapp
    rm -f /etc/nginx/sites-available/3tapp
    log_ok "Removed: /etc/nginx/sites-available/3tapp"
fi

# --- Remove MariaDB configuration ---------------------------------------------

log_info "Removing MariaDB configuration..."
if [ "$OS_FAMILY" = "rhel" ]; then
    rm -f /etc/my.cnf.d/3tapp-server.cnf
    log_ok "Removed: /etc/my.cnf.d/3tapp-server.cnf"
elif [ "$OS_FAMILY" = "debian" ]; then
    rm -f /etc/mysql/mariadb.conf.d/99-3tapp-server.cnf
    log_ok "Removed: /etc/mysql/mariadb.conf.d/99-3tapp-server.cnf"
fi

# --- Drop database and user ---------------------------------------------------

log_info "Removing database and user..."
if command -v mysql &>/dev/null; then
    # MariaDB may already be stopped; start temporarily to clean up
    systemctl start mariadb 2>/dev/null || true
    sleep 1

    if mysqladmin ping --silent 2>/dev/null; then
        # Purge binary logs (may contain cleartext passwords from CREATE USER)
        mysql -u root -e "RESET MASTER;" 2>/dev/null || true

        # Drop database
        mysql -u root -e "DROP DATABASE IF EXISTS ${DB_NAME};" 2>/dev/null || true
        log_ok "Dropped database: ${DB_NAME}"

        # Drop all application users (any host)
        local_users=$(mysql -u root -N -e "SELECT CONCAT('''', user, '''@''', host, '''') FROM mysql.user WHERE user='${DB_USER}';" 2>/dev/null || true)
        if [ -n "$local_users" ]; then
            while IFS= read -r user_host; do
                mysql -u root -e "DROP USER IF EXISTS ${user_host};" 2>/dev/null || true
                log_ok "Dropped user: ${user_host}"
            done <<< "$local_users"
            mysql -u root -e "FLUSH PRIVILEGES;" 2>/dev/null || true
        else
            log_info "No ${DB_USER} users found"
        fi

        # Stop MariaDB again (we only started it for cleanup)
        systemctl stop mariadb 2>/dev/null || true
    else
        log_warn "MariaDB not responding, skipping database cleanup"
    fi
else
    log_info "mysql client not found, skipping database cleanup"
fi

# --- Remove deployed certificates (system TLS dirs only) ----------------------

log_info "Removing deployed certificates from system TLS directories..."
if [ "$OS_FAMILY" = "rhel" ]; then
    rm -f /etc/pki/tls/certs/fullchain.pem
    rm -f /etc/pki/tls/certs/cert.pem
    rm -f /etc/pki/tls/private/privkey.pem
    log_ok "Removed certs from /etc/pki/tls/"
elif [ "$OS_FAMILY" = "debian" ]; then
    rm -f /etc/ssl/certs/fullchain.pem
    rm -f /etc/ssl/certs/cert.pem
    rm -f /etc/ssl/private/privkey.pem
    log_ok "Removed certs from /etc/ssl/"
fi

# --- Remove system user -------------------------------------------------------

log_info "Removing application user..."
if id "$APP_USER" &>/dev/null; then
    userdel -r "$APP_USER" 2>/dev/null || userdel "$APP_USER" 2>/dev/null || true
    log_ok "Removed user: ${APP_USER}"
else
    log_info "User ${APP_USER} does not exist, skipping"
fi

# --- Optionally remove packages -----------------------------------------------

if [ "$REMOVE_PACKAGES" -eq 1 ]; then
    log_info "Removing packages..."
    if [ "$OS_FAMILY" = "rhel" ]; then
        dnf remove -y nginx mariadb-server mariadb python3-pip python3-devel gcc 2>/dev/null || true
        log_ok "Packages removed (RHEL)"
    elif [ "$OS_FAMILY" = "debian" ]; then
        apt-get purge -y nginx mariadb-server mariadb-client python3-pip python3-dev python3-venv build-essential 2>/dev/null || true
        apt-get autoremove -y 2>/dev/null || true
        log_ok "Packages purged (Ubuntu)"
    fi
else
    log_info "Packages left installed (use --remove-packages to uninstall)"
fi

# --- Optionally restore security settings ------------------------------------

if [ "$RESTORE_SECURITY" -eq 1 ]; then
    # Assumes RHEL 9 defaults: SELinux enforcing, firewalld enabled.
    log_info "Restoring security settings..."

    # Re-enable SELinux (RHEL only)
    if [ "$OS_FAMILY" = "rhel" ]; then
        if [ -f /etc/selinux/config ]; then
            sed -i 's/^SELINUX=disabled/SELINUX=enforcing/' /etc/selinux/config
            sed -i 's/^SELINUX=permissive/SELINUX=enforcing/' /etc/selinux/config
            log_ok "SELinux: set to enforcing in /etc/selinux/config (effective after reboot)"
            if command -v setenforce &>/dev/null; then
                setenforce 1 2>/dev/null || log_warn "SELinux: could not set enforcing at runtime (may require reboot)"
            fi
        fi
    fi

    # Re-enable firewall
    if [ "$OS_FAMILY" = "rhel" ]; then
        if command -v firewall-cmd &>/dev/null; then
            systemctl enable firewalld 2>/dev/null || true
            systemctl start firewalld 2>/dev/null || true
            log_ok "Firewall: firewalld re-enabled and started"
        fi
    elif [ "$OS_FAMILY" = "debian" ]; then
        if command -v ufw &>/dev/null; then
            ufw --force enable 2>/dev/null || true
            log_ok "Firewall: ufw re-enabled"
        fi
    fi
else
    log_info "Security settings left as-is (use --restore-security to re-enable SELinux and firewall)"
fi

# --- Summary ------------------------------------------------------------------

log_info "============================================="
log_info "  Cleanup Complete"
log_info "============================================="
log_info ""
log_info "Removed:"
log_info "  - systemd services (3tapp-web, 3tapp-app)"
log_info "  - Application directory (${APP_DIR})"
log_info "  - Nginx 3tapp config"
log_info "  - MariaDB 3tapp config and binary logs"
log_info "  - Database '${DB_NAME}' and user '${DB_USER}'"
log_info "  - Deployed certificates (system TLS dirs)"
log_info "  - System user '${APP_USER}'"
if [ "$REMOVE_PACKAGES" -eq 1 ]; then
    log_info "  - Packages (nginx, mariadb-server, python3-pip, gcc, etc.)"
fi
if [ "$RESTORE_SECURITY" -eq 1 ]; then
    log_info "  - SELinux restored to enforcing (reboot may be required)"
    log_info "  - Firewall re-enabled"
fi
log_info ""
log_info "Preserved:"
log_info "  - This repo (3tapp source code)"
log_info "  - Certificates in /root/Downloads/"
log_info "  - SSH keys and configuration"
if [ "$REMOVE_PACKAGES" -eq 0 ]; then
    log_info "  - Installed packages (nginx, mariadb-server, python3, etc.)"
fi
log_info ""
log_info "Note:"
if [ "$RESTORE_SECURITY" -eq 0 ]; then
    log_warn "  SELinux and firewall remain DISABLED (deploy scripts disabled them)."
    log_warn "  Run with --restore-security to re-enable, or manually:"
    if [ "$OS_FAMILY" = "rhel" ]; then
        log_warn "    setenforce 1 && sed -i 's/SELINUX=disabled/SELINUX=enforcing/' /etc/selinux/config"
        log_warn "    systemctl enable --now firewalld"
    elif [ "$OS_FAMILY" = "debian" ]; then
        log_warn "    ufw enable"
    fi
fi
