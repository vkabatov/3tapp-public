#!/usr/bin/env bash
###############################################################################
# 3tapp Main Deployment Orchestrator
#
# Entry point for deploying the 3-tier application. Reads config.env to
# determine deployment mode and executes tier scripts in order (DB, App, Web).
#
# Usage:
#   sudo ./deploy.sh              # Normal deployment (mode auto-detected)
#   sudo ./deploy.sh --golden     # Build golden image (all tiers, services disabled)
#   sudo ./deploy.sh --configure  # Post-golden-image configuration
#
# For multi-host deployments (Modes 2/3), this script uses SSH to copy the
# repo and run tier scripts on remote hosts. SSH key-based auth must be set
# up before running.
###############################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Source shared functions and configuration
source "${SCRIPT_DIR}/functions.sh"
load_config

###############################################################################
# HELPER FUNCTIONS
###############################################################################

# Common SSH options for consistent behavior across all ssh/scp commands.
SSH_OPTS="-o ConnectTimeout=10 -o BatchMode=yes -o StrictHostKeyChecking=accept-new"

# Determine if a host is local (this machine).
is_local() {
    local host="$1"
    if [ "$host" = "localhost" ] || [ "$host" = "127.0.0.1" ] || [ "$host" = "::1" ]; then
        return 0
    fi
    # Check against this machine's IP addresses
    local local_ips
    local_ips=$(hostname -I 2>/dev/null || echo "")
    local local_hostname
    local_hostname=$(hostname 2>/dev/null || echo "")
    local local_fqdn
    local_fqdn=$(hostname -f 2>/dev/null || echo "")

    for lip in $local_ips; do
        if [ "$host" = "$lip" ]; then
            return 0
        fi
    done
    if [ -n "$local_hostname" ] && [ "$host" = "$local_hostname" ]; then
        return 0
    fi
    if [ -n "$local_fqdn" ] && [ "$host" = "$local_fqdn" ]; then
        return 0
    fi
    return 1
}

