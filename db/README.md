# 3tapp DB Tier

## Purpose

MariaDB database tier for the 3tapp application. Stores user-submitted request records and tier identity information. Provides the data layer that the app tier (or web tier in 2-tier mode) connects to on port 3306.

## Dependencies

- **Upstream:** App tier (3-tier mode) or Web tier (2-tier / 1-tier mode) connects to this tier
- **Downstream:** None (this is the bottom of the stack)

## Configuration

| Variable | Description | Default |
|----------|-------------|---------|
| DB_HOST | Address of the DB host (IP or FQDN) | 10.0.1.30 |
| DB_PORT | MariaDB listening port | 3306 |
| DB_NAME | Application database name | threetier |
| DB_USER | Application database user | threetier_app |
| DB_PASS | Application database password | changeme |

Configuration override file deployed to:
- **RHEL:** `/etc/my.cnf.d/3tapp-server.cnf`
- **Ubuntu:** `/etc/mysql/mariadb.conf.d/99-3tapp-server.cnf`

## Schema

### requests

Stores records submitted via the web UI form.

| Column | Type | Description |
|--------|------|-------------|
| id | INT (PK) | Auto-increment primary key |
| timestamp | DATETIME | Time the record was created |
| source_host | VARCHAR(255) | Hostname of the tier that sent the request |
| source_ip | VARCHAR(45) | IP address of the tier that sent the request |
| message | VARCHAR(500) | User-submitted message from the web UI |

### app_info

Stores identity information for each deployed tier.

| Column | Type | Description |
|--------|------|-------------|
| id | INT (PK) | Auto-increment primary key |
| stack_name | VARCHAR(255) | Stack name from config.env |
| tier | VARCHAR(50) | Tier identifier: web, app, or db |
| hostname | VARCHAR(255) | System hostname of the tier's machine |
| ip_address | VARCHAR(45) | IP address of the tier's machine |
| port | INT | Primary listening port for the tier |
| last_updated | DATETIME | Last time this row was updated |

## Deployment

```bash
cd deploy/
sudo ./deploy-db.sh
```

## Troubleshooting

**MariaDB won't start:**
```bash
systemctl status mariadb
journalctl -u mariadb --no-pager -n 50
```

**Remote connection refused:**
```bash
# Verify bind-address is 0.0.0.0
mysql -u root -e "SHOW VARIABLES LIKE 'bind_address';"

# Verify firewall port is open
firewall-cmd --list-ports        # RHEL
ufw status                       # Ubuntu

# Verify user grant exists for the connecting host
mysql -u root -e "SELECT user, host FROM mysql.user WHERE user='threetier_app';"
```

**Application user can't authenticate:**
```bash
# Test from the DB host
mysql -u threetier_app -p -h localhost -e "USE threetier; SELECT COUNT(*) FROM requests;"

# Check grants
mysql -u root -e "SHOW GRANTS FOR 'threetier_app'@'<connecting_host>';"
```
