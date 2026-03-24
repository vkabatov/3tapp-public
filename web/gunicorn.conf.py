"""
3tapp Web Tier - Gunicorn Configuration

Binds to 127.0.0.1:5000 (internal only). Nginx reverse-proxies to this.
No TLS here - Nginx handles SSL termination.
Referenced by systemd/3tapp-web.service via --config flag.
"""

# ---------------------------------------------------------------------------
# Binding - localhost only, Nginx proxies from 443
# ---------------------------------------------------------------------------

bind = "127.0.0.1:5000"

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

proc_name = "3tapp-web"