# Run a tier deploy script on a remote host via SSH.
# Copies the deploy/ directory and the relevant tier directory to the remote
# host, then executes the deploy script there.
#
# Usage: run_remote host tier_script tier_dirs...
#   host        - SSH target (IP or FQDN)
#   tier_script - Script name (e.g., deploy-db.sh)
#   tier_dirs   - Tier directories to copy (e.g., db, app, web, systemd)
run_remote() {
    local host="$1"
    local tier_script="$2"
    shift 2
    local tier_dirs=("$@")

    local remote_tmp="/tmp/3tapp-deploy-$$"

    log_info "Copying deployment files to ${host}:${remote_tmp}/ ..."

    # Create remote directory with restricted permissions (contains DB_PASS)
    ssh $SSH_OPTS "root@${host}" "mkdir -p ${remote_tmp} && chmod 700 ${remote_tmp}"

    # Ensure cleanup on failure (temp dir contains secrets)
    cleanup_remote() {
        ssh $SSH_OPTS "root@${host}" "rm -rf ${remote_tmp}" 2>/dev/null || true
    }

    # Copy deploy directory (scripts + config)
    scp $SSH_OPTS -r "${REPO_DIR}/deploy" "root@${host}:${remote_tmp}/"

    # Copy each tier directory
    for tdir in "${tier_dirs[@]}"; do
        scp $SSH_OPTS -r "${REPO_DIR}/${tdir}" "root@${host}:${remote_tmp}/"
    done

    # Copy systemd directory (needed by all tier scripts)
    scp $SSH_OPTS -r "${REPO_DIR}/systemd" "root@${host}:${remote_tmp}/"

    # Copy certificates to the remote host's CERT_SOURCE_DIR so tier scripts
    # can find them during check_certificates / deploy_certificates
    if [ -d "${CERT_SOURCE_DIR}" ]; then
        local cert_files=0
        for cf in fullchain.pem cert.pem privkey.pem; do
            if [ -f "${CERT_SOURCE_DIR}/${cf}" ]; then
                cert_files=1
            fi
        done
        if [ "$cert_files" -eq 1 ]; then
            ssh $SSH_OPTS "root@${host}" "mkdir -p ${CERT_SOURCE_DIR}"
            scp $SSH_OPTS "${CERT_SOURCE_DIR}"/*.pem "root@${host}:${CERT_SOURCE_DIR}/" 2>/dev/null || true
            log_ok "Certificates copied to ${host}:${CERT_SOURCE_DIR}/"
        fi
    fi

    log_info "Running ${tier_script} on ${host} ..."
    if ! ssh $SSH_OPTS "root@${host}" "cd ${remote_tmp}/deploy && bash ./${tier_script}"; then
        log_error "Remote deployment of ${tier_script} on ${host} FAILED"
        cleanup_remote
        return 1
    fi

    # Clean up remote temp directory
    cleanup_remote
    log_ok "Remote deployment on ${host} complete, temp files cleaned up"
}

# Run a tier deploy script locally.
# Usage: run_local tier_script
run_local() {
    local tier_script="$1"
    log_info "Running ${tier_script} locally..."
    bash "${SCRIPT_DIR}/${tier_script}"
}

# Deploy a tier: runs locally if the host is local, remotely via SSH otherwise.
# Usage: deploy_tier host tier_script tier_dirs...
deploy_tier() {
    local host="$1"
    local tier_script="$2"
    shift 2
    local tier_dirs=("$@")

    if is_local "$host"; then
        run_local "$tier_script"
    else
        run_remote "$host" "$tier_script" "${tier_dirs[@]}"
    fi
}

# Re-template the Nginx configuration with current config.env values.
# Replicates the sed commands from deploy-web.sh.
configure_nginx() {
    log_info "Re-templating Nginx configuration..."
    detect_os

    if [ "$OS_FAMILY" = "rhel" ]; then
        local cert_path="/etc/pki/tls/certs"
        local key_path="/etc/pki/tls/private"
        local nginx_dest="/etc/nginx/conf.d/3tapp.conf"
    elif [ "$OS_FAMILY" = "debian" ]; then
        local cert_path="/etc/ssl/certs"
        local key_path="/etc/ssl/private"
        local nginx_dest="/etc/nginx/sites-available/3tapp"
    fi

    if [ ! -f "${REPO_DIR}/web/nginx.conf" ]; then
        log_warn "Nginx template not found at ${REPO_DIR}/web/nginx.conf, skipping"
        return
    fi

    cp "${REPO_DIR}/web/nginx.conf" "$nginx_dest"
    sed -i "s|__WEB_HOST__|${WEB_HOST}|g"            "$nginx_dest"
    sed -i "s|__WEB_HTTP_PORT__|${WEB_HTTP_PORT}|g"   "$nginx_dest"
    sed -i "s|__WEB_HTTPS_PORT__|${WEB_HTTPS_PORT}|g" "$nginx_dest"
    sed -i "s|__CERT_PATH__|${cert_path}|g"           "$nginx_dest"
    sed -i "s|__KEY_PATH__|${key_path}|g"             "$nginx_dest"
    sed -i "s|__APP_DIR__|${APP_DIR}|g"               "$nginx_dest"

    # On Ubuntu, ensure the sites-enabled symlink exists
    if [ "$OS_FAMILY" = "debian" ]; then
        ln -sf "$nginx_dest" /etc/nginx/sites-enabled/3tapp
    fi

    if nginx -t 2>/dev/null; then
        log_ok "Nginx configuration is valid"
    else
        log_error "Nginx configuration test failed"
        nginx -t
        exit 1
    fi

    log_ok "Nginx configuration re-templated at ${nginx_dest}"
}

# Re-create MariaDB grants for the current config.
# Replicates the grant logic from deploy-db.sh.
configure_db_grants() {
    log_info "Re-creating MariaDB user grants..."

    # Escape single quotes in DB_PASS for safe SQL interpolation
    local db_pass_escaped="${DB_PASS//\'/\\\'}"

    # Resolve a host value to its IP and add both to GRANT_HOSTS
    local -a grant_hosts=()
    local resolved_ip

    resolve_host() {
        local host_val="$1"
        grant_hosts+=("$host_val")
        if [[ "$host_val" =~ [a-zA-Z] ]]; then
            resolved_ip=$(getent ahosts "$host_val" 2>/dev/null | awk 'NR==1{print $1}')
            if [ -n "$resolved_ip" ] && [ "$resolved_ip" != "$host_val" ]; then
                grant_hosts+=("$resolved_ip")
                log_info "Resolved ${host_val} -> ${resolved_ip} (granting both)"
            fi
        fi
    }

    case "$DEPLOY_MODE" in
        1)
            local local_ip
            local_ip=$(hostname -I | awk '{print $1}')
            grant_hosts=("localhost" "127.0.0.1")
            if [ -n "$local_ip" ]; then
                grant_hosts+=("$local_ip")
            fi
            if [ "$WEB_HOST" != "localhost" ] && [ "$WEB_HOST" != "127.0.0.1" ] && [ "$WEB_HOST" != "$local_ip" ]; then
                resolve_host "$WEB_HOST"
            fi
            ;;
        2)
            resolve_host "$WEB_HOST"
            if [ "$WEB_HOST" = "$DB_HOST" ]; then
                grant_hosts+=("localhost" "127.0.0.1")
            fi
            ;;
        3)
            resolve_host "$APP_HOST"
            ;;
    esac

    # Deduplicate
    grant_hosts=($(printf '%s\n' "${grant_hosts[@]}" | sort -u))

    for grant_host in "${grant_hosts[@]}"; do
        mysql -u root <<GRANT_SQL
CREATE OR REPLACE USER '${DB_USER}'@'${grant_host}' IDENTIFIED BY '${db_pass_escaped}';
GRANT SELECT, INSERT, UPDATE ON ${DB_NAME}.* TO '${DB_USER}'@'${grant_host}';
GRANT_SQL
        log_ok "Granted SELECT, INSERT, UPDATE for '${DB_USER}'@'${grant_host}'"
    done

    mysql -u root -e "FLUSH PRIVILEGES;"
    log_ok "MariaDB grants re-created"
}

# Run post-deployment health checks.
run_health_checks() {
    log_info "Running post-deployment health checks..."
    local failures=0

    # Check services based on what should be running on this host
    case "$DEPLOY_MODE" in
        1)
            check_service_health mariadb || ((failures++)) || true
            check_service_health "3tapp-web.service" || ((failures++)) || true
            check_service_health nginx || ((failures++)) || true
            sleep 2
            check_http_health "https://127.0.0.1:${WEB_HTTPS_PORT}/health" "Web tier /health" || ((failures++)) || true
            ;;
        2)
            # On the web+app host, check web services
            if is_local "$WEB_HOST"; then
                check_service_health "3tapp-web.service" || ((failures++)) || true
                check_service_health nginx || ((failures++)) || true
                sleep 2
                check_http_health "https://127.0.0.1:${WEB_HTTPS_PORT}/health" "Web tier /health" || ((failures++)) || true
            fi
            # On the DB host, check mariadb
            if is_local "$DB_HOST"; then
                check_service_health mariadb || ((failures++)) || true
            fi
            ;;
        3)
            if is_local "$WEB_HOST"; then
                check_service_health "3tapp-web.service" || ((failures++)) || true
                check_service_health nginx || ((failures++)) || true
                sleep 2
                check_http_health "https://127.0.0.1:${WEB_HTTPS_PORT}/health" "Web tier /health" || ((failures++)) || true
            fi
            if is_local "$APP_HOST"; then
                check_service_health "3tapp-app.service" || ((failures++)) || true
                sleep 2
                check_http_health "https://127.0.0.1:${APP_PORT}/health" "App tier /health" || ((failures++)) || true
            fi
            if is_local "$DB_HOST"; then
                check_service_health mariadb || ((failures++)) || true
            fi
            ;;
    esac

    if [ "$failures" -gt 0 ]; then
        log_warn "${failures} health check(s) failed"
    else
        log_ok "All health checks passed"
    fi
}

###############################################################################
# MODE: --golden
#
# Build a golden image. Runs all three tier deploy scripts locally (Mode 1
# forced) then disables all services. Certificates are not required.
###############################################################################

do_golden() {
    log_info "============================================="
    log_info "  3tapp Golden Image Build"
    log_info "============================================="

    require_root
    detect_os

    # Child scripts re-source config.env, so we write temporary config files
    # with overridden host values. This ensures mode detection works correctly
    # inside each child script.

    # Create placeholder certificates so cert checks pass
    local cert_created=0
    if [ ! -f "${CERT_SOURCE_DIR}/fullchain.pem" ]; then
        mkdir -p "$CERT_SOURCE_DIR"
        openssl req -x509 -newkey rsa:2048 -keyout "${CERT_SOURCE_DIR}/privkey.pem" \
            -out "${CERT_SOURCE_DIR}/fullchain.pem" -days 1 -nodes \
            -subj "/CN=golden-image-placeholder" 2>/dev/null
        cp "${CERT_SOURCE_DIR}/fullchain.pem" "${CERT_SOURCE_DIR}/cert.pem"
        cert_created=1
        log_info "Created placeholder certificates for golden image build"
    fi

    # Back up original config.env
    local config_backup="${SCRIPT_DIR}/config.env.golden-backup"
    cp "${SCRIPT_DIR}/config.env" "$config_backup"

    # --- Deploy DB tier (Mode 1: all localhost) --------------------------------
    log_info "--- Deploying DB tier ---"
    trap 'mv "${config_backup}" "${SCRIPT_DIR}/config.env" 2>/dev/null || true; log_warn "Golden build failed. Original config.env restored."' ERR
    sed -i 's/^WEB_HOST=.*/WEB_HOST="localhost"/' "${SCRIPT_DIR}/config.env"
    sed -i 's/^APP_HOST=.*/APP_HOST="localhost"/' "${SCRIPT_DIR}/config.env"
    sed -i 's/^DB_HOST=.*/DB_HOST="localhost"/'   "${SCRIPT_DIR}/config.env"
    run_local "deploy-db.sh"

    # --- Deploy App tier (force Mode 3 so it doesn't skip) --------------------
    log_info "--- Deploying App tier (forced for golden image) ---"
    sed -i 's/^APP_HOST=.*/APP_HOST="127.0.0.1"/' "${SCRIPT_DIR}/config.env"
    run_local "deploy-app.sh"

    # --- Deploy Web tier (Mode 1: all localhost) ------------------------------
    log_info "--- Deploying Web tier ---"
    sed -i 's/^APP_HOST=.*/APP_HOST="localhost"/' "${SCRIPT_DIR}/config.env"
    run_local "deploy-web.sh"

    # Restore original config.env
    mv "$config_backup" "${SCRIPT_DIR}/config.env"
    trap - ERR
    log_ok "Original config.env restored"

    # --- Disable all services ---------------------------------------------------
    log_info "Disabling all 3tapp services for golden image..."
    disable_service "3tapp-web.service"
    disable_service "3tapp-app.service"
    disable_service nginx
    disable_service mariadb

    # Clean up placeholder certificates if we created them
    if [ "$cert_created" -eq 1 ]; then
        rm -f "${CERT_SOURCE_DIR}/fullchain.pem" "${CERT_SOURCE_DIR}/cert.pem" "${CERT_SOURCE_DIR}/privkey.pem"
        log_info "Removed placeholder certificates"
    fi

    log_info "============================================="
    log_info "  Golden Image Build Complete"
    log_info "============================================="
    log_info ""
    log_info "All tiers installed. All services DISABLED."
    log_info "Next steps:"
    log_info "  1. Clean up: rm -f /root/Downloads/*.pem ~/.bash_history"
    log_info "  2. Shut down the VM"
    log_info "  3. Export as OVA or QCOW2"
    log_info "  4. After cloning:"
    log_info "     a. Edit ${SCRIPT_DIR}/config.env (set host addresses, stack name, DB_PASS)"
    log_info "     b. Place wildcard certs in /root/Downloads/"
    log_info "     c. Run: ${SCRIPT_DIR}/deploy.sh --configure"
    log_info ""
    log_info "  IMPORTANT: Edit the config.env in THIS directory (${SCRIPT_DIR}/)"
    log_info "  NOT the one in /opt/3tapp/deploy/ (that one is updated automatically)"
}

