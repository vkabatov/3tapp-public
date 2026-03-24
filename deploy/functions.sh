#!/usr/bin/env bash
###############################################################################
# 3tapp Shared Functions
#
# Sourced by deploy-web.sh, deploy-app.sh, deploy-db.sh, and deploy.sh.
# Provides OS detection, prerequisite checks, connectivity tests, logging,
# mode detection, and certificate deployment helpers.
###############################################################################

set -euo pipefail

#------------------------------------------------------------------------------
# LOGGING
#------------------------------------------------------------------------------

log_info()  { echo "[INFO]  $(date '+%Y-%m-%d %H:%M:%S') $*"; }
log_warn()  { echo "[WARN]  $(date '+%Y-%m-%d %H:%M:%S') $*" >&2; }
log_error() { echo "[ERROR] $(date '+%Y-%m-%d %H:%M:%S') $*" >&2; }
log_ok()    { echo "[OK]    $(date '+%Y-%m-%d %H:%M:%S') $*"; }

#------------------------------------------------------------------------------
# OS DETECTION
#------------------------------------------------------------------------------

# Sets OS_FAMILY to "rhel" or "debian". Exits on unsupported OS.
detect_os() {
    if [ -f /etc/redhat-release ]; then
        OS_FAMILY="rhel"
        PKG_MGR="dnf"
        log_info "Detected OS: RHEL/CentOS ($(cat /etc/redhat-release))"
    elif [ -f /etc/debian_version ]; then
        OS_FAMILY="debian"
        PKG_MGR="apt-get"
        log_info "Detected OS: Debian/Ubuntu ($(cat /etc/debian_version))"
    else
        log_error "Unsupported OS. Only RHEL/CentOS and Debian/Ubuntu are supported."
        exit 1
    fi
}

#------------------------------------------------------------------------------
# PACKAGE INSTALLATION
#------------------------------------------------------------------------------

# Install packages using the detected package manager.
# Usage: install_packages package1 package2 ...
install_packages() {
    log_info "Installing packages: $*"
    if [ "$OS_FAMILY" = "rhel" ]; then
        dnf install -y "$@"
    elif [ "$OS_FAMILY" = "debian" ]; then
        apt-get update -qq
        apt-get install -y "$@"
    fi
}

#------------------------------------------------------------------------------
# MODE DETECTION
#------------------------------------------------------------------------------

# Determines deployment mode from config.env host values.
# Sets DEPLOY_MODE to 1, 2, or 3.
detect_mode() {
    if [ "$WEB_HOST" = "$APP_HOST" ] && [ "$APP_HOST" = "$DB_HOST" ]; then
        DEPLOY_MODE=1
        log_info "Deployment mode: 1 (All-in-One) - all tiers on $WEB_HOST"
    elif [ "$WEB_HOST" = "$APP_HOST" ] && [ "$APP_HOST" != "$DB_HOST" ]; then
        DEPLOY_MODE=2
        log_info "Deployment mode: 2 (Two-Tier) - web+app on $WEB_HOST, db on $DB_HOST"
    else
        DEPLOY_MODE=3
        log_info "Deployment mode: 3 (Three-Tier) - web=$WEB_HOST, app=$APP_HOST, db=$DB_HOST"
        if [ "$APP_HOST" = "$DB_HOST" ]; then
            log_warn "Unusual topology: APP_HOST and DB_HOST are the same ($APP_HOST) but WEB_HOST differs. Proceeding as Mode 3."
        fi
    fi
}

#------------------------------------------------------------------------------
# PREREQUISITE CHECKS
#------------------------------------------------------------------------------

# Verify the script is running as root.
require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        log_error "This script must be run as root (use sudo)."
        exit 1
    fi
}

# Check that Python 3 is available. Install if missing.
check_python() {
    if command -v python3 &>/dev/null; then
        log_ok "Python 3 found: $(python3 --version)"
    else
        log_warn "Python 3 not found. Installing..."
        if [ "$OS_FAMILY" = "rhel" ]; then
            install_packages python3 python3-pip
        elif [ "$OS_FAMILY" = "debian" ]; then
            install_packages python3 python3-pip python3-venv
        fi
    fi
}

# Warn if DB_PASS is still set to the default value.
check_db_password() {
    if [ "${DB_PASS:-}" = "changeme" ]; then
        log_warn "DB_PASS is set to the default value 'changeme'. Change it before production use."
    fi
}

