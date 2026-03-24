# ARCHITECTURE.md

## Overview

3tapp is a three-tier web application (web, app, db) deployed on bare metal or VMs using bash scripts. It generates real network traffic between tiers for security teams to test firewall rules, segmentation policies, and traffic visibility. The application supports three deployment modes -- all-in-one, two-tier, and three-tier -- determined automatically from a single configuration file.

## Deployment Modes

```
┌─────────────────────────────────────────────────────────────────────┐
│ MODE 1: All-in-One (1-tier)                                         │
│                                                                     │
│  ┌──────────────────────────────────────────────────────────────┐   │
│  │                    SINGLE HOST                               │   │
│  │  Nginx ──▶ Flask(web+app) ──▶ MariaDB                       │   │
│  │  :80/:443       :5000            :3306                       │   │
│  └──────────────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────────────┐
│ MODE 2: Two-Tier (web+app combined >> db)                           │
│                                                                     │
│  ┌────────────────────────────────┐    ┌─────────────────────────┐  │
│  │       WEB + APP HOST           │    │       DB HOST            │  │
│  │  Nginx ──▶ Flask(web+app)      │───▶│  MariaDB                │  │
│  │  :80/:443       :5000          │3306│  :3306                   │  │
│  └────────────────────────────────┘    └─────────────────────────┘  │
└─────────────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────────────┐
│ MODE 3: Three-Tier (web >> app >> db)                               │
│                                                                     │
│  ┌──────────────┐    ┌──────────────┐    ┌──────────────────────┐  │
│  │   WEB HOST    │    │   APP HOST    │    │   DB HOST            │  │
│  │  Nginx ──▶    │    │  Flask(app)   │    │  MariaDB             │  │
│  │  Flask(web)   │───▶│  +Gunicorn    │───▶│  :3306               │  │
│  │  :80/:443     │8443│  :8443        │3306│                      │  │
│  └──────────────┘    └──────────────┘    └──────────────────────┘  │
└─────────────────────────────────────────────────────────────────────┘
```

## Services and Components

| Tier | Component | Port | Protocol | Description |
|------|-----------|------|----------|-------------|
| Web | Nginx | 80 | HTTP | Redirects to HTTPS |
| Web | Nginx | 443 | HTTPS | SSL termination, reverse proxy to Gunicorn |
| Web | Gunicorn + Flask | 5000 | HTTP (localhost only) | Web UI: topology, form, history |
| App | Gunicorn + Flask | 8443 | HTTPS | API endpoints: /health, /data, /status, /topology |
| DB | MariaDB | 3306 | MySQL | Application database (threetier) |

## Data Flow

### 3-Tier Mode (Mode 3)

```
Browser ──TCP 443──▶ Web Host (Nginx :443 ──▶ Gunicorn :5000)
                                   │
                              TCP 8443 (HTTPS)
                                   ▼
                          App Host (Gunicorn :8443)
                                   │
                              TCP 3306
                                   ▼
                          DB Host (MariaDB :3306)
```

### 2-Tier Mode (Mode 2)

```
Browser ──TCP 443──▶ Web+App Host (Nginx :443 ──▶ Gunicorn :5000)
                                   │
                              TCP 3306
                                   ▼
                          DB Host (MariaDB :3306)
```

### 1-Tier Mode (Mode 1)

```
Browser ──TCP 443──▶ Localhost (Nginx :443 ──▶ Gunicorn :5000 ──▶ MariaDB :3306)
                     All on 127.0.0.1
```

The web tier UI displays a form that writes user-submitted messages through all tiers to the database. The topology section shows all tier addresses and connectivity status. Request history displays records stored in MariaDB.

## Network Requirements

| Source | Destination | Port | Required In |
|--------|-------------|------|-------------|
| Browser | Web Host | 80, 443 | All modes |
| Web Host | App Host | 8443 | Mode 3 only |
| App Host | DB Host | 3306 | Mode 3 only |
| Web+App Host | DB Host | 3306 | Modes 1, 2 |
| Deploy Host | All Hosts | 22 | Multi-host deployment (temporary) |

Host firewalls (firewalld, ufw) are disabled by deploy scripts. Network policy is managed externally -- testing those external policies is the purpose of this application.

## Certificate Configuration

A single wildcard TLS certificate is shared across the web and app tiers.

| File | Used By | Purpose |
|------|---------|---------|
| `fullchain.pem` | Nginx (ssl_certificate), Gunicorn (certfile) | Server cert + CA chain |
| `cert.pem` | Reserved | Leaf certificate only |
| `privkey.pem` | Nginx (ssl_certificate_key), Gunicorn (keyfile) | Private key |

Source location: `/root/Downloads/` (placed by operator before deployment).

Deployed to OS-specific paths by deploy scripts:
- RHEL: `/etc/pki/tls/certs/` and `/etc/pki/tls/private/`
- Ubuntu: `/etc/ssl/certs/` and `/etc/ssl/private/`

## Database Schema

```
threetier
├── requests       # User-submitted messages (id, timestamp, source_host, source_ip, message)
└── app_info       # Tier registration (id, stack_name, tier, hostname, ip_address, port, last_updated)
```

## Per-Tier Documentation

- [web/README.md](web/README.md) -- Web tier: Nginx, Flask UI, templates, Gunicorn config
- [app/README.md](app/README.md) -- App tier: Flask API, endpoints, HTTPS, Gunicorn config
- [db/README.md](db/README.md) -- DB tier: MariaDB schema, grants, configuration
