"""
3tapp Web Tier - Flask Web Application

User-facing web interface that displays topology information, provides a
form to write data through all tiers, and shows request history.

In 3-tier mode: calls the app tier API (APP_HOST:APP_PORT).
In 2-tier/1-tier mode: connects directly to MariaDB (app tier logic embedded).

Configuration is read from environment variables (loaded via systemd
EnvironmentFile from config.env).
"""

import os
import socket
from datetime import datetime, timezone

import urllib3
import pymysql
import requests as http_requests
from flask import Flask, jsonify, redirect, render_template, request, url_for

# Suppress InsecureRequestWarning when calling app tier with verify=False.
# The wildcard cert may not match the IP if IPs are used instead of FQDNs.
urllib3.disable_warnings(urllib3.exceptions.InsecureRequestWarning)

app = Flask(__name__)

# ---------------------------------------------------------------------------
# Configuration from environment
# ---------------------------------------------------------------------------

WEB_HOST = os.environ.get("WEB_HOST", "127.0.0.1")
APP_HOST = os.environ.get("APP_HOST", "127.0.0.1")
DB_HOST = os.environ.get("DB_HOST", "127.0.0.1")
WEB_HTTP_PORT = int(os.environ.get("WEB_HTTP_PORT", "80"))
WEB_HTTPS_PORT = int(os.environ.get("WEB_HTTPS_PORT", "443"))
APP_PORT = int(os.environ.get("APP_PORT", "8443"))
DB_PORT = int(os.environ.get("DB_PORT", "3306"))
DB_NAME = os.environ.get("DB_NAME", "threetier")
DB_USER = os.environ.get("DB_USER", "threetier_app")
DB_PASS = os.environ.get("DB_PASS", "changeme")
STACK_NAME = os.environ.get("STACK_NAME", "3TierApp")
APP_COLOR = os.environ.get("APP_COLOR", "#1a1a2e")

HOSTNAME = socket.gethostname()
try:
    IP_ADDRESS = socket.gethostbyname(HOSTNAME)
except socket.gaierror:
    IP_ADDRESS = "unknown"

# Determine deployment mode by comparing host values.
if WEB_HOST == APP_HOST == DB_HOST:
    DEPLOY_MODE = 1
elif WEB_HOST == APP_HOST:
    DEPLOY_MODE = 2
else:
    DEPLOY_MODE = 3

# In modes 1 and 2, the web tier connects directly to DB.
# In mode 3, the web tier calls the app tier API.
DIRECT_DB = DEPLOY_MODE in (1, 2)
APP_URL = f"https://{APP_HOST}:{APP_PORT}"


# ---------------------------------------------------------------------------
# Database helper (used in 1-tier and 2-tier modes)
# ---------------------------------------------------------------------------

def get_db_connection():
    """Create and return a new database connection."""
    return pymysql.connect(
        host=DB_HOST,
        port=DB_PORT,
        user=DB_USER,
        password=DB_PASS,
        database=DB_NAME,
        charset="utf8mb4",
        cursorclass=pymysql.cursors.DictCursor,
        connect_timeout=5,
    )


# ---------------------------------------------------------------------------
# Tier communication helpers
# ---------------------------------------------------------------------------

def get_app_health():
    """Get app tier health status."""
    if DIRECT_DB:
        return {
            "status": "ok",
            "tier": "app (embedded)",
            "hostname": HOSTNAME,
            "ip_address": IP_ADDRESS,
            "port": APP_PORT,
            "stack_name": STACK_NAME,
            "mode": "direct",
        }
    try:
        resp = http_requests.get(f"{APP_URL}/health", timeout=5, verify=False)
        return resp.json()
    except Exception as e:
        return {"status": "unreachable", "error": str(e)}


def get_db_status():
    """Get DB connectivity status."""
    if DIRECT_DB:
        conn = None
        try:
            conn = get_db_connection()
            conn.ping()
            return {"db_status": "connected", "db_host": DB_HOST, "db_port": DB_PORT}
        except Exception as e:
            return {"db_status": "unreachable", "db_error": str(e),
                    "db_host": DB_HOST, "db_port": DB_PORT}
        finally:
            if conn:
                conn.close()
    try:
        resp = http_requests.get(f"{APP_URL}/status", timeout=5, verify=False)
        return resp.json()
    except Exception as e:
        return {"db_status": "unreachable", "error": str(e)}


def get_records():
    """Get recent request records."""
    if DIRECT_DB:
        conn = None
        try:
            conn = get_db_connection()
            with conn.cursor() as cursor:
                cursor.execute(
                    "SELECT id, timestamp, source_host, source_ip, message "
                    "FROM requests ORDER BY timestamp DESC LIMIT 50"
                )
                rows = cursor.fetchall()
            for row in rows:
                if row.get("timestamp"):
                    row["timestamp"] = row["timestamp"].isoformat()
            return {"status": "ok", "records": rows, "count": len(rows)}
        except Exception as e:
            return {"status": "error", "message": str(e), "records": []}
        finally:
            if conn:
                conn.close()
    try:
        resp = http_requests.get(f"{APP_URL}/data", timeout=5, verify=False)
        return resp.json()
    except Exception as e:
        return {"status": "error", "message": str(e), "records": []}