###############################################################################
# MODE: --configure
#
# Post-golden-image configuration. Reads config.env, deploys certificates,
# re-templates Nginx, re-creates DB grants, enables correct services, and
# runs health checks.
###############################################################################

do_configure() {
    log_info "============================================="
    log_info "  3tapp Post-Image Configuration"
    log_info "============================================="

    require_root
    detect_os
    detect_mode

    log_info "Stack: ${STACK_NAME}"
    log_info "Mode:  ${DEPLOY_MODE}"
    log_info "Hosts: web=${WEB_HOST} app=${APP_HOST} db=${DB_HOST}"

    # --- Deploy certificates ----------------------------------------------------
    check_certificates
    deploy_certificates

    # Grant certificate read access to APP_USER for Gunicorn
    if [ "$OS_FAMILY" = "rhel" ]; then
        local priv_key="/etc/pki/tls/private/privkey.pem"
    elif [ "$OS_FAMILY" = "debian" ]; then
        local priv_key="/etc/ssl/private/privkey.pem"
    fi
    if id "$APP_USER" &>/dev/null; then
        if command -v setfacl &>/dev/null; then
            setfacl -m "u:${APP_USER}:r" "$priv_key"
        else
            chgrp "${APP_USER}" "$priv_key"
            chmod 640 "$priv_key"
        fi
        log_ok "Certificate read access granted to ${APP_USER}"
    fi

    # --- Copy updated config.env to APP_DIR ------------------------------------
    if [ -d "${APP_DIR}/deploy" ]; then
        cp "${SCRIPT_DIR}/config.env" "${APP_DIR}/deploy/config.env"
        chmod 640 "${APP_DIR}/deploy/config.env"
        if id "$APP_USER" &>/dev/null; then
            chown "root:${APP_USER}" "${APP_DIR}/deploy/config.env"
        fi
        log_ok "config.env updated in ${APP_DIR}/deploy/"
    fi

    # --- Determine this host's role(s) ------------------------------------------
    local is_web=0 is_app=0 is_db=0
    if is_local "$WEB_HOST"; then is_web=1; fi
    if is_local "$APP_HOST"; then is_app=1; fi
    if is_local "$DB_HOST"; then is_db=1; fi

    log_info "This host's roles: web=${is_web} app=${is_app} db=${is_db}"

    # --- Configure DB tier (if this host runs DB) --------------------------------
    if [ "$is_db" -eq 1 ]; then
        log_info "Configuring DB tier..."
        # Ensure MariaDB is running so we can re-create grants
        systemctl start mariadb 2>/dev/null || true
        configure_db_grants

        # Update app_info with DB tier details
        local db_hostname db_ip stack_escaped db_host_escaped
        db_hostname=$(hostname)
        db_ip=$(hostname -I | awk '{print $1}')
        stack_escaped="${STACK_NAME//\'/\\\'}"
        db_host_escaped="${db_hostname//\'/\\\'}"
        mysql -u root <<UPDATE_SQL
USE ${DB_NAME};
UPDATE app_info SET
    stack_name = '${stack_escaped}',
    hostname = '${db_host_escaped}',
    ip_address = '${db_ip}',
    port = ${DB_PORT},
    last_updated = NOW()
WHERE tier = 'db';
UPDATE_SQL
        log_ok "Updated app_info with DB tier details"
    fi

    # --- Configure Web tier (if this host runs Web) -----------------------------
    if [ "$is_web" -eq 1 ]; then
        log_info "Configuring Web tier..."
        configure_nginx
    fi

    # --- Enable correct services ------------------------------------------------
    log_info "Enabling services for this host's role(s)..."

    if [ "$is_db" -eq 1 ]; then
        enable_service mariadb
    else
        disable_service mariadb
    fi

    if [ "$is_web" -eq 1 ]; then
        enable_service "3tapp-web.service"
        enable_service nginx
    else
        disable_service "3tapp-web.service"
        disable_service nginx
    fi

    # App tier service: only in Mode 3 on the app host
    if [ "$DEPLOY_MODE" -eq 3 ] && [ "$is_app" -eq 1 ]; then
        enable_service "3tapp-app.service"
    else
        disable_service "3tapp-app.service"
    fi

    # --- Health checks ----------------------------------------------------------
    sleep 2
    run_health_checks

    log_info "============================================="
    log_info "  Post-Image Configuration Complete"
    log_info "============================================="
    log_info ""
    log_info "Verify: https://${WEB_HOST}:${WEB_HTTPS_PORT}/"
}

