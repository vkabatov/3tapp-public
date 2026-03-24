# 3tapp - Three-Tier Application

A simple three-tier application (web, app, db) that generates real network traffic between tiers. Designed for network policy testing and traffic visibility -- security teams can observe and validate firewall rules, segmentation policies, and traffic flows across a standard web application architecture.

## Prerequisites

- **OS:** RHEL 9 or Ubuntu 22.04+
- **Access:** Root (sudo)
- **Git:** Install before cloning: `dnf install -y git` (RHEL) or `apt-get install -y git` (Ubuntu)
- **Wildcard TLS certificate** matching your deployment domain (e.g., `*.lab.example.com`)
- **SSH key-based auth** to remote hosts (for multi-host deployments only)

## Certificate File Format

Place three PEM files in `/root/Downloads/` before deployment:
```bash
scp -r ~/Downloads/certs/* root@<TARGET_IP>:/root/Downloads
```
| File | Contents | How to create |
|------|----------|---------------|
| `fullchain.pem` | Server cert + intermediate/CA chain (leaf first, root last) | `cat server.crt ca-bundle.crt > fullchain.pem` |
| `cert.pem` | Server (leaf) certificate only | Copy your `.crt` file as-is |
| `privkey.pem` | Private key (unencrypted, no passphrase) | The `.key` file from your CSR |

The same wildcard certificate is used by both the web tier (Nginx) and the app tier (Gunicorn HTTPS).

## Quickstart: All-in-One (Mode 1) - RHEL 9

Deploy all three tiers on a single RHEL 9 machine.

### Step 0: Set up SSH access to the target

```bash
# Generate a key pair with no passphrase (if you don't already have one)
ssh-keygen -t ed25519 -N '' -f ~/.ssh/id_ed25519

# Accept the target's host key and copy your public key (one-time setup)
# This avoids all future prompts for this host.
ssh-copy-id -o StrictHostKeyChecking=accept-new root@<TARGET_IP>

# Verify passwordless, promptless access works
ssh -o BatchMode=yes root@<TARGET_IP> "hostname"
# If this prints the hostname with no prompts, you're good.
# If it fails, check that:
#   - PermitRootLogin is set to 'yes' in /etc/ssh/sshd_config on the target
#   - Your public key is in /root/.ssh/authorized_keys on the target
```

### Step 1: Get the repo on the target machine

```bash
ssh root@<TARGET_IP>

# Option A: git clone (recommended)
dnf install -y git
rm -rf /root/3tapp && git clone https://github.com/vkabatov/3tapp-public /root/3tapp

# Option B: scp (from your dev machine)
scp -r /path/to/3tapp root@<TARGET_IP>:/root/3tapp

# Option C: rsync (preserves permissions, faster for re-copies)
rsync -avz /path/to/3tapp/ root@<TARGET_IP>:/root/3tapp/

# Option D: tar + scp (single archive, avoids many small file transfers)
cd /path/to
tar czf 3tapp.tar.gz --exclude='.git' 3tapp/
scp 3tapp.tar.gz root@<TARGET_IP>:/root/
ssh root@<TARGET_IP> "cd /root && tar xzf 3tapp.tar.gz && rm 3tapp.tar.gz"
```

To update an existing clone later:
```bash
cd /root/3tapp && git pull
```

### Step 2: Place certificates on the target

Copy your wildcard certificate files to `/root/Downloads/` on the target:

```bash
# From your dev machine (adjust source paths to where your certs are)
scp fullchain.pem cert.pem privkey.pem root@<TARGET_IP>:/root/Downloads/

# Or on the target machine, if certs are already there under different names:
ssh root@<TARGET_IP>
mkdir -p /root/Downloads
cp /path/to/your-server.crt /root/Downloads/cert.pem
cp /path/to/your-server.key /root/Downloads/privkey.pem
cat /path/to/your-server.crt /path/to/ca-bundle.crt > /root/Downloads/fullchain.pem
```

### Step 3: Configure

SSH to the target and edit config.env:

```bash
ssh root@<TARGET_IP>
cd /root/3tapp

vi deploy/config.env
#  Set all three hosts to this machine's IP:
#    WEB_HOST="<TARGET_IP>"
#    APP_HOST="<TARGET_IP>"
#    DB_HOST="<TARGET_IP>"
#  Change the database password:
#    DB_PASS="your-password"
#  Optionally set a stack name:
#    STACK_NAME="Lab-East"
```

### Step 4: Deploy

```bash
sudo ./deploy/deploy.sh
```

### Step 5: Verify

Open `https://<TARGET_IP>/` in a browser. You should see the 3tapp UI with:
- Server hostname and IP
- Topology showing all three tiers
- A form to submit test messages
- Request history table

## Quickstart: Multi-Host (Modes 2 and 3)

Deploy tiers across separate machines. Run from a control host or the web host that is part of the 3-tier app stack.

