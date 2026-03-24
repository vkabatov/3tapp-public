# 3tapp App Tier

## Purpose

Flask API that serves as the application/business logic tier. Receives requests from the web tier, forwards data operations to MariaDB, and returns results. In 3-tier mode, this runs as a standalone HTTPS service on port 8443. In 2-tier mode, this functionality is merged into the web tier.

## Dependencies

- **Upstream:** Web tier sends requests to this tier on APP_PORT (8443)
- **Downstream:** Connects to DB tier on DB_PORT (3306)

## API Endpoints

| Method | Path | Description |
|--------|------|-------------|
| GET | /health | Returns app tier status, hostname, IP, stack name |
| GET | /status | Returns connectivity status to DB tier |
| GET | /data | Queries and returns recent request records from DB (limit 50) |
| POST | /data | Writes a request record to DB. Body: `{"message": "text"}` |
| GET | /topology | Returns all tier info from app_info table (used by web tier in 3-tier mode) |
| POST | /register | Updates app tier entry in app_info table |

### Example Requests

```bash
# Health check
curl -sk https://app-host:8443/health

# Check DB connectivity
curl -sk https://app-host:8443/status

# Read records
curl -sk https://app-host:8443/data

# Write a record
curl -sk -X POST https://app-host:8443/data \
  -H "Content-Type: application/json" \
  -d '{"message": "test from curl"}'
```

## Configuration

All configuration is read from environment variables (loaded via systemd EnvironmentFile from config.env).

| Variable | Description | Default |
|----------|-------------|---------|
| APP_PORT | HTTPS listening port | 8443 |
| DB_HOST | MariaDB host (IP or FQDN) | 127.0.0.1 |
| DB_PORT | MariaDB port | 3306 |
| DB_NAME | Database name | threetier |
| DB_USER | Database user | threetier_app |
| DB_PASS | Database password | changeme |
| STACK_NAME | Stack identifier for UI display | 3TierApp |

## TLS

Uses the same wildcard certificate as the web tier. Gunicorn serves HTTPS directly (no reverse proxy).

Certificate paths (auto-detected by gunicorn.conf.py):
- **RHEL:** `/etc/pki/tls/certs/fullchain.pem`, `/etc/pki/tls/private/privkey.pem`
- **Ubuntu:** `/etc/ssl/certs/fullchain.pem`, `/etc/ssl/private/privkey.pem`

## Deployment

```bash
cd deploy/
sudo ./deploy-app.sh
```

In 2-tier mode (WEB_HOST == APP_HOST), `deploy-app.sh` exits early. App tier logic is served by the web tier instead.

## Troubleshooting

**Service won't start:**
```bash
systemctl status 3tapp-app.service
journalctl -u 3tapp-app.service --no-pager -n 50
```

**Certificate errors:**
```bash
# Verify certs exist and are readable by the app user
ls -la /etc/pki/tls/certs/fullchain.pem      # RHEL
ls -la /etc/ssl/certs/fullchain.pem           # Ubuntu
ls -la /etc/pki/tls/private/privkey.pem       # RHEL
ls -la /etc/ssl/private/privkey.pem           # Ubuntu

# Check if app user can read the private key
sudo -u threetier cat /etc/pki/tls/private/privkey.pem > /dev/null && echo "OK" || echo "DENIED"
```

**Cannot connect to DB:**
```bash
# Test DB connectivity from the app host
mysql -u threetier_app -p -h <DB_HOST> -P 3306 -e "USE threetier; SELECT 1;"

# Check firewall on DB host allows port 3306 from this host
```

**Endpoint returns 500:**
```bash
# Check app logs
journalctl -u 3tapp-app.service --no-pager -n 100 | grep -i error
```
