# 3tapp Web Tier

## Purpose

User-facing web interface for the 3tapp application. Displays server information, topology of all tiers, connectivity status, and provides a form to submit requests through the tier stack. Shows request history from the database.

In 3-tier mode, communicates with the app tier API. In 2-tier and 1-tier modes, connects directly to MariaDB.

## Dependencies

- **Upstream:** User browsers connect on ports 80 (redirect) and 443 (HTTPS)
- **Downstream (3-tier):** App tier at APP_HOST:APP_PORT (8443)
- **Downstream (2-tier/1-tier):** DB tier at DB_HOST:DB_PORT (3306)

## UI Sections

| Section | Description |
|---------|-------------|
| Web Server | Hostname, IP address, stack name, deployment mode |
| Topology | All tier hosts, ports, hostnames, connectivity status |
| Submit Form | Text input + button to write a record through the tier stack |
| Request History | Table of recent requests stored in the database (last 50) |

## API Endpoints

| Method | Path | Description |
|--------|------|-------------|
| GET | / | Main UI page |
| POST | /submit | Form submission handler (writes to DB, redirects to /) |
| GET | /health | JSON health status of the web tier |
| GET | /api/status | JSON status of all tiers (for AJAX) |

## Configuration

All configuration is read from environment variables (loaded via systemd EnvironmentFile from config.env).

| Variable | Description | Default |
|----------|-------------|---------|
| WEB_HOST | Web tier host (IP or FQDN) | 127.0.0.1 |
| APP_HOST | App tier host (IP or FQDN) | 127.0.0.1 |
| DB_HOST | DB tier host (IP or FQDN) | 127.0.0.1 |
| WEB_HTTP_PORT | HTTP port (redirect) | 80 |
| WEB_HTTPS_PORT | HTTPS port | 443 |
| APP_PORT | App tier API port | 8443 |
| DB_PORT | MariaDB port | 3306 |
| DB_NAME | Database name | threetier |
| DB_USER | Database user | threetier_app |
| DB_PASS | Database password | changeme |
| STACK_NAME | Display name for the stack | 3TierApp |

## Components

- **Nginx** - Reverse proxy, SSL termination (ports 80/443). Config deployed to:
  - RHEL: `/etc/nginx/conf.d/3tapp.conf`
  - Ubuntu: `/etc/nginx/sites-available/3tapp`
- **Gunicorn** - WSGI server binding to `127.0.0.1:5000` (internal, no TLS)
- **Flask** - Web application with UI templates

## Deployment

```bash
cd deploy/
sudo ./deploy-web.sh
```

## Deployment Mode Behavior

| Mode | App Tier Communication | DB Access |
|------|----------------------|-----------|
| 1 (All-in-One) | Embedded (direct function calls) | Direct to localhost:3306 |
| 2 (Two-Tier) | Embedded (direct function calls) | Direct to DB_HOST:3306 |
| 3 (Three-Tier) | HTTPS API calls to APP_HOST:8443 | Via app tier only |

## Troubleshooting

**Nginx won't start:**
```bash
nginx -t                          # Test configuration
systemctl status nginx
journalctl -u nginx --no-pager -n 50
```

**502 Bad Gateway:**
```bash
# Gunicorn is not running or not bound to 127.0.0.1:5000
systemctl status 3tapp-web.service
journalctl -u 3tapp-web.service --no-pager -n 50

# Check if Gunicorn is listening
ss -tlnp | grep 5000
```

**SSL certificate errors:**
```bash
# Verify certs exist at the expected paths
ls -la /etc/pki/tls/certs/fullchain.pem      # RHEL
ls -la /etc/ssl/certs/fullchain.pem           # Ubuntu

# Verify Nginx config references correct cert paths
grep ssl_certificate /etc/nginx/conf.d/3tapp.conf         # RHEL
grep ssl_certificate /etc/nginx/sites-available/3tapp      # Ubuntu
```

**Topology shows "unreachable":**
```bash
# 3-tier mode: test connectivity to app tier
curl -sk https://<APP_HOST>:8443/health

# 2-tier/1-tier mode: test DB connectivity
mysql -u threetier_app -p -h <DB_HOST> -P 3306 -e "SELECT 1;"
```

**Form submission does nothing:**
```bash
# Check browser developer tools for form errors
# Verify the /submit endpoint works
curl -sk -X POST https://localhost/submit -d "message=test"

# Check application logs
journalctl -u 3tapp-web.service --no-pager -n 50 | grep -i error
```