# Verify certificates exist in CERT_SOURCE_DIR.
# Usage: check_certificates
check_certificates() {
    local missing=0
    for cert_file in fullchain.pem cert.pem privkey.pem; do
        if [ ! -f "${CERT_SOURCE_DIR}/${cert_file}" ]; then
            log_error "Certificate not found: ${CERT_SOURCE_DIR}/${cert_file}"
            missing=1
        fi
    done
    if [ "$missing" -eq 1 ]; then
        log_error "Place certificate files in ${CERT_SOURCE_DIR} before deployment."
        exit 1
    fi
    log_ok "All certificate files found in ${CERT_SOURCE_DIR}"
}

#------------------------------------------------------------------------------
# CERTIFICATE DEPLOYMENT
#------------------------------------------------------------------------------

# Copy certificates from CERT_SOURCE_DIR to standard TLS directories.
# Adjusts paths for RHEL vs Debian.
deploy_certificates() {
    log_info "Deploying TLS certificates..."

    if [ "$OS_FAMILY" = "rhel" ]; then
        local cert_dir="/etc/pki/tls/certs"
        local key_dir="/etc/pki/tls/private"
    elif [ "$OS_FAMILY" = "debian" ]; then
        local cert_dir="/etc/ssl/certs"
        local key_dir="/etc/ssl/private"
    fi

    mkdir -p "$cert_dir" "$key_dir"

    cp "${CERT_SOURCE_DIR}/fullchain.pem" "${cert_dir}/fullchain.pem"
    cp "${CERT_SOURCE_DIR}/cert.pem"      "${cert_dir}/cert.pem"
    cp "${CERT_SOURCE_DIR}/privkey.pem"   "${key_dir}/privkey.pem"

    chmod 644 "${cert_dir}/fullchain.pem" "${cert_dir}/cert.pem"
    chmod 600 "${key_dir}/privkey.pem"

    log_ok "Certificates deployed to ${cert_dir} and ${key_dir}"
}

#------------------------------------------------------------------------------
# APPLICATION USER
#------------------------------------------------------------------------------

# Create the application system user if it doesn't exist.
create_app_user() {
    if id "$APP_USER" &>/dev/null; then
        log_ok "Application user '${APP_USER}' already exists"
    else
        useradd --system --shell /sbin/nologin --home-dir "$APP_DIR" "$APP_USER"
        log_ok "Created application user '${APP_USER}'"
    fi
}

#------------------------------------------------------------------------------
# APPLICATION DIRECTORY
#------------------------------------------------------------------------------

# Create the application directory structure.
create_app_dirs() {
    mkdir -p "${APP_DIR}/web" "${APP_DIR}/app"
    chown -R "${APP_USER}:${APP_USER}" "$APP_DIR"
    log_ok "Application directory created: ${APP_DIR}"
}

#------------------------------------------------------------------------------
# SELINUX
#------------------------------------------------------------------------------

# Disable SELinux. This application runs in lab/test environments where
# SELinux enforcement is not required and adds deployment complexity.
# Sets to permissive immediately and disables permanently via config.
# No-op on Ubuntu (no SELinux).
disable_selinux() {
    if [ "$OS_FAMILY" != "rhel" ]; then
        return 0
    fi
    if ! command -v getenforce &>/dev/null; then
        log_info "SELinux tools not found (may not be installed)"
        return 0
    fi

    local current
    current=$(getenforce 2>/dev/null || echo "Unknown")

    if [ "$current" = "Disabled" ]; then
        log_ok "SELinux: already disabled"
        return 0
    fi

    # Set to permissive immediately (no reboot needed)
    setenforce 0 2>/dev/null || true

    # Disable permanently via config file
    if [ -f /etc/selinux/config ]; then
        sed -i 's/^SELINUX=enforcing/SELINUX=disabled/' /etc/selinux/config
        sed -i 's/^SELINUX=permissive/SELINUX=disabled/' /etc/selinux/config
        log_ok "SELinux: disabled (was ${current}, set to permissive now, disabled on next reboot)"
    else
        log_warn "SELinux: set to permissive but /etc/selinux/config not found for permanent disable"
    fi
}