def write_record(message):
    """Write a request record through the tier stack."""
    if DIRECT_DB:
        conn = None
        try:
            conn = get_db_connection()
            with conn.cursor() as cursor:
                cursor.execute(
                    "INSERT INTO requests (source_host, source_ip, message) "
                    "VALUES (%s, %s, %s)",
                    (HOSTNAME, IP_ADDRESS, message),
                )
            conn.commit()
            return {"status": "ok", "message": "Record written", "source": HOSTNAME}
        except Exception as e:
            return {"status": "error", "message": str(e)}
        finally:
            if conn:
                conn.close()
    try:
        resp = http_requests.post(
            f"{APP_URL}/data",
            json={"message": message},
            timeout=5,
            verify=False,
        )
        return resp.json()
    except Exception as e:
        return {"status": "error", "message": str(e)}


def get_topology():
    """Get topology information for all tiers from app_info table."""
    if DIRECT_DB:
        conn = None
        try:
            conn = get_db_connection()
            with conn.cursor() as cursor:
                cursor.execute(
                    "SELECT tier, stack_name, hostname, ip_address, port "
                    "FROM app_info ORDER BY tier"
                )
                rows = cursor.fetchall()
            return {row["tier"]: row for row in rows}
        except Exception:
            return {}
        finally:
            if conn:
                conn.close()
    # In 3-tier mode, query topology from app tier's /topology endpoint
    try:
        resp = http_requests.get(f"{APP_URL}/topology", timeout=5, verify=False)
        data = resp.json()
        return data.get("topology", {})
    except Exception:
        return {}


# ---------------------------------------------------------------------------
# Routes
# ---------------------------------------------------------------------------

def _build_template_context():
    """Build the common template context dict for index.html."""
    app_health = get_app_health()
    db_status = get_db_status()
    records_data = get_records()
    topology = get_topology()
    mode_labels = {1: "All-in-One", 2: "Two-Tier", 3: "Three-Tier"}

    return {
        "stack_name": STACK_NAME,
        "app_color": APP_COLOR,
        "hostname": HOSTNAME,
        "ip_address": IP_ADDRESS,
        "deploy_mode": DEPLOY_MODE,
        "mode_label": mode_labels.get(DEPLOY_MODE, "Unknown"),
        "web_host": WEB_HOST,
        "app_host": APP_HOST,
        "db_host": DB_HOST,
        "web_https_port": WEB_HTTPS_PORT,
        "app_port": APP_PORT,
        "db_port": DB_PORT,
        "app_health": app_health,
        "db_status": db_status,
        "records": records_data.get("records", []),
        "record_count": records_data.get("count", 0),
        "topology": topology,
    }


@app.route("/", methods=["GET"])
def index():
    """Render the main UI page."""
    return render_template("index.html", **_build_template_context())


@app.route("/submit", methods=["POST"])
def submit():
    """Handle form submission - write a record through the tier stack."""
    message = request.form.get("message", "").strip()
    if not message:
        return jsonify({"status": "error", "message": "Message cannot be empty"}), 400

    result = write_record(message)
    if result.get("status") == "error":
        # Show error inline rather than silently swallowing it
        return render_template(
            "index.html",
            error_message=result.get("message", "Write failed"),
            **_build_template_context(),
        )
    # Redirect back to main page (POST-redirect-GET pattern)
    return redirect(url_for("index"))


@app.route("/health", methods=["GET"])
def health():
    """Web tier health endpoint."""
    return jsonify({
        "status": "ok",
        "tier": "web",
        "hostname": HOSTNAME,
        "ip_address": IP_ADDRESS,
        "port": WEB_HTTPS_PORT,
        "stack_name": STACK_NAME,
        "deploy_mode": DEPLOY_MODE,
        "timestamp": datetime.now(timezone.utc).isoformat(),
    })


@app.route("/api/status", methods=["GET"])
def api_status():
    """JSON API for overall system status (used for AJAX refresh)."""
    app_health = get_app_health()
    db_status_info = get_db_status()

    app_ok = app_health.get("status") == "ok"
    db_ok = db_status_info.get("db_status") == "connected"

    return jsonify({
        "web": {"status": "ok", "hostname": HOSTNAME, "ip": IP_ADDRESS},
        "app": app_health,
        "db": db_status_info,
        "app_ok": app_ok,
        "db_ok": db_ok,
        "deploy_mode": DEPLOY_MODE,
    })