###############################################################################
# MODE: Normal deployment (no flags)
#
# Detects mode from config.env, deploys tiers in order. For multi-host
# deployments, uses SSH to copy files and run scripts on remote hosts.
###############################################################################

do_deploy() {
    log_info "============================================="
    log_info "  3tapp Deployment"
    log_info "============================================="

    require_root
    detect_os
    detect_mode

    log_info "Stack: ${STACK_NAME}"
    log_info "Mode:  ${DEPLOY_MODE}"
    log_info "Hosts: web=${WEB_HOST} app=${APP_HOST} db=${DB_HOST}"
    check_db_password

    # --- Test SSH connectivity to remote hosts ----------------------------------
    if [ "$DEPLOY_MODE" -ge 2 ]; then
        log_info "Testing SSH connectivity to remote hosts..."
        local ssh_fail=0

        if ! is_local "$DB_HOST"; then
            if ssh $SSH_OPTS "root@${DB_HOST}" "echo ok" &>/dev/null; then
                log_ok "SSH to DB host (${DB_HOST}) succeeded"
            else
                log_error "SSH to DB host (${DB_HOST}) failed. Set up SSH key-based auth first."
                ssh_fail=1
            fi
        fi

        if [ "$DEPLOY_MODE" -eq 3 ] && ! is_local "$APP_HOST"; then
            if ssh $SSH_OPTS "root@${APP_HOST}" "echo ok" &>/dev/null; then
                log_ok "SSH to App host (${APP_HOST}) succeeded"
            else
                log_error "SSH to App host (${APP_HOST}) failed. Set up SSH key-based auth first."
                ssh_fail=1
            fi
        fi

        if ! is_local "$WEB_HOST"; then
            if ssh $SSH_OPTS "root@${WEB_HOST}" "echo ok" &>/dev/null; then
                log_ok "SSH to Web host (${WEB_HOST}) succeeded"
            else
                log_error "SSH to Web host (${WEB_HOST}) failed. Set up SSH key-based auth first."
                ssh_fail=1
            fi
        fi

        if [ "$ssh_fail" -eq 1 ]; then
            log_error "SSH connectivity check failed. Aborting."
            log_info "Set up SSH key-based auth:"
            log_info "  ssh-keygen -t ed25519 -N '' -f ~/.ssh/3tapp_deploy"
            log_info "  ssh-copy-id -i ~/.ssh/3tapp_deploy root@<host>"
            exit 1
        fi
    fi

    # --- Check certificates (required for normal deployment) --------------------
    check_certificates

    # --- Deploy tiers in order: DB first, then App, then Web --------------------

    # 1. DB tier
    log_info "--- Stage 1/3: DB Tier ---"
    deploy_tier "$DB_HOST" "deploy-db.sh" "db"

    # 2. App tier (Mode 3 only; in Modes 1/2, deploy-app.sh auto-skips)
    log_info "--- Stage 2/3: App Tier ---"
    if [ "$DEPLOY_MODE" -eq 3 ]; then
        deploy_tier "$APP_HOST" "deploy-app.sh" "app"
    else
        log_info "Mode ${DEPLOY_MODE}: App tier embedded in web tier, skipping standalone deploy"
    fi

    # 3. Web tier
    log_info "--- Stage 3/3: Web Tier ---"
    deploy_tier "$WEB_HOST" "deploy-web.sh" "web"

    # --- Post-deployment health checks ------------------------------------------
    run_health_checks

    log_info "============================================="
    log_info "  Deployment Complete"
    log_info "============================================="
    log_info ""
    log_info "Mode: ${DEPLOY_MODE}"
    log_info "Web UI: https://${WEB_HOST}:${WEB_HTTPS_PORT}/"
    log_info ""
    log_info "Verify by opening the URL above in a browser."
}