#------------------------------------------------------------------------------
# FIREWALL
#------------------------------------------------------------------------------

# Set firewall to allow all traffic. This application runs in lab/test
# environments where network policy is managed externally (the whole point
# of this app is to test those external policies).
# Disables firewalld on RHEL, disables ufw on Ubuntu.
disable_firewall() {
    if [ "$OS_FAMILY" = "rhel" ]; then
        if command -v firewall-cmd &>/dev/null; then
            systemctl stop firewalld 2>/dev/null || true
            systemctl disable firewalld 2>/dev/null || true
            log_ok "Firewall: firewalld stopped and disabled"
        else
            log_info "firewalld not found (already not running)"
        fi
    elif [ "$OS_FAMILY" = "debian" ]; then
        if command -v ufw &>/dev/null; then
            ufw disable 2>/dev/null || true
            log_ok "Firewall: ufw disabled"
        else
            log_info "ufw not found (already not running)"
        fi
    fi
}

#------------------------------------------------------------------------------
# SYSTEMD HELPERS
#------------------------------------------------------------------------------

# Install a systemd service file from the repo's systemd/ directory.
# Usage: install_service service_filename
install_service() {
    local service_file="$1"
    local source_path="${SCRIPT_DIR}/../systemd/${service_file}"
    local dest_path="/etc/systemd/system/${service_file}"

    if [ ! -f "$source_path" ]; then
        log_error "Service file not found: ${source_path}"
        exit 1
    fi

    cp "$source_path" "$dest_path"
    systemctl daemon-reload
    log_ok "Installed systemd service: ${service_file}"
}

# Enable and start (or restart) a systemd service.
# Uses restart to ensure updated code/config is picked up on re-deploys.
# Usage: enable_service service_name
enable_service() {
    local service="$1"
    systemctl enable "$service"
    systemctl restart "$service"
    log_ok "Enabled and (re)started: ${service}"
}

# Disable and stop a systemd service (for golden image builds).
# Usage: disable_service service_name
disable_service() {
    local service="$1"
    systemctl disable "$service" 2>/dev/null || true
    systemctl stop "$service" 2>/dev/null || true
    log_ok "Disabled and stopped: ${service}"
}

#------------------------------------------------------------------------------
# CONFIG LOADING
#------------------------------------------------------------------------------

# Load config.env from the same directory as the calling script.
# Usage: load_config
# SCRIPT_DIR must be set by the calling script before invoking this.
load_config() {
    local config_file="${SCRIPT_DIR}/config.env"
    if [ ! -f "$config_file" ]; then
        log_error "Configuration file not found: ${config_file}"
        exit 1
    fi
    # shellcheck source=/dev/null
    source "$config_file"
    log_ok "Loaded configuration from ${config_file}"
}

#------------------------------------------------------------------------------
# PYTHON VIRTUAL ENVIRONMENT
#------------------------------------------------------------------------------

# Create a Python virtual environment and install requirements.
# Usage: setup_python_venv venv_path requirements_file
setup_python_venv() {
    local venv_path="$1"
    local requirements="$2"

    if [ ! -d "$venv_path" ]; then
        python3 -m venv "$venv_path"
        log_ok "Created Python venv: ${venv_path}"
    fi

    "${venv_path}/bin/pip" install --upgrade pip -q
    "${venv_path}/bin/pip" install -r "$requirements" -q
    log_ok "Installed Python dependencies from ${requirements}"
}

#------------------------------------------------------------------------------
# HEALTH CHECKS
#------------------------------------------------------------------------------

# Check if a systemd service is running.
# Usage: check_service_health service_name
check_service_health() {
    local service="$1"
    if systemctl is-active --quiet "$service"; then
        log_ok "Service ${service} is running"
        return 0
    else
        log_error "Service ${service} is NOT running"
        systemctl status "$service" --no-pager || true
        return 1
    fi
}

# Check HTTP(S) endpoint responds.
# Usage: check_http_health url description
check_http_health() {
    local url="$1"
    local desc="${2:-$url}"

    if command -v curl &>/dev/null; then
        if curl -sk --max-time 5 -o /dev/null -w '%{http_code}' "$url" | grep -q '^[23]'; then
            log_ok "HTTP health check passed: ${desc}"
            return 0
        fi
    fi
    log_warn "HTTP health check failed: ${desc}"
    return 1
}
