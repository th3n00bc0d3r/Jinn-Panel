-- Node.js applications (cPanel > Node.js Apps, NodeAppService). Also
-- appended to schema.sql; idempotent.
--
-- Each app runs as its account's Linux user in its own systemd unit
-- (jinnpanel-node-<username>-<id>, written by hostpanel-worker from these
-- rows), listening on 127.0.0.1:<port>; Caddy proxies the domain (or a path
-- on it) there while the app is enabled.
CREATE TABLE IF NOT EXISTS node_apps (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    domain_id INT NOT NULL COMMENT 'the site it is served on',
    url_path VARCHAR(100) NOT NULL DEFAULT '' COMMENT '"" = the whole site, else e.g. "/api"',
    app_root VARCHAR(255) NOT NULL COMMENT 'absolute folder inside /var/www/<domain>/',
    startup_file VARCHAR(255) NOT NULL DEFAULT 'app.js' COMMENT 'relative to app_root',
    node_version VARCHAR(8) NOT NULL DEFAULT '24' COMMENT 'major version: /usr/bin/node-<v>',
    app_mode ENUM('production','development') NOT NULL DEFAULT 'production',
    env_vars TEXT NULL COMMENT 'JSON name => value (NodeAppService::parseEnv)',
    port INT NOT NULL COMMENT 'loopback port, NodeAppService::PORT_MIN..PORT_MAX',
    enabled TINYINT(1) NOT NULL DEFAULT 1 COMMENT '1 = should run and receive the traffic',
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY uq_node_port (port),
    UNIQUE KEY uq_node_url (domain_id, url_path),
    KEY idx_node_user (user_id),
    CONSTRAINT fk_node_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE,
    CONSTRAINT fk_node_domain FOREIGN KEY (domain_id) REFERENCES domains(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

SET @na1_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'packages' AND COLUMN_NAME = 'max_node_apps') = 0,
    'ALTER TABLE packages ADD COLUMN max_node_apps INT NOT NULL DEFAULT 2 COMMENT ''Node.js apps; -1 = unlimited''',
    'SELECT 1'
);
PREPARE na1_stmt FROM @na1_sql;
EXECUTE na1_stmt;
DEALLOCATE PREPARE na1_stmt;

SET @na2_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'packages' AND COLUMN_NAME = 'node_memory_mb') = 0,
    'ALTER TABLE packages ADD COLUMN node_memory_mb INT NOT NULL DEFAULT 512 COMMENT ''memory per Node.js app (MemoryMax); -1 = no limit''',
    'SELECT 1'
);
PREPARE na2_stmt FROM @na2_sql;
EXECUTE na2_stmt;
DEALLOCATE PREPARE na2_stmt;
