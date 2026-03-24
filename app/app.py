"""
3tapp App Tier - Flask API

Receives requests from the web tier, interacts with the MariaDB database,
and returns results. Provides health, status, and data endpoints.

Configuration is read from environment variables (loaded via systemd
EnvironmentFile from config.env).
"""

import os
import socket
from datetime import datetime, timezone

import pymysql
from flask import Flask, jsonify, request

app = Flask(__name__)

# ---------------------------------------------------------------------------
# Configuration from environment
# ---------------------------------------------------------------------------

DB_HOST = os.environ.get("DB_HOST", "127.0.0.1")
DB_PORT = int(os.environ.get("DB_PORT", "3306"))
DB_NAME = os.environ.get("DB_NAME", "threetier")
DB_USER = os.environ.get("DB_USER", "threetier_app")
DB_PASS = os.environ.get("DB_PASS", "changeme")
STACK_NAME = os.environ.get("STACK_NAME", "3TierApp")
APP_PORT = int(os.environ.get("APP_PORT", "8443"))

HOSTNAME = socket.gethostname()
try:
    IP_ADDRESS = socket.gethostbyname(HOSTNAME)
except socket.gaierror:
    IP_ADDRESS = "unknown"


# ---------------------------------------------------------------------------
# Database helper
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
# Endpoints
# ---------------------------------------------------------------------------

@app.route("/health", methods=["GET"])
def health():
    """Returns app tier status, hostname, and IP."""
    return jsonify({
        "status": "ok",
        "tier": "app",
        "hostname": HOSTNAME,
        "ip_address": IP_ADDRESS,
        "port": APP_PORT,
        "stack_name": STACK_NAME,
        "timestamp": datetime.now(timezone.utc).isoformat(),
    })


@app.route("/status", methods=["GET"])
def status():
    """Returns connectivity status to the DB tier."""
    db_status = "unreachable"
    db_error = None
    conn = None
    try:
        conn = get_db_connection()
        conn.ping()
        db_status = "connected"
    except Exception as e:
        db_error = str(e)
    finally:
        if conn:
            conn.close()

    return jsonify({
        "tier": "app",
        "hostname": HOSTNAME,
        "ip_address": IP_ADDRESS,
        "db_host": DB_HOST,
        "db_port": DB_PORT,
        "db_status": db_status,
        "db_error": db_error,
    })


@app.route("/data", methods=["GET"])
def get_data():
    """Queries the DB tier and returns stored request records."""
    conn = None
    try:
        conn = get_db_connection()
        with conn.cursor() as cursor:
            cursor.execute(
                "SELECT id, timestamp, source_host, source_ip, message "
                "FROM requests ORDER BY timestamp DESC LIMIT 50"
            )
            rows = cursor.fetchall()

        # Convert datetime objects to ISO format strings for JSON
        for row in rows:
            if row.get("timestamp"):
                row["timestamp"] = row["timestamp"].isoformat()

        return jsonify({"status": "ok", "records": rows, "count": len(rows)})
    except Exception as e:
        return jsonify({"status": "error", "message": str(e)}), 500
    finally:
        if conn:
            conn.close()


@app.route("/data", methods=["POST"])
def post_data():
    """Writes a record to the DB tier."""
    body = request.get_json(silent=True) or {}
    message = body.get("message", "")

    if not message:
        return jsonify({"status": "error", "message": "Missing 'message' field"}), 400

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
        return jsonify({"status": "ok", "message": "Record written", "source": HOSTNAME})
    except Exception as e:
        return jsonify({"status": "error", "message": str(e)}), 500
    finally:
        if conn:
            conn.close()


# ---------------------------------------------------------------------------
# Topology
# ---------------------------------------------------------------------------

@app.route("/topology", methods=["GET"])
def topology():
    """Returns topology information for all tiers from app_info table."""
    conn = None
    try:
        conn = get_db_connection()
        with conn.cursor() as cursor:
            cursor.execute(
                "SELECT tier, stack_name, hostname, ip_address, port "
                "FROM app_info ORDER BY tier"
            )
            rows = cursor.fetchall()
        return jsonify({"status": "ok", "topology": {row["tier"]: row for row in rows}})
    except Exception as e:
        return jsonify({"status": "error", "message": str(e), "topology": {}}), 500
    finally:
        if conn:
            conn.close()


# ---------------------------------------------------------------------------
# App info registration
# ---------------------------------------------------------------------------

@app.route("/register", methods=["POST"])
def register():
    """Updates the app tier's entry in app_info. Called by deploy-app.sh."""
    conn = None
    try:
        conn = get_db_connection()
        with conn.cursor() as cursor:
            cursor.execute(
                "UPDATE app_info SET stack_name=%s, hostname=%s, ip_address=%s, "
                "port=%s, last_updated=NOW() WHERE tier='app'",
                (STACK_NAME, HOSTNAME, IP_ADDRESS, APP_PORT),
            )
        conn.commit()
        return jsonify({"status": "ok", "message": "App tier registered"})
    except Exception as e:
        return jsonify({"status": "error", "message": str(e)}), 500
    finally:
        if conn:
            conn.close()