```bash
# 1. Clone the repo on the control/web host (if not already done)
dnf install -y git
rm -rf /root/3tapp && git clone https://github.com/vkabatov/3tapp-public /root/3tapp
cd /root/3tapp

# 2. Edit config.env with distinct host addresses
vi deploy/config.env
#    Mode 2 (web+app on one host, db on another):
#      WEB_HOST="10.0.1.10"  APP_HOST="10.0.1.10"  DB_HOST="10.0.1.30"
#    Mode 3 (each tier on its own host):
#      WEB_HOST="10.0.1.10"  APP_HOST="10.0.1.20"  DB_HOST="10.0.1.30"

# 3. Set up passwordless SSH from this host to each REMOTE host
#    (skip any host that is this machine -- deploy.sh detects local hosts automatically)
#    Ensure PermitRootLogin is set to 'yes' in /etc/ssh/sshd_config on each remote host
ssh-keygen -t ed25519 -N '' -f ~/.ssh/id_ed25519    # skip if you already have a key
ssh-copy-id -o StrictHostKeyChecking=accept-new root@10.0.1.20
ssh-copy-id -o StrictHostKeyChecking=accept-new root@10.0.1.30

# Verify promptless access works to each remote host
ssh -o BatchMode=yes root@10.0.1.20 "hostname"
ssh -o BatchMode=yes root@10.0.1.30 "hostname"

# 4. Place certificates on THIS host only
#    deploy.sh automatically copies them to remote hosts during deployment
cp your-certs/*.pem /root/Downloads/

# 5. Deploy (copies repo, certs, and scripts to remote hosts via SSH)
sudo ./deploy/deploy.sh

# 6. (Optional) Remove SSH access when done
#    Only if you no longer need SSH to these hosts
ssh root@10.0.1.20 "rm -f ~/.ssh/authorized_keys"
ssh root@10.0.1.30 "rm -f ~/.ssh/authorized_keys"
```

## Golden Image Workflow

Build a single VM image containing all tiers, then clone and configure per environment.

```bash
# Phase 1: Build (on a clean RHEL 9 / Ubuntu VM)
dnf install -y git
rm -rf /root/3tapp && git clone https://github.com/vkabatov/3tapp-public /root/3tapp
cd /root/3tapp
sudo ./deploy/deploy.sh --golden
# Clean up, shut down, export as OVA or QCOW2

# Phase 2: Deploy (on each cloned VM)
vi deploy/config.env               # Edit the REPO copy (not /opt/3tapp/deploy/)
cp your-certs/*.pem /root/Downloads/
sudo ./deploy/deploy.sh --configure
```

`--golden` installs all tiers with services disabled. `--configure` reads config.env, deploys certificates, re-templates Nginx, re-creates DB grants, and enables only the services needed for this host's role.

## Cleanup

**All hosts in the stack** (run from the control/web host -- requires the same SSH access as deployment):

```bash
sudo ./deploy/deploy.sh --cleanup
sudo ./deploy/deploy.sh --cleanup --remove-packages
sudo ./deploy/deploy.sh --cleanup --restore-security
sudo ./deploy/deploy.sh --cleanup --remove-packages --restore-security
```

Cleanup runs in reverse deployment order (web, then app, then db). Any flags after `--cleanup` are passed through to each host's `cleanup.sh`.

**Single machine only** (run directly on that machine):

```bash
sudo ./deploy/cleanup.sh
sudo ./deploy/cleanup.sh --remove-packages --restore-security
```

Options:
- `--remove-packages` -- Uninstall nginx, mariadb-server, python3-pip, gcc, etc.
- `--restore-security` -- Re-enable SELinux (enforcing) and firewall (deploy scripts disable them)

## Deployment Order

Tiers are always deployed in this order: **DB first, then App, then Web**. This ensures each tier's dependencies are available when it starts.

## Deployment Modes

The mode is auto-detected from `config.env` by comparing host values:

| Mode | Topology | When |
|------|----------|------|
| 1 | All-in-One | `WEB_HOST == APP_HOST == DB_HOST` |
| 2 | Two-Tier (web+app combined, separate db) | `WEB_HOST == APP_HOST != DB_HOST` |
| 3 | Three-Tier (all separate) | All hosts differ |

## Project Structure

```
3tapp/
├── deploy/              # Deployment scripts and configuration
│   ├── deploy.sh        # Main orchestrator (--golden, --configure, --cleanup)
│   ├── deploy-db.sh     # DB tier deployment
│   ├── deploy-app.sh    # App tier deployment
│   ├── deploy-web.sh    # Web tier deployment
│   ├── cleanup.sh       # Remove all 3tapp components from a machine
│   ├── functions.sh     # Shared helper functions
│   └── config.env       # Configuration (hosts, ports, credentials)
├── web/                 # Web tier (Nginx + Flask + Gunicorn)
├── app/                 # App tier (Flask API + Gunicorn)
├── db/                  # DB tier (MariaDB schema and config)
├── systemd/             # Systemd service files
├── ARCHITECTURE.md      # System architecture and diagrams
└── PROJECT_PLAN_V1.md   # Full project plan and design decisions
```

See [PROJECT_PLAN_V1.md](PROJECT_PLAN_V1.md) for full design details, technology rationale, and implementation phases.