###############################################################################
# MODE: --cleanup
#
# Runs cleanup.sh on all hosts in the stack. Local hosts are cleaned directly,
# remote hosts are cleaned via SSH. Reverse order of deployment (web, app, db).
# Passes through --remove-packages and --restore-security if specified.
###############################################################################

do_cleanup() {
    shift  # remove --cleanup from args
    local cleanup_args="$*"

    log_info "============================================="
    log_info "  3tapp Cleanup (all hosts)"
    log_info "============================================="

    require_root
    detect_os
    detect_mode

    log_info "Mode:  ${DEPLOY_MODE}"
    log_info "Hosts: web=${WEB_HOST} app=${APP_HOST} db=${DB_HOST}"
    log_info "Cleanup args: ${cleanup_args:-none}"

    # Build list of unique hosts in reverse deployment order (web, app, db)
    local -a hosts_ordered=()
    local -a hosts_seen=()

    add_host() {
        local h="$1"
        if [ ${#hosts_seen[@]} -gt 0 ]; then
            for seen in "${hosts_seen[@]}"; do
                if [ "$h" = "$seen" ]; then
                    return 0
                fi
            done
        fi
        hosts_ordered+=("$h")
        hosts_seen+=("$h")
    }

    add_host "$WEB_HOST"
    if [ "$DEPLOY_MODE" -eq 3 ]; then
        add_host "$APP_HOST"
    fi
    add_host "$DB_HOST"

    local total=${#hosts_ordered[@]}
    local count=0

    for host in "${hosts_ordered[@]}"; do
        ((count++)) || true
        log_info "--- Cleanup ${count}/${total}: ${host} ---"

        if is_local "$host"; then
            log_info "Running cleanup locally..."
            bash "${SCRIPT_DIR}/cleanup.sh" $cleanup_args
        else
            # Test SSH connectivity first
            if ! ssh $SSH_OPTS "root@${host}" "echo ok" &>/dev/null; then
                log_error "SSH to ${host} failed. Skipping cleanup on this host."
                log_error "Run cleanup manually: ssh root@${host} then sudo ./cleanup.sh ${cleanup_args}"
                continue
            fi

            local remote_tmp="/tmp/3tapp-cleanup-$$"
            log_info "Copying cleanup script to ${host}..."

            ssh $SSH_OPTS "root@${host}" "mkdir -p ${remote_tmp} && chmod 700 ${remote_tmp}"
            scp $SSH_OPTS "${SCRIPT_DIR}/cleanup.sh" "root@${host}:${remote_tmp}/"
            scp $SSH_OPTS "${SCRIPT_DIR}/functions.sh" "root@${host}:${remote_tmp}/"
            # Copy config.env so cleanup can read DB_USER
            if [ -f "${SCRIPT_DIR}/config.env" ]; then
                scp $SSH_OPTS "${SCRIPT_DIR}/config.env" "root@${host}:${remote_tmp}/"
            fi

            log_info "Running cleanup on ${host}..."
            if ! ssh $SSH_OPTS "root@${host}" "cd ${remote_tmp} && bash ./cleanup.sh ${cleanup_args}"; then
                log_warn "Cleanup on ${host} returned errors (see output above)"
            fi

            # Clean up temp dir
            ssh $SSH_OPTS "root@${host}" "rm -rf ${remote_tmp}" 2>/dev/null || true
            log_ok "Cleanup on ${host} complete"
        fi
    done

    log_info "============================================="
    log_info "  Cleanup Complete (all hosts)"
    log_info "============================================="
}

###############################################################################
# MAIN
###############################################################################

case "${1:-}" in
    --golden)
        do_golden
        ;;
    --configure)
        do_configure
        ;;
    --cleanup)
        do_cleanup "$@"
        ;;
    "")
        do_deploy
        ;;
    *)
        log_error "Unknown option: $1"
        echo ""
        echo "Usage: $(basename "$0") [--golden | --configure | --cleanup [OPTIONS]]"
        echo ""
        echo "  (no args)     Normal deployment (mode auto-detected from config.env)"
        echo "  --golden      Build golden image (all tiers installed, services disabled)"
        echo "  --configure   Post-golden-image configuration (certs, grants, enable services)"
        echo "  --cleanup     Remove 3tapp from all hosts in the stack"
        echo "                Additional options passed to cleanup.sh:"
        echo "                  --remove-packages     Uninstall packages"
        echo "                  --restore-security    Re-enable SELinux and firewall"
        echo ""
        exit 1
        ;;
esac
