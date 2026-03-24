-- 3tapp Database Initialization
-- Creates the threetier database and application tables.
-- User creation and grants are handled by deploy-db.sh (host-dependent).

CREATE DATABASE IF NOT EXISTS threetier
    CHARACTER SET utf8mb4
    COLLATE utf8mb4_unicode_ci;

USE threetier;

-- Stores records submitted via the web UI form.
-- Each row represents a single user-submitted request that traversed
-- the tier stack (web -> app -> db).
CREATE TABLE IF NOT EXISTS requests (
    id INT AUTO_INCREMENT PRIMARY KEY,
    timestamp DATETIME DEFAULT CURRENT_TIMESTAMP,
    source_host VARCHAR(255) COMMENT 'Hostname of the tier that sent the request',
    source_ip VARCHAR(45) COMMENT 'IP address of the tier that sent the request',
    message VARCHAR(500) COMMENT 'User-submitted message from the web UI form'
) ENGINE=InnoDB;

-- Stores identity information for each deployed tier.
-- Populated by the deploy scripts and updated at service startup.
-- Displayed in the web UI topology section.
CREATE TABLE IF NOT EXISTS app_info (
    id INT AUTO_INCREMENT PRIMARY KEY,
    stack_name VARCHAR(255) COMMENT 'Deployment stack name from config.env STACK_NAME',
    tier VARCHAR(50) NOT NULL UNIQUE COMMENT 'Tier identifier: web, app, or db',
    hostname VARCHAR(255) COMMENT 'System hostname of the machine running this tier',
    ip_address VARCHAR(45) COMMENT 'IP address of the machine running this tier',
    port INT COMMENT 'Primary listening port for this tier',
    last_updated DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP
) ENGINE=InnoDB;

-- Seed app_info with placeholder rows for each tier.
-- The deploy scripts and application code update these with real values.
-- INSERT IGNORE prevents duplicates on re-run (tier column is UNIQUE).
INSERT IGNORE INTO app_info (stack_name, tier, hostname, ip_address, port) VALUES
    ('unconfigured', 'web', 'unknown', '0.0.0.0', 443),
    ('unconfigured', 'app', 'unknown', '0.0.0.0', 8443),
    ('unconfigured', 'db',  'unknown', '0.0.0.0', 3306);
