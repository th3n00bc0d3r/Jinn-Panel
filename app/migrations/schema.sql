-- JinnPanel schema. Run against the `hostpanel` database.

CREATE TABLE IF NOT EXISTS packages (
    id INT AUTO_INCREMENT PRIMARY KEY,
    owner_id INT NULL COMMENT 'reseller id this package belongs to, NULL = global (admin-created)',
    name VARCHAR(64) NOT NULL,
    disk_quota_mb INT NOT NULL DEFAULT 1024,
    bandwidth_mb INT NOT NULL DEFAULT 10240,
    max_domains INT NOT NULL DEFAULT 1,
    max_databases INT NOT NULL DEFAULT 1,
    max_email_accounts INT NOT NULL DEFAULT 5,
    max_ftp_accounts INT NOT NULL DEFAULT 1,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS users (
    id INT AUTO_INCREMENT PRIMARY KEY,
    username VARCHAR(64) NOT NULL UNIQUE,
    email VARCHAR(190) NOT NULL UNIQUE,
    password_hash VARCHAR(255) NOT NULL,
    full_name VARCHAR(120) NULL,
    role ENUM('admin','reseller','user') NOT NULL DEFAULT 'user',
    parent_id INT NULL COMMENT 'the reseller who created this user; NULL for admin/reseller',
    package_id INT NULL,
    status ENUM('active','suspended') NOT NULL DEFAULT 'active',
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT fk_users_parent FOREIGN KEY (parent_id) REFERENCES users(id) ON DELETE SET NULL,
    CONSTRAINT fk_users_package FOREIGN KEY (package_id) REFERENCES packages(id) ON DELETE SET NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- packages <-> users is circular (packages.owner_id -> users.id, but
-- users.package_id -> packages.id), so this FK can only be added after both
-- tables exist. MariaDB has no `ADD CONSTRAINT IF NOT EXISTS`, so this is
-- the standard conditional-DDL workaround - needed for install.sh to be
-- safely re-runnable against a database that already has this constraint.
SET @fk_exists = (
    SELECT COUNT(*) FROM information_schema.TABLE_CONSTRAINTS
    WHERE CONSTRAINT_SCHEMA = DATABASE() AND TABLE_NAME = 'packages' AND CONSTRAINT_NAME = 'fk_packages_owner'
);
SET @add_fk_sql = IF(@fk_exists = 0,
    'ALTER TABLE packages ADD CONSTRAINT fk_packages_owner FOREIGN KEY (owner_id) REFERENCES users(id) ON DELETE CASCADE',
    'SELECT 1'
);
PREPARE add_fk_stmt FROM @add_fk_sql;
EXECUTE add_fk_stmt;
DEALLOCATE PREPARE add_fk_stmt;

CREATE TABLE IF NOT EXISTS domains (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    domain_name VARCHAR(190) NOT NULL UNIQUE,
    docroot VARCHAR(255) NOT NULL,
    mail_domain_id VARCHAR(64) NULL COMMENT 'Stalwart x:Domain object id, if mail was provisioned',
    dns_provisioned TINYINT(1) NOT NULL DEFAULT 0,
    php_version VARCHAR(10) NOT NULL DEFAULT 'default' COMMENT '"default" = the main FrankenPHP instance; else an installed alt version like "8.2"',
    php_port INT NULL COMMENT 'loopback port of the alt-version FrankenPHP instance, NULL when php_version=default',
    ssl_mode ENUM('self_signed','letsencrypt') NOT NULL DEFAULT 'self_signed',
    status ENUM('active','suspended') NOT NULL DEFAULT 'active',
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT fk_domains_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS php_versions (
    id INT AUTO_INCREMENT PRIMARY KEY,
    version VARCHAR(10) NOT NULL UNIQUE COMMENT 'e.g. 8.2, 8.3, 8.4',
    port INT NOT NULL UNIQUE COMMENT 'loopback port its dedicated FrankenPHP instance listens on',
    status ENUM('installing','active','failed','removing') NOT NULL DEFAULT 'installing',
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS db_instances (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    db_name VARCHAR(64) NOT NULL UNIQUE,
    db_user VARCHAR(64) NOT NULL COMMENT 'not unique: a migrated cPanel user may own several databases',
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    KEY idx_db_user (db_user),
    CONSTRAINT fk_dbinst_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS email_accounts (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    domain_id INT NOT NULL,
    local_part VARCHAR(64) NOT NULL,
    mail_account_id VARCHAR(64) NULL COMMENT 'Stalwart x:Account object id',
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY uniq_mailbox (domain_id, local_part),
    CONSTRAINT fk_email_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE,
    CONSTRAINT fk_email_domain FOREIGN KEY (domain_id) REFERENCES domains(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS ftp_accounts (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    domain_id INT NULL,
    username VARCHAR(64) NOT NULL UNIQUE,
    home_dir VARCHAR(255) NOT NULL,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT fk_ftp_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE,
    CONSTRAINT fk_ftp_domain FOREIGN KEY (domain_id) REFERENCES domains(id) ON DELETE SET NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS activity_log (
    id INT AUTO_INCREMENT PRIMARY KEY,
    actor_id INT NULL,
    action VARCHAR(64) NOT NULL,
    detail VARCHAR(255) NULL,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- ---------------------------------------------------------------------------
-- cPanel/WHM migrations (WHM > cPanel Migration)
-- ---------------------------------------------------------------------------

-- One row per "connect to a source server" run. secret_enc holds the
-- source API token/password, AES-256-GCM encrypted with Config::APP_KEY;
-- it's wiped as soon as nothing is left to retry and never kept longer
-- than 7 days after the migration finishes.
CREATE TABLE IF NOT EXISTS migrations (
    id INT AUTO_INCREMENT PRIMARY KEY,
    created_by INT NOT NULL,
    source_type ENUM('cpanel','reseller','root') NOT NULL,
    source_host VARCHAR(190) NOT NULL,
    source_port INT NOT NULL,
    source_user VARCHAR(64) NOT NULL,
    auth_type ENUM('token','password') NOT NULL DEFAULT 'token',
    secret_enc TEXT NULL,
    verify_tls TINYINT(1) NOT NULL DEFAULT 1,
    transfer_mode ENUM('pull','push','file') NOT NULL DEFAULT 'pull',
    options TEXT NULL COMMENT 'JSON - see MigrationService::defaultOptions()',
    status VARCHAR(32) NOT NULL DEFAULT 'draft' COMMENT 'draft|queued|running|completed|completed_with_errors|failed|cancelled',
    cancel_requested TINYINT(1) NOT NULL DEFAULT 0,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    started_at DATETIME NULL,
    heartbeat_at DATETIME NULL,
    finished_at DATETIME NULL,
    KEY idx_migrations_creator (created_by),
    CONSTRAINT fk_migrations_creator FOREIGN KEY (created_by) REFERENCES users(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- One row per source cPanel account offered by / selected in a migration.
CREATE TABLE IF NOT EXISTS migration_items (
    id INT AUTO_INCREMENT PRIMARY KEY,
    migration_id INT NOT NULL,
    source_username VARCHAR(64) NOT NULL,
    source_domain VARCHAR(190) NULL,
    source_owner VARCHAR(64) NULL COMMENT 'owning cPanel reseller (WHM sources)',
    source_plan VARCHAR(128) NULL,
    is_reseller TINYINT(1) NOT NULL DEFAULT 0,
    selected TINYINT(1) NOT NULL DEFAULT 0,
    status VARCHAR(32) NOT NULL DEFAULT 'pending' COMMENT 'pending|backing_up|transferring|restoring|completed|completed_with_errors|failed|cancelled',
    step VARCHAR(255) NULL,
    progress TINYINT UNSIGNED NOT NULL DEFAULT 0,
    report MEDIUMTEXT NULL COMMENT 'JSON - per-domain/database/mailbox results',
    error TEXT NULL,
    target_user_id INT NULL,
    started_at DATETIME NULL,
    finished_at DATETIME NULL,
    UNIQUE KEY uniq_migration_account (migration_id, source_username),
    CONSTRAINT fk_mitems_migration FOREIGN KEY (migration_id) REFERENCES migrations(id) ON DELETE CASCADE,
    CONSTRAINT fk_mitems_target FOREIGN KEY (target_user_id) REFERENCES users(id) ON DELETE SET NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- MySQL users an account owns beyond the one-per-database pairs in
-- db_instances. cPanel lets one user access several databases (and one
-- database have several users), so migrated accounts need both: deleting
-- the account drops these too.
CREATE TABLE IF NOT EXISTS db_user_accounts (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    db_user VARCHAR(64) NOT NULL,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY uniq_db_user_account (db_user),
    CONSTRAINT fk_dbuseracct_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Databases created before this change still have the old UNIQUE index on
-- db_instances.db_user; turn it into the plain idx_db_user index above.
-- Conditional-DDL again so re-running install.sh stays safe.
SET @dbuser_unique = (
    SELECT COUNT(*) FROM information_schema.STATISTICS
    WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'db_instances' AND INDEX_NAME = 'db_user' AND NON_UNIQUE = 0
);
SET @dbuser_sql = IF(@dbuser_unique > 0,
    'ALTER TABLE db_instances DROP INDEX db_user, ADD INDEX idx_db_user (db_user)',
    'SELECT 1'
);
PREPARE dbuser_stmt FROM @dbuser_sql;
EXECUTE dbuser_stmt;
DEALLOCATE PREPARE dbuser_stmt;

-- Seed data: default packages only. No admin account is seeded here on
-- purpose - the first visit to the panel shows a setup wizard (/setup)
-- that creates the real administrator account interactively. Baking a
-- fixed username/password into a script or repo is exactly the kind of
-- thing this is meant to avoid.
-- Only into an empty table (a fresh install): this file runs on every
-- install.sh, and packages has no unique key for ON DUPLICATE KEY to hit.
INSERT INTO packages (owner_id, name, disk_quota_mb, bandwidth_mb, max_domains, max_databases, max_email_accounts, max_ftp_accounts)
SELECT * FROM (
    SELECT NULL AS owner_id, 'Starter' AS name, 1024 AS disk, 10240 AS bw, 1 AS d, 1 AS db, 5 AS em, 1 AS ftp
    UNION ALL SELECT NULL, 'Business', 5120, 51200, 5, 5, 25, 3
    UNION ALL SELECT NULL, 'Reseller', 20480, 204800, 50, 50, 250, 10
) seed
WHERE NOT EXISTS (SELECT 1 FROM packages);

-- DNS zones and records live in the panel DB; Knot zone files are rendered
-- from these rows by DnsService and written by hostpanel-worker.php.
-- Also appended to schema.sql (CREATE ... IF NOT EXISTS), so install.sh
-- applies it on fresh installs and re-runs alike.

CREATE TABLE IF NOT EXISTS panel_settings (
    setting_key VARCHAR(100) NOT NULL PRIMARY KEY,
    setting_value TEXT NULL,
    updated_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

CREATE TABLE IF NOT EXISTS dns_zones (
    id INT AUTO_INCREMENT PRIMARY KEY,
    zone_name VARCHAR(190) NOT NULL UNIQUE COMMENT 'matches domains.domain_name for hosted domains',
    is_server_zone TINYINT(1) NOT NULL DEFAULT 0 COMMENT 'the zone holding ns1/ns2, the hostname and the panel',
    serial INT UNSIGNED NOT NULL DEFAULT 0,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

CREATE TABLE IF NOT EXISTS dns_records (
    id INT AUTO_INCREMENT PRIMARY KEY,
    zone_id INT NOT NULL,
    name VARCHAR(200) NOT NULL DEFAULT '@' COMMENT 'relative to the zone; @ = apex',
    type VARCHAR(10) NOT NULL,
    ttl INT UNSIGNED NOT NULL DEFAULT 3600,
    priority SMALLINT UNSIGNED NULL COMMENT 'MX / SRV only',
    content VARCHAR(2048) NOT NULL,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    INDEX idx_dns_records_zone_name (zone_id, name),
    CONSTRAINT fk_dns_records_zone FOREIGN KEY (zone_id) REFERENCES dns_zones(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- These tables were first shipped without an explicit charset, so they took
-- the database default (utf8mb4_unicode_ci) while every other panel table is
-- utf8mb4_general_ci; joining dns_zones.zone_name to domains.domain_name then
-- failed with "Illegal mix of collations". Convert them on installs that
-- already created them. Conditional-DDL so re-running install.sh stays safe.
SET @coll_sql = IF(
    (SELECT TABLE_COLLATION FROM information_schema.TABLES
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'panel_settings') <> 'utf8mb4_general_ci',
    'ALTER TABLE panel_settings CONVERT TO CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci',
    'SELECT 1'
);
PREPARE coll_stmt FROM @coll_sql;
EXECUTE coll_stmt;
DEALLOCATE PREPARE coll_stmt;
SET @coll_sql = IF(
    (SELECT TABLE_COLLATION FROM information_schema.TABLES
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'dns_zones') <> 'utf8mb4_general_ci',
    'ALTER TABLE dns_zones CONVERT TO CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci',
    'SELECT 1'
);
PREPARE coll_stmt FROM @coll_sql;
EXECUTE coll_stmt;
DEALLOCATE PREPARE coll_stmt;
SET @coll_sql = IF(
    (SELECT TABLE_COLLATION FROM information_schema.TABLES
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'dns_records') <> 'utf8mb4_general_ci',
    'ALTER TABLE dns_records CONVERT TO CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci',
    'SELECT 1'
);
PREPARE coll_stmt FROM @coll_sql;
EXECUTE coll_stmt;
DEALLOCATE PREPARE coll_stmt;

-- `file` transfer mode: restore cPanel backups already on this server
-- (MIGRATION_DIR/import) instead of fetching them from a source server.
-- Also appended to schema.sql; conditional DDL so re-running install.sh stays safe.
SET @tm_sql = IF(
    (SELECT COLUMN_TYPE FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'migrations' AND COLUMN_NAME = 'transfer_mode') NOT LIKE '%''file''%',
    'ALTER TABLE migrations MODIFY transfer_mode ENUM(''pull'',''push'',''file'') NOT NULL DEFAULT ''pull''',
    'SELECT 1'
);
PREPARE tm_stmt FROM @tm_sql;
EXECUTE tm_stmt;
DEALLOCATE PREPARE tm_stmt;

-- "Restore mail" on a finished migration item: re-reads the account's backup
-- and creates only the mailboxes that are missing. A separate flag, not a
-- status, so the item stays completed and Cancel/Retry never treat the
-- account as a half-done restore (which they would roll back).
-- Also appended to schema.sql; conditional DDL so re-running install.sh stays safe.
SET @mr_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'migration_items' AND COLUMN_NAME = 'mail_restore') = 0,
    'ALTER TABLE migration_items ADD COLUMN mail_restore TINYINT(1) NOT NULL DEFAULT 0 AFTER selected',
    'SELECT 1'
);
PREPARE mr_stmt FROM @mr_sql;
EXECUTE mr_stmt;
DEALLOCATE PREPARE mr_stmt;

-- Records the panel keeps in sync by itself (tag = what manages them:
-- 'mail' = Stalwart's DKIM/SPF/DMARC/SRV/autoconfig set, 'ipv6' = AAAA
-- next to A records pointing at this server). NULL = the customer's own.
-- Also appended to schema.sql; conditional DDL so re-running install.sh stays safe.
SET @mg_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'dns_records' AND COLUMN_NAME = 'managed') = 0,
    'ALTER TABLE dns_records ADD COLUMN managed VARCHAR(16) NULL DEFAULT NULL',
    'SELECT 1'
);
PREPARE mg_stmt FROM @mg_sql;
EXECUTE mg_stmt;
DEALLOCATE PREPARE mg_stmt;

-- cPanel-style email forwarders and autoresponders, and each domain's
-- "default address" (catch-all). Also appended to schema.sql; idempotent.
CREATE TABLE IF NOT EXISTS email_forwarders (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    domain_id INT NOT NULL,
    local_part VARCHAR(64) NOT NULL,
    destinations TEXT NOT NULL COMMENT 'comma-separated addresses',
    mail_list_id VARCHAR(64) NULL COMMENT 'Stalwart mailing list when the address is not a mailbox; NULL = Sieve redirect in the mailbox',
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY uniq_forwarder (domain_id, local_part),
    CONSTRAINT fk_fwd_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE,
    CONSTRAINT fk_fwd_domain FOREIGN KEY (domain_id) REFERENCES domains(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

CREATE TABLE IF NOT EXISTS email_autoresponders (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    email_account_id INT NOT NULL,
    subject VARCHAR(255) NOT NULL,
    body TEXT NOT NULL,
    starts_on DATE NULL,
    ends_on DATE NULL,
    interval_days TINYINT UNSIGNED NOT NULL DEFAULT 1 COMMENT 'reply to the same sender at most once per N days',
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY uniq_autoresponder (email_account_id),
    CONSTRAINT fk_ar_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE,
    CONSTRAINT fk_ar_account FOREIGN KEY (email_account_id) REFERENCES email_accounts(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

SET @ca_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'domains' AND COLUMN_NAME = 'catch_all') = 0,
    'ALTER TABLE domains ADD COLUMN catch_all VARCHAR(190) NULL DEFAULT NULL COMMENT ''default address: NULL = reject unknown recipients''',
    'SELECT 1'
);
PREPARE ca_stmt FROM @ca_sql;
EXECUTE ca_stmt;
DEALLOCATE PREPARE ca_stmt;

-- Per-site PHP settings (PhpSettingsService), as JSON. Also appended to
-- schema.sql; conditional DDL so re-running install.sh stays safe.
SET @ps_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'domains' AND COLUMN_NAME = 'php_settings') = 0,
    'ALTER TABLE domains ADD COLUMN php_settings TEXT NULL DEFAULT NULL',
    'SELECT 1'
);
PREPARE ps_stmt FROM @ps_sql;
EXECUTE ps_stmt;
DEALLOCATE PREPARE ps_stmt;

-- WHM > cPanel Migration > From backup files > Fetch from S3: downloads of
-- backup archives into the import folder. The secret key is encrypted
-- (Crypto, like migrations.secret_enc) and dropped when the fetch ends.
-- Also appended to schema.sql; idempotent.
CREATE TABLE IF NOT EXISTS s3_fetches (
    id INT AUTO_INCREMENT PRIMARY KEY,
    created_by INT NOT NULL,
    endpoint VARCHAR(255) NOT NULL,
    region VARCHAR(64) NOT NULL,
    bucket VARCHAR(255) NOT NULL,
    prefix VARCHAR(1024) NOT NULL DEFAULT '',
    access_key VARCHAR(255) NOT NULL,
    secret_enc TEXT NULL,
    status VARCHAR(16) NOT NULL DEFAULT 'queued' COMMENT 'queued|running|done|failed',
    progress VARCHAR(255) NULL,
    log TEXT NULL,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    finished_at DATETIME NULL,
    CONSTRAINT fk_s3_user FOREIGN KEY (created_by) REFERENCES users(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- Routes translated from .htaccess that need a human look (something
-- couldn't be translated faithfully). Also appended to schema.sql; idempotent.
SET @rr_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'domains' AND COLUMN_NAME = 'routes_review') = 0,
    'ALTER TABLE domains ADD COLUMN routes_review TINYINT(1) NOT NULL DEFAULT 0',
    'SELECT 1'
);
PREPARE rr_stmt FROM @rr_sql;
EXECUTE rr_stmt;
DEALLOCATE PREPARE rr_stmt;

-- Aliases (cPanel "parked domains"): extra names served by a domain's site.
-- Also appended to schema.sql; idempotent.
CREATE TABLE IF NOT EXISTS domain_aliases (
    id INT AUTO_INCREMENT PRIMARY KEY,
    domain_id INT NOT NULL,
    alias_name VARCHAR(190) NOT NULL UNIQUE,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT fk_alias_domain FOREIGN KEY (domain_id) REFERENCES domains(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- cPanel > Cron Jobs: scheduled PHP scripts (inside the account's sites) and
-- URL fetches, run by cron-run.php (systemd timer, every minute) as the web
-- user. No free-form shell commands. Also appended to schema.sql; idempotent.
CREATE TABLE IF NOT EXISTS cron_jobs (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    domain_id INT NULL,
    schedule VARCHAR(100) NOT NULL,
    kind VARCHAR(8) NOT NULL COMMENT 'php|url',
    target VARCHAR(1024) NOT NULL COMMENT 'php: absolute script path inside the site; url: http(s) URL',
    args VARCHAR(255) NOT NULL DEFAULT '',
    enabled TINYINT(1) NOT NULL DEFAULT 1,
    last_run_at DATETIME NULL,
    last_status INT NULL COMMENT 'exit code (php) or HTTP status (url); -1 = timed out',
    last_output TEXT NULL,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT fk_cron_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE,
    CONSTRAINT fk_cron_domain FOREIGN KEY (domain_id) REFERENCES domains(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- cPanel > Cache: each account's object-cache (Valkey) password, encrypted,
-- and each domain's page cache TTL (NULL = off). Also appended to
-- schema.sql; conditional DDL so re-running install.sh stays safe.
SET @c1_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'users' AND COLUMN_NAME = 'cache_secret_enc') = 0,
    'ALTER TABLE users ADD COLUMN cache_secret_enc TEXT NULL DEFAULT NULL',
    'SELECT 1'
);
PREPARE c1_stmt FROM @c1_sql;
EXECUTE c1_stmt;
DEALLOCATE PREPARE c1_stmt;
SET @c2_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'domains' AND COLUMN_NAME = 'page_cache_ttl') = 0,
    'ALTER TABLE domains ADD COLUMN page_cache_ttl INT NULL DEFAULT NULL',
    'SELECT 1'
);
PREPARE c2_stmt FROM @c2_sql;
EXECUTE c2_stmt;
DEALLOCATE PREPARE c2_stmt;

-- One-time tokens that carry an admin/reseller login from a customer
-- domain's :2083 panel to the panel hostname (WHM only runs there; cookies
-- are per host). Single use, 60 s. Also appended to schema.sql; idempotent.
CREATE TABLE IF NOT EXISTS login_handoffs (
    token_hash CHAR(64) PRIMARY KEY,
    user_id INT NOT NULL,
    next_path VARCHAR(255) NOT NULL DEFAULT '/whm',
    expires_at DATETIME NOT NULL,
    CONSTRAINT fk_handoff_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- cPanel > MySQL Databases: users are their own objects (db_user_accounts is
-- the account's list of MySQL users; grants are read live from MariaDB),
-- remote access hosts per account, and phpMyAdmin's temporary logins.
-- Also appended to schema.sql; idempotent.
INSERT IGNORE INTO db_user_accounts (user_id, db_user)
    SELECT user_id, db_user FROM db_instances WHERE db_user IS NOT NULL AND db_user <> '';

CREATE TABLE IF NOT EXISTS mysql_remote_hosts (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    host VARCHAR(64) NOT NULL COMMENT 'IP, IPv4 CIDR or %',
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY uniq_remote_host (user_id, host),
    CONSTRAINT fk_remote_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

CREATE TABLE IF NOT EXISTS pma_logins (
    mysql_user VARCHAR(32) PRIMARY KEY,
    user_id INT NOT NULL,
    expires_at DATETIME NOT NULL,
    CONSTRAINT fk_pma_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- Security hardening: login throttling, two-factor (TOTP) logins, the audit
-- trail (activity_log gets who/where), panel-wide settings for the setup
-- token. Also appended to schema.sql; idempotent.
CREATE TABLE IF NOT EXISTS login_attempts (
    id INT AUTO_INCREMENT PRIMARY KEY,
    ip VARCHAR(45) NOT NULL,
    username VARCHAR(190) NOT NULL,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    KEY idx_attempt_ip (ip, created_at),
    KEY idx_attempt_user (username, created_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

SET @s1_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'users' AND COLUMN_NAME = 'totp_secret_enc') = 0,
    'ALTER TABLE users ADD COLUMN totp_secret_enc TEXT NULL DEFAULT NULL COMMENT ''TOTP secret (Crypto), NULL = two-factor off'', ADD COLUMN totp_last_step BIGINT NULL DEFAULT NULL COMMENT ''last accepted TOTP time step (no replays)''',
    'SELECT 1'
);
PREPARE s1_stmt FROM @s1_sql;
EXECUTE s1_stmt;
DEALLOCATE PREPARE s1_stmt;

SET @s2_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'activity_log' AND COLUMN_NAME = 'ip') = 0,
    'ALTER TABLE activity_log ADD COLUMN ip VARCHAR(45) NULL DEFAULT NULL, ADD COLUMN target_user_id INT NULL DEFAULT NULL, ADD KEY idx_activity_created (created_at), ADD KEY idx_activity_target (target_user_id), MODIFY detail VARCHAR(1000) NULL, CONVERT TO CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci',
    'SELECT 1'
);
PREPARE s2_stmt FROM @s2_sql;
EXECUTE s2_stmt;
DEALLOCATE PREPARE s2_stmt;

-- Role/ownership changes take effect on the next request: the session holds
-- this counter and is dropped when it no longer matches.
SET @s3_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'users' AND COLUMN_NAME = 'session_version') = 0,
    'ALTER TABLE users ADD COLUMN session_version INT NOT NULL DEFAULT 1',
    'SELECT 1'
);
PREPARE s3_stmt FROM @s3_sql;
EXECUTE s3_stmt;
DEALLOCATE PREPARE s3_stmt;

-- Per-account PHP (PHP-FPM pools as the account's own Linux user): whether
-- the account's PHP may run programs (exec, proc_open, ...). Off unless an
-- admin turns it on in WHM > Accounts. Also appended to schema.sql; idempotent.
SET @i1_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'users' AND COLUMN_NAME = 'php_exec') = 0,
    'ALTER TABLE users ADD COLUMN php_exec TINYINT(1) NOT NULL DEFAULT 0 COMMENT ''1 = the account''''s PHP may use exec(), proc_open() etc.''',
    'SELECT 1'
);
PREPARE i1_stmt FROM @i1_sql;
EXECUTE i1_stmt;
DEALLOCATE PREPARE i1_stmt;

-- Quotas that are enforced, not only counted: measured usage per account
-- (disk = site files + databases + mail; bandwidth per month, from the web
-- server's access log), reseller account limits, and backups.
-- Also appended to schema.sql; idempotent.
CREATE TABLE IF NOT EXISTS account_usage (
    user_id INT NOT NULL PRIMARY KEY,
    files_bytes BIGINT NOT NULL DEFAULT 0,
    db_bytes BIGINT NOT NULL DEFAULT 0,
    mail_bytes BIGINT NOT NULL DEFAULT 0,
    bw_month CHAR(7) NOT NULL DEFAULT '' COMMENT 'YYYY-MM the bandwidth counter is for',
    bw_bytes BIGINT NOT NULL DEFAULT 0,
    over_disk TINYINT(1) NOT NULL DEFAULT 0,
    over_bandwidth TINYINT(1) NOT NULL DEFAULT 0,
    updated_at DATETIME NULL,
    CONSTRAINT fk_usage_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

SET @u1_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'packages' AND COLUMN_NAME = 'max_accounts') = 0,
    'ALTER TABLE packages ADD COLUMN max_accounts INT NOT NULL DEFAULT 0 COMMENT ''resellers on this package: how many accounts they may create (0 = none)''',
    'SELECT 1'
);
PREPARE u1_stmt FROM @u1_sql;
EXECUTE u1_stmt;
DEALLOCATE PREPARE u1_stmt;
UPDATE packages SET max_accounts = 50 WHERE name = 'Reseller' AND owner_id IS NULL AND max_accounts = 0;

-- One row per backup: an account's sites, databases and mail, or (user_id
-- NULL, kind 'server') the panel database and server configuration.
CREATE TABLE IF NOT EXISTS backups (
    id INT AUTO_INCREMENT PRIMARY KEY,
    kind VARCHAR(8) NOT NULL DEFAULT 'account' COMMENT 'account|server',
    user_id INT NULL,
    username VARCHAR(64) NOT NULL DEFAULT '',
    status VARCHAR(16) NOT NULL DEFAULT 'queued' COMMENT 'queued|running|done|failed|restoring',
    path VARCHAR(255) NULL,
    size_bytes BIGINT NOT NULL DEFAULT 0,
    parts TEXT NULL COMMENT 'JSON: what is in it (files, databases, mailboxes)',
    remote VARCHAR(16) NULL COMMENT 'off-site copy: uploaded|failed|NULL',
    log TEXT NULL,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    finished_at DATETIME NULL,
    KEY idx_backup_user (user_id, created_at),
    CONSTRAINT fk_backup_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE SET NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- Static files are served by each account's own static server (nginx as the
-- account's user) with a response cache in front: per domain, how long a
-- static file stays in that cache (0 = cache off), and whether browsers are
-- told to cache static files. Also appended to schema.sql; idempotent.
SET @sc1_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'domains' AND COLUMN_NAME = 'static_cache_ttl') = 0,
    'ALTER TABLE domains ADD COLUMN static_cache_ttl INT NOT NULL DEFAULT 300 COMMENT ''seconds a static file stays in the server cache, 0 = off'', ADD COLUMN browser_cache TINYINT(1) NOT NULL DEFAULT 1 COMMENT ''1 = Cache-Control for static files''',
    'SELECT 1'
);
PREPARE sc1_stmt FROM @sc1_sql;
EXECUTE sc1_stmt;
DEALLOCATE PREPARE sc1_stmt;

-- "Self-signed only" chosen by the customer (or a migration): the daily
-- SslService::upgradeAll() leaves the domain self-signed even once its DNS
-- points here. Also appended to schema.sql; idempotent.
SET @sp1_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'domains' AND COLUMN_NAME = 'ssl_pinned') = 0,
    'ALTER TABLE domains ADD COLUMN ssl_pinned TINYINT(1) NOT NULL DEFAULT 0 COMMENT ''1 = self-signed on purpose, never switched to Let''''s Encrypt automatically''',
    'SELECT 1'
);
PREPARE sp1_stmt FROM @sp1_sql;
EXECUTE sp1_stmt;
DEALLOCATE PREPARE sp1_stmt;

-- Routes follow the site's .htaccess: the worker re-translates it when it
-- changes and applies the result (RoutesService::syncPlan). routes_sync NULL
-- = not decided yet: the first check turns it on only when the rules in use
-- are already what the translator makes of the .htaccess, so no live site
-- changes behaviour. Also appended to schema.sql; idempotent.
SET @rs1_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'domains' AND COLUMN_NAME = 'routes_sync') = 0,
    'ALTER TABLE domains ADD COLUMN routes_sync TINYINT(1) NULL DEFAULT NULL COMMENT ''1 = routes follow .htaccess, NULL = decided at the first check'', ADD COLUMN routes_sync_hash CHAR(64) NULL COMMENT ''the .htaccess files the last sync looked at'', ADD COLUMN routes_sync_note VARCHAR(500) NULL, ADD COLUMN routes_synced_at DATETIME NULL',
    'SELECT 1'
);
PREPARE rs1_stmt FROM @rs1_sql;
EXECUTE rs1_stmt;
DEALLOCATE PREPARE rs1_stmt;

-- Plan 1 (account management basics). Also appended to schema.sql; idempotent.
--
-- password_resets: single-use links sent by email - "forgot password" (1 hour)
-- and the welcome email's "set your password" link (3 days). Only a hash of
-- the token is stored.
CREATE TABLE IF NOT EXISTS password_resets (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    token_hash CHAR(64) NOT NULL,
    purpose ENUM('reset','welcome') NOT NULL DEFAULT 'reset',
    expires_at DATETIME NOT NULL,
    used_at DATETIME NULL,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY uq_reset_token (token_hash),
    KEY idx_reset_user (user_id),
    CONSTRAINT fk_reset_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- Two-factor recovery codes: ten one-time codes, shown once when two-factor
-- is turned on (or regenerated). Only hashes are stored.
CREATE TABLE IF NOT EXISTS recovery_codes (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    code_hash CHAR(64) NOT NULL,
    used_at DATETIME NULL,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    KEY idx_recovery_user (user_id),
    CONSTRAINT fk_recovery_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- SSH public keys of an SFTP login (one per line), mirrored to SFTPGo.
SET @pk1_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'ftp_accounts' AND COLUMN_NAME = 'public_keys') = 0,
    'ALTER TABLE ftp_accounts ADD COLUMN public_keys TEXT NULL DEFAULT NULL COMMENT ''SSH public keys, one per line (SFTPGo public_keys)''',
    'SELECT 1'
);
PREPARE pk1_stmt FROM @pk1_sql;
EXECUTE pk1_stmt;
DEALLOCATE PREPARE pk1_stmt;

-- Feature switches per package, and per account on top of its package
-- (Features.php). NULL = everything on, as before. Also appended to
-- schema.sql; idempotent.
SET @pf1_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'packages' AND COLUMN_NAME = 'features') = 0,
    'ALTER TABLE packages ADD COLUMN features TEXT NULL DEFAULT NULL COMMENT ''JSON feature => bool (Features::LIST); NULL = all on''',
    'SELECT 1'
);
PREPARE pf1_stmt FROM @pf1_sql;
EXECUTE pf1_stmt;
DEALLOCATE PREPARE pf1_stmt;

SET @pf2_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'users' AND COLUMN_NAME = 'feature_overrides') = 0,
    'ALTER TABLE users ADD COLUMN feature_overrides TEXT NULL DEFAULT NULL COMMENT ''JSON feature => bool, overriding the package for this account''',
    'SELECT 1'
);
PREPARE pf2_stmt FROM @pf2_sql;
EXECUTE pf2_stmt;
DEALLOCATE PREPARE pf2_stmt;

-- Plan 1 v3. Also appended to schema.sql; idempotent.
--
-- Package limits may be -1 = unlimited (Quota::UNLIMITED); no column change
-- needed. Quota emails to customers remember the last level they were told
-- about (0, 90 or 100 %), so each warning goes out once; bandwidth levels
-- start again every month.
SET @un1_sql = IF(
    (SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'account_usage' AND COLUMN_NAME = 'disk_notice') = 0,
    'ALTER TABLE account_usage ADD COLUMN disk_notice TINYINT NOT NULL DEFAULT 0 COMMENT ''last disk warning emailed: 0, 90 or 100 (%)'', ADD COLUMN bw_notice TINYINT NOT NULL DEFAULT 0 COMMENT ''last bandwidth warning emailed this month'', ADD COLUMN bw_notice_month CHAR(7) NOT NULL DEFAULT '''' COMMENT ''YYYY-MM bw_notice is for''',
    'SELECT 1'
);
PREPARE un1_stmt FROM @un1_sql;
EXECUTE un1_stmt;
DEALLOCATE PREPARE un1_stmt;

-- Plan 1 v3: statistics for the dashboards and the per-domain Stats tab.
-- Also appended to schema.sql; idempotent.
--
-- Written by the root worker (StatsCollector): the server every minute,
-- service checks every minute, the web access log every 5 minutes, account
-- disk use with the hourly usage run. Pruned nightly (StatsCollector::prune).
-- No IP addresses are stored: a visitor is a hash of the address and the
-- browser with a salt that changes every day and is then thrown away, so
-- visitors can be counted per day but not followed from one day to the next.

-- The server, one row per minute (kept 32 days).
CREATE TABLE IF NOT EXISTS stat_server (
    at DATETIME NOT NULL PRIMARY KEY COMMENT 'the minute',
    load1 DECIMAL(7,2) NOT NULL DEFAULT 0,
    cpu_pct DECIMAL(5,2) NULL COMMENT 'CPU busy since the previous sample, all cores',
    mem_used BIGINT NOT NULL DEFAULT 0,
    mem_total BIGINT NOT NULL DEFAULT 0,
    disk_used BIGINT NOT NULL DEFAULT 0,
    disk_total BIGINT NOT NULL DEFAULT 0,
    net_rx BIGINT NULL COMMENT 'bytes received since the previous sample',
    net_tx BIGINT NULL COMMENT 'bytes sent since the previous sample'
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- Whether each service answered, one row per service per minute (kept 32 days).
CREATE TABLE IF NOT EXISTS stat_service_checks (
    service VARCHAR(20) NOT NULL,
    at DATETIME NOT NULL,
    up TINYINT(1) NOT NULL,
    ms SMALLINT UNSIGNED NULL COMMENT 'time to connect',
    PRIMARY KEY (service, at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- Each hosting account per day (kept 400 days): disk at the last hourly
-- measure that day, and what its sites served that day.
CREATE TABLE IF NOT EXISTS stat_account_daily (
    user_id INT NOT NULL,
    day DATE NOT NULL,
    disk_bytes BIGINT NOT NULL DEFAULT 0 COMMENT 'files + databases + mail',
    files_bytes BIGINT NOT NULL DEFAULT 0,
    db_bytes BIGINT NOT NULL DEFAULT 0,
    mail_bytes BIGINT NOT NULL DEFAULT 0,
    bw_bytes BIGINT NOT NULL DEFAULT 0,
    requests INT UNSIGNED NOT NULL DEFAULT 0,
    PRIMARY KEY (user_id, day),
    CONSTRAINT fk_stat_account_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- Each domain per hour (kept 95 days). visitors = visitors first seen that
-- day during this hour, so the hours of a day add up to the day's visitors.
CREATE TABLE IF NOT EXISTS stat_domain_hourly (
    domain_id INT NOT NULL,
    hour DATETIME NOT NULL,
    requests INT UNSIGNED NOT NULL DEFAULT 0,
    bytes BIGINT NOT NULL DEFAULT 0,
    visitors INT UNSIGNED NOT NULL DEFAULT 0,
    pages INT UNSIGNED NOT NULL DEFAULT 0 COMMENT 'requests for pages, not files like images or scripts',
    s2xx INT UNSIGNED NOT NULL DEFAULT 0,
    s3xx INT UNSIGNED NOT NULL DEFAULT 0,
    s4xx INT UNSIGNED NOT NULL DEFAULT 0,
    s5xx INT UNSIGNED NOT NULL DEFAULT 0,
    time_ms BIGINT UNSIGNED NOT NULL DEFAULT 0 COMMENT 'summed response time of pages',
    slow INT UNSIGNED NOT NULL DEFAULT 0 COMMENT 'pages that took over a second',
    PRIMARY KEY (domain_id, hour),
    KEY idx_stat_domain_hour (hour),
    CONSTRAINT fk_stat_hourly_domain FOREIGN KEY (domain_id) REFERENCES domains(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- Top pages and referring sites per domain per day (kept 95 days; past
-- days keep their 50 biggest, the rest add up under "(other)").
CREATE TABLE IF NOT EXISTS stat_domain_top (
    domain_id INT NOT NULL,
    day DATE NOT NULL,
    kind ENUM('page','referrer') NOT NULL,
    value VARCHAR(190) NOT NULL,
    hits INT UNSIGNED NOT NULL DEFAULT 0,
    PRIMARY KEY (domain_id, day, kind, value),
    CONSTRAINT fk_stat_top_domain FOREIGN KEY (domain_id) REFERENCES domains(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;

-- Today's visitor hashes, only to count each visitor once a day (emptied
-- every night along with the salt that made them).
CREATE TABLE IF NOT EXISTS stat_visitors (
    domain_id INT NOT NULL,
    day DATE NOT NULL,
    hash BINARY(8) NOT NULL,
    PRIMARY KEY (domain_id, day, hash)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- Provisioning API: tokens for /json-api/* (WHM API 1 compatible subset).
-- Also appended to schema.sql; idempotent.
--
-- A token belongs to an administrator or reseller and acts with exactly that
-- account's rights (a reseller's token sees and creates only its own
-- accounts). Only the SHA-256 of the token is stored; the token itself is
-- shown once, when it is created.
CREATE TABLE IF NOT EXISTS api_tokens (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL COMMENT 'the admin/reseller the token acts as',
    name VARCHAR(64) NOT NULL,
    token_hash CHAR(64) NOT NULL COMMENT 'sha256 of the token',
    token_hint VARCHAR(8) NOT NULL COMMENT 'its first characters, to tell tokens apart',
    allowed_ips VARCHAR(500) NULL COMMENT 'comma-separated addresses; NULL = any',
    last_used_at DATETIME NULL,
    last_used_ip VARCHAR(45) NULL,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY uq_api_token_hash (token_hash),
    KEY idx_api_tokens_user (user_id),
    CONSTRAINT fk_api_tokens_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;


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
