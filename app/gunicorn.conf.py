"""
3tapp App Tier - Gunicorn Configuration

Binds to 0.0.0.0:8443 with HTTPS using the deployed wildcard certificate.
Referenced by systemd/3tapp-app.service via --config flag.
"""

import os

# ---------------------------------------------------------------------------
# Binding
# ---------------------------------------------------------------------------

bind = "0.0.0.0:{}".format(os.environ.get("APP_PORT", "8443"))

# ---------------------------------------------------------------------------
# TLS - Wildcard certificate (same cert used by web tier)
#
# Cert paths are OS-dependent:
#   RHEL:   /etc/pki/tls/certs/ and /etc/pki/tls/private/
#   Ubuntu: /etc/ssl/certs/ and /etc/ssl/private/
# Detect automatically by checking which path exists.
# ---------------------------------------------------------------------------

if os.path.exists("/etc/pki/tls/certs/fullchain.pem"):
    certfile = "/etc/pki/tls/certs/fullchain.pem"
    keyfile = "/etc/pki/tls/private/privkey.pem"
else:
    certfile = "/etc/ssl/certs/fullchain.pem"
    keyfile = "/etc/ssl/private/privkey.pem"

# ---------------------------------------------------------------------------
# Workers and performance
# ---------------------------------------------------------------------------

workers = 2
threads = 2
timeout = 30

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

accesslog = "-"
errorlog = "-"
loglevel = "info"

# ---------------------------------------------------------------------------
# Process naming
# ---------------------------------------------------------------------------

proc_name = "3tapp-app"
