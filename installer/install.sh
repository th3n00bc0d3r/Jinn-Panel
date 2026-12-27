#!/bin/bash
# JinnPanel installer - AlmaLinux 10 (x86_64)
#
# Installs the full stack this panel manages (FrankenPHP, MariaDB, Stalwart
# Mail, SFTPGo, Knot DNS), deploys JinnPanel itself, and starts the
# background config worker. Fully non-interactive - every value is either
# auto-detected or randomly generated. Once this finishes, visit
# https://panel.<hostname>/setup in a browser to create the real admin
# account and go live; that's the one step that's deliberately NOT done by
# this script (a fixed admin password baked into an installer is exactly
# what this avoids).
#
# Usage:
#   sudo ./install.sh
#   sudo JINNPANEL_HOSTNAME=panel.example.com ./install.sh   # override auto-detected hostname
#   sudo JINNPANEL_XFS_QUOTA=1 ./install.sh                  # hard per-account disk quotas (after a reboot)
#
# Safe to re-run: package installs are idempotent (dnf skips what's already
# there), and file writes overwrite cleanly. Re-running does NOT rotate
# already-generated secrets for services that keep state (MariaDB, Stalwart,
# SFTPGo) - only genuinely fresh installs get fresh secrets for those.

set -euo pipefail

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_SRC="$(cd "$SCRIPT_DIR/../app" && pwd)"
APP_ROOT=/var/www/hostpanel
STATE_DIR=/root/.jinnpanel
LOG_FILE=/var/log/jinnpanel-install.log

mkdir -p "$STATE_DIR"
: > "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

log()  { printf '\n\033[1;36m==> %s\033[0m\n' "$1"; }
ok()   { printf '\033[1;32m    OK: %s\033[0m\n' "$1"; }
warn() { printf '\033[1;33m    WARN: %s\033[0m\n' "$1"; }

trap 'echo; echo "Install failed at line $LINENO. Full log: $LOG_FILE"; exit 1' ERR

if [ "$(id -u)" -ne 0 ]; then
    echo "Run this as root (sudo ./install.sh)." >&2
    exit 1
fi

if ! grep -qi 'AlmaLinux' /etc/os-release 2>/dev/null; then
    warn "This isn't detected as AlmaLinux - continuing anyway, but this was only tested there."
fi

randpass() { python3 -c "import secrets,string; a=string.ascii_letters+string.digits; print(''.join(secrets.choice(a) for _ in range(24)))"; }

# ---------------------------------------------------------------------------
# 1. Hostname, DNS, base packages
# ---------------------------------------------------------------------------

log "Detecting server identity"

if [ -n "${JINNPANEL_HOSTNAME:-}" ]; then
    HOSTNAME_FQDN="$JINNPANEL_HOSTNAME"
else
    CURRENT=$(hostnamectl --static 2>/dev/null || true)
    if [ -n "$CURRENT" ] && [[ "$CURRENT" == *.* ]]; then
        HOSTNAME_FQDN="$CURRENT"
    else
        # Bounded read (head -c200 /dev/urandom) rather than piping the
        # unbounded device straight into a truncating `head` - with
        # `set -o pipefail`, an upstream producer cut off by a downstream
        # `head` can exit via SIGPIPE and abort the whole script.
        HOSTNAME_FQDN="jinnserver-$(head -c200 /dev/urandom | tr -dc a-z0-9 | head -c6).local"
    fi
fi
SERVER_IP=$(ip route get 1.1.1.1 2>/dev/null | awk '/src/ {for(i=1;i<=NF;i++) if ($i=="src") print $(i+1)}')
[ -z "$SERVER_IP" ] && SERVER_IP=$(hostname -I | awk '{print $1}')
# Public IPv6 (empty if none): zones get AAAA records next to the A records.
SERVER_IPV6=$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | awk '/src/ {for(i=1;i<=NF;i++) if ($i=="src") print $(i+1)}')
case "$SERVER_IPV6" in fe80:*|fd*|fc*|::1) SERVER_IPV6="" ;; esac
PANEL_HOSTNAME="panel.$HOSTNAME_FQDN"

ok "Hostname: $HOSTNAME_FQDN"
ok "IP: $SERVER_IP"
ok "Panel will be at: https://$PANEL_HOSTNAME"

hostnamectl set-hostname "$HOSTNAME_FQDN"
grep -q "$HOSTNAME_FQDN" /etc/hosts || sed -i "/127.0.0.1/ s/\$/ $HOSTNAME_FQDN/" /etc/hosts
grep -q "$SERVER_IP $HOSTNAME_FQDN" /etc/hosts || echo "$SERVER_IP $HOSTNAME_FQDN $PANEL_HOSTNAME" >> /etc/hosts

# Redundant DNS (router-provided + public fallback) via NetworkManager, not a
# hand-edited /etc/resolv.conf which won't survive a reconnect.
PRIMARY_CONN=$(nmcli -t -f NAME,DEVICE connection show --active | awk -F: 'NR==1{print $1; exit}')
if [ -n "$PRIMARY_CONN" ]; then
    ROUTER_DNS=$(ip route | awk '/default/ && !d {print $3; d=1}')  # reads all input: an early exit can SIGPIPE ip under pipefail
    nmcli connection modify "$PRIMARY_CONN" ipv4.dns "1.1.1.1 ${ROUTER_DNS:-8.8.8.8}" ipv4.ignore-auto-dns no || true
    nmcli connection up "$PRIMARY_CONN" || true
fi

log "Installing base packages"
dnf -y makecache
# rsync + gzip: used by WHM > cPanel Migration to unpack and copy site files.
# bind-utils: dig, used to verify the server's own DNS zone at the end.
dnf -y install tar gzip rsync unzip dnf-plugins-core epel-release curl firewalld bind-utils
# From EPEL (enabled just above): qrencode draws the QR code for two-factor
# setup; fail2ban bans addresses that keep failing SSH logins.
dnf -y install qrencode fail2ban fail2ban-firewalld
ok "Base packages installed"

# Hard disk quotas per hosting account (optional): XFS user quotas on the
# root filesystem need the rootflags=uquota boot option, i.e. a reboot.
# Once they're on, UsageService gives each account's Linux user its
# package's disk quota as a hard limit. Opt in with JINNPANEL_XFS_QUOTA=1.
if [ "${JINNPANEL_XFS_QUOTA:-0}" = 1 ] && [ "$(findmnt -no FSTYPE /)" = xfs ]; then
    if ! grep -qw 'rootflags=uquota' /proc/cmdline; then
        grubby --update-kernel=ALL --args=rootflags=uquota
        warn "XFS user quotas will be on after the next reboot (rootflags=uquota added to the boot options)."
    fi
fi

if ! systemctl is-active --quiet firewalld; then
    systemctl enable --now firewalld
fi

# SSH brute force: 5 failures in 10 minutes bans the address for an hour,
# repeat offenders (recidive) for a week. Addresses that must never be
# banned go in /etc/fail2ban/jail.d/zz-local.local (ignoreip), which this
# installer doesn't touch.
cat > /etc/fail2ban/jail.d/jinnpanel.local <<'F2B'
# Managed by JinnPanel's install.sh - local overrides go in zz-local.local.
[DEFAULT]
banaction = firewallcmd-rich-rules
banaction_allports = firewallcmd-allports
ignoreip = 127.0.0.1/8 ::1
backend = systemd

[sshd]
enabled = true
maxretry = 5
findtime = 10m
bantime = 1h

[recidive]
enabled = true
logpath = /var/log/fail2ban.log
backend = auto
bantime = 1w
findtime = 1d
F2B
# recidive reads fail2ban's own log, which doesn't exist before its first start.
touch /var/log/fail2ban.log
systemctl enable fail2ban >/dev/null 2>&1
systemctl restart fail2ban

# ---------------------------------------------------------------------------
# 2. MariaDB
# ---------------------------------------------------------------------------

log "Installing MariaDB"
dnf -y install mariadb-server
systemctl enable --now mariadb

if [ -f "$STATE_DIR/mariadb_root_pw" ]; then
    MARIADB_ROOT_PW=$(cat "$STATE_DIR/mariadb_root_pw")
elif mysql -u root -e 'SELECT 1' >/dev/null 2>&1; then
    # Passwordless root still works - genuinely first run. Secure it now.
    log "Securing MariaDB (first install)"
    MARIADB_ROOT_PW=$(randpass)
    mysql -u root <<SQL
ALTER USER 'root'@'localhost' IDENTIFIED VIA mysql_native_password USING PASSWORD('$MARIADB_ROOT_PW');
DELETE FROM mysql.global_priv WHERE User='';
DELETE FROM mysql.global_priv WHERE User='root' AND Host NOT IN ('localhost','127.0.0.1','::1');
DROP DATABASE IF EXISTS test;
FLUSH PRIVILEGES;
SQL
    echo "$MARIADB_ROOT_PW" > "$STATE_DIR/mariadb_root_pw"
else
    # Root already has a password this installer doesn't know (e.g. MariaDB
    # was set up by something other than this script). Can't guess it - ask
    # rather than fail with a cryptic "Access denied" from the SQL below.
    echo "MariaDB root already has a password this installer doesn't know about." >&2
    echo "Put it in $STATE_DIR/mariadb_root_pw (plain text, root-readable only) and re-run." >&2
    exit 1
fi

DB_APP_PASS=$(randpass)
DB_PROV_PASS=$(randpass)
mysql -u root -p"$MARIADB_ROOT_PW" <<SQL
CREATE DATABASE IF NOT EXISTS hostpanel CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;

CREATE USER IF NOT EXISTS 'hostpanel_app'@'localhost' IDENTIFIED BY '$DB_APP_PASS';
ALTER USER 'hostpanel_app'@'localhost' IDENTIFIED BY '$DB_APP_PASS';
GRANT ALL PRIVILEGES ON hostpanel.* TO 'hostpanel_app'@'localhost';

CREATE USER IF NOT EXISTS 'hostpanel_prov'@'localhost' IDENTIFIED BY '$DB_PROV_PASS';
ALTER USER 'hostpanel_prov'@'localhost' IDENTIFIED BY '$DB_PROV_PASS';
-- Everything a customer may be granted on their databases (MysqlService::PRIVILEGES),
-- plus CREATE USER; no SUPER/FILE/PROCESS/RELOAD.
GRANT CREATE, DROP, ALTER, INDEX, CREATE USER, SELECT, INSERT, UPDATE, DELETE, LOCK TABLES, REFERENCES,
      CREATE TEMPORARY TABLES, CREATE VIEW, SHOW VIEW, CREATE ROUTINE, ALTER ROUTINE, EXECUTE, EVENT, TRIGGER
    ON *.* TO 'hostpanel_prov'@'localhost' WITH GRANT OPTION;
SQL
ok "MariaDB ready (hostpanel_app + hostpanel_prov, least-privilege)"

# ---------------------------------------------------------------------------
# 3. FrankenPHP
# ---------------------------------------------------------------------------

log "Installing FrankenPHP"
curl -fsSL https://frankenphp.dev/install.sh -o /tmp/frankenphp-install.sh
sh /tmp/frankenphp-install.sh
dnf -y install php-zts-pdo php-zts-pdo_mysql php-zts-mysqlnd
# PHP-FPM runs the sites' PHP (one pool per hosting account, as its own
# Linux user); acl lets the web server read into account-owned folders.
dnf -y install php-zts-fpm acl
# Extensions customer sites expect on shared hosting (WordPress and most PHP
# apps need mysqli; gd/imagick/intl/zip are near-universal plugin requirements).
dnf -y install php-zts-mysqli php-zts-gd php-zts-imagick php-zts-intl php-zts-zip php-zts-bcmath \
    php-zts-gmp php-zts-soap php-zts-sqlite3 php-zts-pdo_sqlite php-zts-xsl php-zts-bz2 php-zts-gettext php-zts-ftp
# Everything here runs /usr/bin/php-zts: php-zts-cli's /usr/bin/php symlink
# is deleted on every package upgrade (the old package's postuninstall runs
# after the new one's postinstall), which silently stopped the worker, cron
# and mail sync. The symlink is kept only for people typing `php`.
[ -e /usr/bin/php ] || ln -s php-zts /usr/bin/php

groupadd -f webusers
usermod -aG webusers frankenphp

mkdir -p /var/lib/frankenphp/sites-enabled
chown frankenphp:frankenphp /var/lib/frankenphp/sites-enabled
semanage fcontext -a -t httpd_sys_rw_content_t '/var/lib/frankenphp/sites-enabled(/.*)?' 2>/dev/null || true
restorecon -R /var/lib/frankenphp/sites-enabled

grep -q 'sites-enabled' /etc/frankenphp/Caddyfile || echo 'import /var/lib/frankenphp/sites-enabled/*.caddyfile' >> /etc/frankenphp/Caddyfile
# Caddy's admin API on a Unix socket only frankenphp and root can open: on
# 127.0.0.1:2019 any local process - customer PHP included - could load a
# whole new server config. And no PHP for unknown names on port 80.
python3 - <<'PYEOF'
p = '/etc/frankenphp/Caddyfile'
s = open(p).read()
if 'admin unix//run/frankenphp/admin.sock' not in s:
    s = s.replace("{\n\tfrankenphp\n}", "{\n\tfrankenphp\n\tadmin unix//run/frankenphp/admin.sock\n}", 1)
s = s.replace("http:// {\n\troot /usr/share/frankenphp/\n\tencode zstd br gzip\n\n\tphp_server\n}",
              "# Any other name on port 80 (JinnPanel: nothing runs PHP here).\nhttp:// {\n\trespond \"Not found\" 404\n}")
open(p, 'w').write(s)
PYEOF
grep -q 'admin unix//run/frankenphp/admin.sock' /etc/frankenphp/Caddyfile || warn "Couldn't put Caddy's admin API on its socket - check the global options block of /etc/frankenphp/Caddyfile."
mkdir -p /etc/systemd/system/frankenphp.service.d
cat > /etc/systemd/system/frankenphp.service.d/jinnpanel.conf <<'UNIT'
# JinnPanel: Caddy's admin API is a Unix socket here (see the Caddyfile).
[Service]
RuntimeDirectory=frankenphp
RuntimeDirectoryMode=0750
RuntimeDirectoryPreserve=yes
ExecReload=
ExecReload=/usr/bin/frankenphp reload --config /etc/frankenphp/Caddyfile --address unix//run/frankenphp/admin.sock --force
UNIT
systemctl daemon-reload
install -d -o frankenphp -g frankenphp -m 0750 /run/frankenphp
# The web server's access log (one JSON line per request, every site):
# hourly bandwidth accounting per account (UsageService).
mkdir -p /var/log/jinnpanel-web /var/log/jinnpanel
chown frankenphp:frankenphp /var/log/jinnpanel-web; chmod 0750 /var/log/jinnpanel-web
chown root:root /var/log/jinnpanel; chmod 0750 /var/log/jinnpanel
# Not httpd_log_t: that only lets the web server append, and Caddy rolls the
# log by renaming it (roll_size). With the rename denied it stopped logging
# at 100 MiB - and bandwidth accounting silently counted nothing.
semanage fcontext -a -t httpd_sys_rw_content_t '/var/log/jinnpanel-web(/.*)?' 2>/dev/null \
    || semanage fcontext -m -t httpd_sys_rw_content_t '/var/log/jinnpanel-web(/.*)?' 2>/dev/null || true
restorecon -R /var/log/jinnpanel-web

# Sites' PHP: one PHP-FPM master per PHP version (jinnpanel-php-fpm@default
# here, @82 etc. for versions added in WHM), one pool per account, each
# running as that account's Linux user. Labelled like EL's own php-fpm so
# it runs as httpd_t (SELinux) and Caddy may talk to its sockets.
semanage fcontext -a -t httpd_exec_t '/usr/bin/php-fpm-zts' 2>/dev/null || semanage fcontext -m -t httpd_exec_t '/usr/bin/php-fpm-zts' 2>/dev/null || true
semanage fcontext -a -t httpd_exec_t '/opt/php-versions/[^/]+/php-fpm' 2>/dev/null || true
restorecon /usr/sbin/php-fpm-zts
systemctl disable --now php-fpm-zts >/dev/null 2>&1 || true
# Sites' static files: each account's own nginx (jinnpanel-static@<name>,
# as jp_<name>, config from the worker in /etc/jinnpanel/static/), with a
# per-domain response cache - Caddy (frankenphp) may only look files up,
# never read them, so a link in a site folder can't reach other accounts'
# files or the panel's secrets. nginx's own service stays off.
dnf -y install nginx
systemctl disable --now nginx >/dev/null 2>&1 || true
mkdir -p /etc/jinnpanel/static /run/jinnpanel-static /var/lib/jinnpanel-static-cache
chmod 0755 /run/jinnpanel-static; chmod 0711 /var/lib/jinnpanel-static-cache
semanage fcontext -a -t httpd_var_run_t '/run/jinnpanel-static(/.*)?' 2>/dev/null || true
semanage fcontext -a -t httpd_cache_t '/var/lib/jinnpanel-static-cache(/.*)?' 2>/dev/null || true
restorecon -R /run/jinnpanel-static /var/lib/jinnpanel-static-cache
echo 'd /run/jinnpanel-static 0755 root root -' > /etc/tmpfiles.d/jinnpanel-static.conf
cat > /etc/systemd/system/jinnpanel-static@.service <<'UNIT'
[Unit]
Description=JinnPanel static files of account %i (nginx as jp_%i)
After=network.target

[Service]
Type=forking
User=jp_%i
Group=jp_%i
PIDFile=/run/jinnpanel-static/%i/nginx.pid
ExecStartPre=+/usr/bin/install -d -o jp_%i -g frankenphp -m 0750 /run/jinnpanel-static/%i
ExecStartPre=+/usr/sbin/restorecon -R /run/jinnpanel-static/%i
ExecStartPre=/usr/sbin/nginx -t -q -c /etc/jinnpanel/static/%i.conf
ExecStart=/usr/sbin/nginx -c /etc/jinnpanel/static/%i.conf
ExecReload=/bin/kill -HUP $MAINPID
ExecStopPost=+/usr/bin/rm -f /run/jinnpanel-static/%i/static.sock /run/jinnpanel-static/%i/files.sock
UMask=0007
PrivateTmp=true
NoNewPrivileges=true
Restart=on-failure

[Install]
WantedBy=multi-user.target
UNIT

fpm_unit_was=$(sha256sum /etc/systemd/system/jinnpanel-php-fpm@.service 2>/dev/null || true)
cat > /etc/systemd/system/jinnpanel-php-fpm@.service <<'UNIT'
[Unit]
Description=JinnPanel PHP-FPM (%i) - the hosting accounts' PHP
After=network.target mariadb.service

[Service]
Type=simple
ExecStart=/usr/sbin/php-fpm-zts --nodaemonize --fpm-config /etc/jinnpanel/php-fpm/%i/php-fpm.conf -d opcache.validate_permission=1
ExecReload=/bin/kill -USR2 $MAINPID
RuntimeDirectory=jinnpanel-php/%i
RuntimeDirectoryMode=0755
RuntimeDirectoryPreserve=restart
PrivateTmp=true
UMask=0022
Restart=on-failure
RestartSec=2s
# The loopback ports of Node.js apps (NodeAppService): only each app's own
# unit may bind its port, so a site's PHP can't take over a stopped app's.
SocketBindDeny=ipv4:tcp:24000-24999
SocketBindDeny=ipv6:tcp:24000-24999

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
# Running pools only get a changed unit (e.g. the port rule) on a restart.
if [ "$fpm_unit_was" != "$(sha256sum /etc/systemd/system/jinnpanel-php-fpm@.service)" ]; then
    systemctl try-restart 'jinnpanel-php-fpm@*.service' 2>/dev/null || true
fi

# /var/www: one folder per site, each owned by its hosting account's Linux
# user (hostpanel-worker accountSync). frankenphp may create new site
# folders (migrations; the worker hands them over), and the sticky bit
# stops it from renaming or removing anyone else's.
mkdir -p /var/www
chown root:frankenphp /var/www
chmod 1775 /var/www
semanage fcontext -a -t httpd_sys_rw_content_t '/var/www(/.*)?' 2>/dev/null || true
restorecon -R /var/www

# JIT/OPcache need to mmap executable memory - denied by default.
setsebool -P httpd_execmem on
setsebool -P httpd_can_network_connect on
setsebool -P httpd_can_network_connect_db on

firewall-cmd --permanent --add-service=http --add-service=https >/dev/null
# HTTP/3 (QUIC): the https service only opens 443/tcp.
firewall-cmd --permanent --add-port=443/udp >/dev/null
# <domain>:2083 - each customer's own panel URL (<domain>/jpanel redirects
# there). The policy labels 2083 radsec_port_t; FrankenPHP runs as httpd_t.
# (udp too: Caddy also serves HTTP/3 there.)
firewall-cmd --permanent --add-port=2083/tcp --add-port=2083/udp >/dev/null
# The admin APIs (Stalwart 8080/8443, SFTPGo 8090) listen on 127.0.0.1 only
# and the panel reaches them there; close what older installs opened, and
# Cockpit (9090), which the OS opens by default.
firewall-cmd --permanent --remove-service=cockpit >/dev/null 2>&1 || true
firewall-cmd --permanent --remove-port=8080/tcp --remove-port=8090/tcp >/dev/null 2>&1 || true
firewall-cmd --reload >/dev/null
for proto in tcp udp; do
    semanage port -a -t http_port_t -p $proto 2083 2>/dev/null || semanage port -m -t http_port_t -p $proto 2083
done

systemctl enable --now frankenphp
ok "FrankenPHP running"

# ---------------------------------------------------------------------------
# 4. Stalwart Mail
# ---------------------------------------------------------------------------

# Stalwart takes a few seconds to open its listeners after a (re)start.
# Asking too early made curl -s below write no file at all, and the JSON
# parse of that missing file aborted the whole install on a fresh box.
wait_for_stalwart() {
    for _ in $(seq 1 60); do
        curl -s -o /dev/null http://127.0.0.1:8080/jmap/session && return 0
        sleep 1
    done
    warn "Stalwart's HTTP listener (127.0.0.1:8080) didn't come up within 60s."
}

log "Installing Stalwart Mail"
if [ ! -f /usr/local/bin/stalwart ]; then
    curl --proto '=https' --tlsv1.2 -sSf https://get.stalw.art/install.sh -o /tmp/stalwart-install.sh
    sh /tmp/stalwart-install.sh
fi
systemctl enable --now stalwart
wait_for_stalwart

if [ ! -f "$STATE_DIR/mail_admin_pass" ]; then
    log "Bootstrapping Stalwart (first install)"
    BOOTSTRAP_PW=$(journalctl -u stalwart -n 200 --no-pager | grep -A2 'bootstrap mode' | grep 'password:' | awk '{print $NF}' | tail -1)
    if [ -z "$BOOTSTRAP_PW" ]; then
        warn "Could not read the Stalwart bootstrap password from the journal - skipping bootstrap. Run it manually via the JMAP API (see docs/TROUBLESHOOTING.md)."
    else
        # Step 1: resolve the primary account id (separate call, plain
        # variable capture - nesting this inline in the payload below is
        # a quoting nightmare and not worth the fragility).
        curl -s -u "admin:$BOOTSTRAP_PW" http://127.0.0.1:8080/jmap/session -o /tmp/stalwart-session.json
        BOOTSTRAP_ACCOUNT_ID=$(python3 -c "
import json
d = json.load(open('/tmp/stalwart-session.json'))
print(list(d['primaryAccounts'].values())[0])
")

        # Step 2: build the request body as a real file via heredoc (only
        # plain \$VAR substitution, no nested command substitution inside
        # quotes) so there's nothing fragile to get wrong here.
        cat > /tmp/stalwart-bootstrap-payload.json <<EOF
{
  "using": ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"],
  "methodCalls": [
    ["x:Bootstrap/set", {
      "accountId": "$BOOTSTRAP_ACCOUNT_ID",
      "update": {
        "singleton": {
          "serverHostname": "$HOSTNAME_FQDN",
          "defaultDomain": "$HOSTNAME_FQDN",
          "requestTlsCertificate": false,
          "generateDkimKeys": true,
          "dataStore": { "@type": "RocksDb", "path": "/var/lib/stalwart/" },
          "blobStore": { "@type": "Default" },
          "searchStore": { "@type": "Default" },
          "inMemoryStore": { "@type": "Default" },
          "directory": { "@type": "Internal" },
          "tracer": { "@type": "Log", "path": "/var/log/stalwart/" },
          "dnsServer": { "@type": "Manual" }
        }
      }
    }, "0"]
  ]
}
EOF

        curl -s -u "admin:$BOOTSTRAP_PW" -H 'Content-Type: application/json' \
            -X POST --data @/tmp/stalwart-bootstrap-payload.json \
            http://127.0.0.1:8080/jmap/ -o /tmp/stalwart-bootstrap-response.json

        MAIL_ADMIN_PASS=$(python3 -c "
import json
d = json.load(open('/tmp/stalwart-bootstrap-response.json'))
print(d['methodResponses'][0][1]['updated']['singleton']['secret'])
" 2>/dev/null || echo "")

        if [ -n "$MAIL_ADMIN_PASS" ]; then
            echo "admin@$HOSTNAME_FQDN" > "$STATE_DIR/mail_admin_user"
            echo "$MAIL_ADMIN_PASS" > "$STATE_DIR/mail_admin_pass"
            systemctl restart stalwart
            wait_for_stalwart
        else
            warn "Stalwart bootstrap response didn't parse as expected - check /tmp/stalwart-bootstrap-response.json and finish setup manually (see docs/TROUBLESHOOTING.md)."
        fi
        rm -f /tmp/stalwart-session.json /tmp/stalwart-bootstrap-payload.json
    fi
fi
MAIL_ADMIN_USER=$(cat "$STATE_DIR/mail_admin_user" 2>/dev/null || echo "admin@$HOSTNAME_FQDN")
MAIL_ADMIN_PASS=$(cat "$STATE_DIR/mail_admin_pass" 2>/dev/null || echo "")

# Verify these actually authenticate before baking them into Config.php -
# better to fail loudly here than silently deploy an app that can't reach
# its mail server. This is what catches "Stalwart was already configured by
# something other than this script" (no bootstrap password to find, so
# nothing above could have set mail_admin_pass).
if ! curl -sf -u "$MAIL_ADMIN_USER:$MAIL_ADMIN_PASS" http://127.0.0.1:8080/jmap/session >/dev/null 2>&1; then
    echo "Could not verify Stalwart admin credentials ($MAIL_ADMIN_USER)." >&2
    echo "Put working ones in $STATE_DIR/mail_admin_user and $STATE_DIR/mail_admin_pass and re-run." >&2
    exit 1
fi

# Stalwart's default listeners include HTTPS on :443, which belongs to
# FrankenPHP (the panel and every hosted site). Whichever starts first wins,
# so a fresh install - or any reboot - could leave the panel crash-looping on
# "address already in use". Move any Stalwart listener bound to :443 to
# :8443. Its HTTP listeners (8080 - JMAP and the admin API - and 8443) are
# bound to 127.0.0.1: the panel talks to Stalwart over 127.0.0.1:8080 and
# Caddy proxies autoconfig/MTA-STS to it, so nothing needs them from outside.
# The listener object is found in Stalwart's schema rather than hardcoded,
# and this is a no-op once the binds are right.
STALWART_443_RESULT=$(MAIL_ADMIN_USER="$MAIL_ADMIN_USER" MAIL_ADMIN_PASS="$MAIL_ADMIN_PASS" python3 - 2>&1 <<'PY'
import base64, gzip, json, os, re, urllib.request

BASE = "http://127.0.0.1:8080"
AUTH = "Basic " + base64.b64encode((os.environ["MAIL_ADMIN_USER"] + ":" + os.environ["MAIL_ADMIN_PASS"]).encode()).decode()
USING = ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"]
BIND = re.compile(r"^(.*):(\d+)$")
LOCAL_ONLY = {"8080", "8443"}


def call(method, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(BASE + path, data=data, method=method,
                                 headers={"Authorization": AUTH, "Content-Type": "application/json",
                                          "Accept-Encoding": "identity"})
    with urllib.request.urlopen(req, timeout=20) as r:
        raw = r.read()
        # /api/schema can come back gzip-encoded regardless of Accept-Encoding.
        if r.headers.get("Content-Encoding", "").lower() == "gzip" or raw[:2] == b"\x1f\x8b":
            raw = gzip.decompress(raw)
        return json.loads(raw.decode() or "null")


def fix(v):
    """Rewrite ...:443 -> 127.0.0.1:8443 and ...:8080/8443 -> 127.0.0.1 in a
    bind value (string, list or set-as-map)."""
    if isinstance(v, str):
        m = BIND.match(v)
        if not m:
            return v, False
        port = "8443" if m.group(2) == "443" else m.group(2)
        if port not in LOCAL_ONLY:
            return v, False
        nv = "127.0.0.1:" + port
        return nv, nv != v
    if isinstance(v, list):
        out, changed = [], False
        for x in v:
            nx, c = fix(x)
            out.append(nx)
            changed |= c
        return out, changed
    if isinstance(v, dict):
        out, changed = {}, False
        for k, x in v.items():
            nk, ck = fix(k)
            nx, cx = fix(x)
            out[nk] = nx
            changed |= ck or cx
        return out, changed
    return v, False


schema = call("GET", "/api/schema")
names = sorted(n for n in (schema.get("schemas") or {}) if "listener" in n.lower())
if not names:
    print("SKIP no listener object in Stalwart's schema")
    raise SystemExit(0)
account = list(call("GET", "/jmap/session")["primaryAccounts"].values())[0]
moved = []
for obj in names:
    res = call("POST", "/jmap/", {"using": USING, "methodCalls": [[obj + "/get", {"accountId": account, "ids": None}, "0"]]})
    kind, body = res["methodResponses"][0][0], res["methodResponses"][0][1]
    if kind == "error":
        continue
    updates = {}
    for item in body.get("list", []):
        patch = {}
        for prop, val in item.items():
            if "bind" in prop.lower():
                nv, changed = fix(val)
                if changed:
                    patch[prop] = nv
        if patch:
            updates[item["id"]] = patch
            moved.append(str(item.get("name") or item["id"]))
    if updates:
        res = call("POST", "/jmap/", {"using": USING, "methodCalls": [[obj + "/set", {"accountId": account, "update": updates}, "0"]]})
        result = res["methodResponses"][0][1]
        if result.get("notUpdated"):
            print("FAIL " + json.dumps(result["notUpdated"]))
            raise SystemExit(1)
print(("MOVED " + " ".join(moved)) if moved else "OK")
PY
) || true
STALWART_443_LAST=$(printf '%s\n' "$STALWART_443_RESULT" | tail -n1)
case "$STALWART_443_LAST" in
    MOVED*)
        systemctl restart stalwart
        wait_for_stalwart
        systemctl reset-failed frankenphp 2>/dev/null || true
        systemctl restart frankenphp
        ok "Stalwart's HTTP listeners now on 127.0.0.1 only, none on :443 (${STALWART_443_LAST#MOVED })"
        ;;
    OK*)
        ok "Port 443 is free for the panel; Stalwart's HTTP listeners are on 127.0.0.1"
        ;;
    *)
        warn "Couldn't check Stalwart's listeners for :443 ($STALWART_443_LAST). If the panel doesn't load, move Stalwart's https listener to another port in its admin UI (Listeners)."
        ;;
esac

firewall-cmd --permanent --add-service=smtp >/dev/null
firewall-cmd --permanent --add-port=465/tcp --add-port=587/tcp --add-port=993/tcp --add-port=995/tcp --add-port=4190/tcp >/dev/null
firewall-cmd --reload >/dev/null
ok "Stalwart Mail running"

# ---------------------------------------------------------------------------
# 5. SFTPGo
# ---------------------------------------------------------------------------

log "Installing SFTPGo"
if [ ! -f /etc/yum.repos.d/sftpgo.repo ]; then
    ARCH=$(uname -m)
    curl -sS "https://oss.sftpgo.com/yum/${ARCH}/sftpgo.repo" -o /etc/yum.repos.d/sftpgo.repo
fi
dnf -y install sftpgo
# SFTP logins write as the hosting account's Linux user (SftpService sets
# uid/gid per login): SFTPGo needs to hand files over (CAP_CHOWN/FOWNER)
# and to write in account-owned folders (CAP_DAC_OVERRIDE) - file
# capabilities only, it still runs as sftpgo and keeps logins in their homes.
mkdir -p /etc/systemd/system/sftpgo.service.d
# The packaged binary carries a file capability (cap_net_bind_service),
# and executing a file with file capabilities clears the ambient set - so
# SFTPGo runs from a copy without any (re-copied on every install, i.e.
# after an SFTPGo upgrade re-run the installer).
install -d -m 0755 /usr/local/libexec/jinnpanel
if ! cmp -s /usr/bin/sftpgo /usr/local/libexec/jinnpanel/sftpgo; then
    install -m 0755 /usr/bin/sftpgo /usr/local/libexec/jinnpanel/sftpgo
    SFTPGO_BIN_CHANGED=1
fi
cat > /tmp/sftpgo-jinnpanel.conf <<'UNIT'
[Service]
ExecStart=
ExecStart=/usr/local/libexec/jinnpanel/sftpgo serve
AmbientCapabilities=CAP_NET_BIND_SERVICE CAP_CHOWN CAP_FOWNER CAP_DAC_OVERRIDE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE CAP_CHOWN CAP_FOWNER CAP_DAC_OVERRIDE
UNIT
SFTPGO_RESTART=${SFTPGO_BIN_CHANGED:-0}
if ! cmp -s /tmp/sftpgo-jinnpanel.conf /etc/systemd/system/sftpgo.service.d/jinnpanel.conf; then
    # install, not mv: a file moved from /tmp keeps its user_tmp_t label, which systemd refuses.
    install -m 0644 /tmp/sftpgo-jinnpanel.conf /etc/systemd/system/sftpgo.service.d/jinnpanel.conf
    restorecon /etc/systemd/system/sftpgo.service.d/jinnpanel.conf
    SFTPGO_RESTART=1
fi
rm -f /tmp/sftpgo-jinnpanel.conf
systemctl daemon-reload
mkdir -p /var/lib/jinnpanel/sftp
chmod 0755 /var/lib/jinnpanel/sftp

# Move the web admin/REST API off 8080 (Stalwart already owns that) and onto
# 127.0.0.1: SFTPGo can write as any account, so its API is close to root on
# files, and only the panel needs it.
SFTPGO_BIND=$(python3 - <<'PYEOF'
import json
p = '/etc/sftpgo/sftpgo.json'
d = json.load(open(p))
b = d['httpd']['bindings'][0]
if b.get('port') != 8090 or b.get('address') != '127.0.0.1':
    b['port'] = 8090
    b['address'] = '127.0.0.1'
    json.dump(d, open(p, 'w'), indent=2)
    print('changed')
PYEOF
)
[ "$SFTPGO_BIND" = changed ] && SFTPGO_RESTART=1

if [ -f "$STATE_DIR/sftpgo_admin_pass" ]; then
    SFTPGO_ADMIN_PASS=$(cat "$STATE_DIR/sftpgo_admin_pass")
else
    log "Bootstrapping SFTPGo (first install)"
    SFTPGO_ADMIN_PASS=$(randpass)
    cat > /tmp/sftpgo-admin-seed.json <<EOF
{"admins":[{"status":1,"username":"panelapi","password":"$SFTPGO_ADMIN_PASS","email":"admin@$HOSTNAME_FQDN","permissions":["*"]}],"version":15}
EOF
    systemctl stop sftpgo 2>/dev/null || true
    # NB: loaddata mode 1 ("new users added, existing not modified") means
    # this silently does nothing useful if a 'panelapi' admin already
    # exists from a prior install this script doesn't have state for - the
    # verification below catches that rather than writing a password to
    # state that doesn't actually work.
    sftpgo initprovider --config-dir /etc/sftpgo --loaddata-from /tmp/sftpgo-admin-seed.json
    rm -f /tmp/sftpgo-admin-seed.json
fi

systemctl enable --now sftpgo
[ "$SFTPGO_RESTART" = 1 ] && systemctl restart sftpgo
sleep 1

if ! curl -sf -u "panelapi:$SFTPGO_ADMIN_PASS" http://127.0.0.1:8090/api/v2/token >/dev/null 2>&1; then
    echo "Could not verify the SFTPGo 'panelapi' admin credentials." >&2
    echo "Put a working password in $STATE_DIR/sftpgo_admin_pass and re-run." >&2
    exit 1
fi
echo "$SFTPGO_ADMIN_PASS" > "$STATE_DIR/sftpgo_admin_pass"

firewall-cmd --permanent --add-port=2022/tcp >/dev/null
firewall-cmd --reload >/dev/null
ok "SFTPGo running"

# ---------------------------------------------------------------------------
# 6. Knot DNS
# ---------------------------------------------------------------------------

log "Installing Knot DNS"
dnf -y copr enable '@cznic/knot-dns-latest' || true
dnf -y install knot

sed -i 's/#    listen: \[ 127.0.0.1@53, ::1@53 \]/    listen: [ 0.0.0.0@53, ::@53 ]/' /etc/knot/knot.conf
grep -q '^    listen:' /etc/knot/knot.conf || warn "Could not find the expected commented listen line in knot.conf - check it manually, Knot may only be listening on localhost."
# The worker registers zones with knotc conf-set, which only changes Knot's
# memory; it also writes them to zones.conf so they survive a restart. Seed it
# from the zone files on disk (an upgrade from a version that didn't have it).
if [[ ! -f /etc/knot/zones.conf ]]; then
    {
        echo "# Hosted zones - written by the JinnPanel worker. Do not edit by hand."
        zone_files=(/var/lib/knot/*.zone)
        if [[ -e "${zone_files[0]}" ]]; then
            echo "zone:"
            for f in "${zone_files[@]}"; do
                d=$(basename "$f" .zone)
                echo "  - domain: \"$d\""
            done
        fi
    } > /etc/knot/zones.conf
fi
chown root:knot /etc/knot/zones.conf
chmod 0640 /etc/knot/zones.conf
restorecon /etc/knot/zones.conf 2>/dev/null || true
grep -q '^include: "zones.conf"' /etc/knot/knot.conf || printf '\ninclude: "zones.conf"\n' >> /etc/knot/knot.conf
knotc conf-check >/dev/null
systemctl enable --now knot
firewall-cmd --permanent --add-service=dns >/dev/null
firewall-cmd --reload >/dev/null
ok "Knot DNS running"

# ---------------------------------------------------------------------------
# 7. Deploy JinnPanel
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Object cache: Valkey on loopback (cPanel > Cache gives each account its
# own login, restricted to its key prefix; see CacheService)
# ---------------------------------------------------------------------------
log "Installing the object cache (Valkey)"
dnf -y install valkey >/dev/null
if [ ! -s "$STATE_DIR/valkey_admin_pass" ]; then
    python3 -c "import secrets; print(secrets.token_hex(24))" > "$STATE_DIR/valkey_admin_pass"
    chmod 600 "$STATE_DIR/valkey_admin_pass"
fi
VALKEY_ADMIN_PASS=$(cat "$STATE_DIR/valkey_admin_pass")
VALKEY_CONF=/etc/valkey/valkey.conf
VALKEY_ACL=/etc/valkey/users.acl
VALKEY_MB=$(( $(awk '/MemTotal/ {print $2}' /proc/meminfo) / 1024 / 20 ))
[ "$VALKEY_MB" -lt 128 ] && VALKEY_MB=128
[ "$VALKEY_MB" -gt 1024 ] && VALKEY_MB=1024
set_valkey() { # key value: replace or append a valkey.conf directive
    if grep -qE "^#? *$1 " "$VALKEY_CONF"; then sed -i -E "s|^#? *$1 .*|$1 $2|" "$VALKEY_CONF"; else echo "$1 $2" >> "$VALKEY_CONF"; fi
}
set_valkey bind "127.0.0.1 -::1"
set_valkey protected-mode yes
set_valkey port 6379
set_valkey maxmemory "${VALKEY_MB}mb"
set_valkey maxmemory-policy allkeys-lru
set_valkey aclfile "$VALKEY_ACL"
# Keep the account logins the panel created; (re)set the default and admin users.
touch "$VALKEY_ACL"
sed -i -E '/^user (default|jinnpanel) /d' "$VALKEY_ACL"
{ echo "user default off"; echo "user jinnpanel on >$VALKEY_ADMIN_PASS ~* &* +@all"; cat "$VALKEY_ACL"; } > "$VALKEY_ACL.new"
mv "$VALKEY_ACL.new" "$VALKEY_ACL"
chown valkey:valkey "$VALKEY_ACL"; chmod 0640 "$VALKEY_ACL"
restorecon "$VALKEY_ACL" 2>/dev/null || true
systemctl enable valkey >/dev/null 2>&1
systemctl restart valkey
ok "Valkey on 127.0.0.1:6379 (${VALKEY_MB} MB, LRU)"

log "Deploying JinnPanel application"
# The root worker stays paused until its new version is in place (below):
# the old one doesn't know the signed job format.
systemctl stop hostpanel-worker.timer 2>/dev/null || true
mkdir -p "$APP_ROOT"
cp -r "$APP_SRC"/. "$APP_ROOT"/

MAIL_ADMIN_USER_ESC=$(printf '%s' "$MAIL_ADMIN_USER" | sed 's/[&/\]/\\&/g')

# APP_KEY encrypts secrets stored by the panel (cPanel migration source
# credentials). Generated once and persisted: unlike the DB passwords above
# it must NOT change on re-run, or anything encrypted with it is lost.
if [ ! -s "$STATE_DIR/app_key" ]; then
    python3 -c "import secrets; print(secrets.token_hex(32))" > "$STATE_DIR/app_key"
    chmod 600 "$STATE_DIR/app_key"
fi
APP_KEY=$(cat "$STATE_DIR/app_key")

sed \
    -e "s/__APP_KEY__/$APP_KEY/" \
    -e "s/__DB_APP_PASS__/$DB_APP_PASS/" \
    -e "s/__DB_PROV_PASS__/$DB_PROV_PASS/" \
    -e "s/__MAIL_ADMIN_USER__/$MAIL_ADMIN_USER_ESC/" \
    -e "s/__MAIL_ADMIN_PASS__/$MAIL_ADMIN_PASS/" \
    -e "s/__SFTP_ADMIN_PASS__/$SFTPGO_ADMIN_PASS/" \
    -e "s/__VALKEY_ADMIN_PASS__/$VALKEY_ADMIN_PASS/" \
    -e "s/__SERVER_HOSTNAME__/$HOSTNAME_FQDN/" \
    -e "s/__SERVER_IP__/$SERVER_IP/" \
    -e "s/__SERVER_IPV6__/$SERVER_IPV6/" \
    "$APP_ROOT/src/Config.php.template" > "$APP_ROOT/src/Config.php"
rm -f "$APP_ROOT/src/Config.php.template"

mysql -u hostpanel_app -p"$DB_APP_PASS" hostpanel < "$APP_ROOT/migrations/schema.sql"

# /setup creates the first admin; until then it's open to anyone who finds
# the page, so it asks for this one-time token (printed in the summary).
SETUP_TOKEN=""
if [ "$(mysql -N -u hostpanel_app -p"$DB_APP_PASS" hostpanel -e "SELECT COUNT(*) FROM users WHERE role = 'admin'")" = "0" ]; then
    if [ ! -s "$STATE_DIR/setup_token" ]; then
        python3 -c "import secrets; print(secrets.token_urlsafe(24))" > "$STATE_DIR/setup_token"
        chmod 600 "$STATE_DIR/setup_token"
    fi
    SETUP_TOKEN=$(cat "$STATE_DIR/setup_token")
    SETUP_HASH=$(printf '%s' "$SETUP_TOKEN" | sha256sum | awk '{print $1}')
    mysql -u hostpanel_app -p"$DB_APP_PASS" hostpanel -e "REPLACE INTO panel_settings (setting_key, setting_value) VALUES ('setup_token_hash', '$SETUP_HASH')"
else
    rm -f "$STATE_DIR/setup_token"
fi

# The panel's code is root's: frankenphp (which also serves every site's
# static files) can read it but not change it, and the hosting accounts'
# PHP (other users entirely) can't even read it - Config.php holds every
# service's credentials. Only storage/ is the panel's to write.
chown -R root:frankenphp "$APP_ROOT"
find "$APP_ROOT" -type d -exec chmod 0750 {} +
find "$APP_ROOT" -type f -exec chmod 0640 {} +
chmod 0750 "$APP_ROOT"/worker/*.php
mkdir -p "$APP_ROOT/storage/logs" "$APP_ROOT/storage/config-queue"
chown -R frankenphp:frankenphp "$APP_ROOT/storage"
find "$APP_ROOT/storage" -type d -exec chmod 0770 {} +
find "$APP_ROOT/storage" -type f -exec chmod 0660 {} +
# What the root worker writes for the panel (job logs, log snapshots).
mkdir -p /var/lib/jinnpanel/worker
chown root:frankenphp /var/lib/jinnpanel/worker
chmod 0750 /var/lib/jinnpanel/worker
semanage fcontext -a -t httpd_sys_rw_content_t "$APP_ROOT(/.*)?" 2>/dev/null || true
restorecon -R "$APP_ROOT"

# Tailwind CLI (standalone, no Node needed) + build
if [ ! -f /usr/local/bin/tailwindcss ]; then
    curl -sL "https://github.com/tailwindlabs/tailwindcss/releases/download/v3.4.17/tailwindcss-linux-x64" -o /usr/local/bin/tailwindcss
    chmod +x /usr/local/bin/tailwindcss
fi
( cd "$APP_ROOT" && tailwindcss -i public/assets/css/input.css -o public/assets/css/app.css --minify )
chown root:frankenphp "$APP_ROOT/public/assets/css/app.css"; chmod 0640 "$APP_ROOT/public/assets/css/app.css"

# The pool agent: file work the panel does inside an account's own PHP pool
# (PoolClient). Root-owned; every account's pool may run it (open_basedir).
install -d -m 0755 /usr/local/lib/jinnpanel/pool
install -m 0644 "$APP_ROOT/runtime/pool-agent.php" "$APP_ROOT/src/Services/FileManagerService.php" \
    "$APP_ROOT/src/Services/ExposureService.php" "$APP_ROOT/src/Services/RoutesService.php" /usr/local/lib/jinnpanel/pool/
semanage fcontext -a -t httpd_sys_content_t '/usr/local/lib/jinnpanel(/.*)?' 2>/dev/null || true

# Node.js apps (cPanel > Node.js Apps, NodeAppService): Node.js 22 and 24
# side by side (/usr/bin/node-22, /usr/bin/node-24), a bin folder per major
# version with node/npm/npx (an app's PATH, so scripts' "node" is its own
# version), and the wrappers its units run as the account. Each app is a
# unit the worker writes (jinnpanel-node-<account>-<id>); its environment
# variables live in /etc/jinnpanel/node (root only).
dnf -y install nodejs nodejs-npm nodejs24 nodejs24-npm >/dev/null || warn "Could not install Node.js - Node.js apps won't be offered."
install -d -m 0755 /usr/local/lib/jinnpanel/node
for bin in /usr/bin/node-[0-9][0-9]; do
    [ -x "$bin" ] || continue
    v="${bin##*-}"
    [ -x "/usr/bin/npm-$v" ] || continue
    install -d -m 0755 "/usr/local/lib/jinnpanel/node/$v/bin"
    ln -sfn "$bin" "/usr/local/lib/jinnpanel/node/$v/bin/node"
    ln -sfn "/usr/bin/npm-$v" "/usr/local/lib/jinnpanel/node/$v/bin/npm"
    [ -x "/usr/bin/npx-$v" ] && ln -sfn "/usr/bin/npx-$v" "/usr/local/lib/jinnpanel/node/$v/bin/npx"
done
install -m 0755 "$APP_ROOT/runtime/node-run.sh" "$APP_ROOT/runtime/node-npm.sh" /usr/local/lib/jinnpanel/
install -d -m 0700 /etc/jinnpanel/node
# Started by systemd: plain programs (bin_t), not web content.
semanage fcontext -a -t bin_t '/usr/local/lib/jinnpanel/node(/.*)?' 2>/dev/null || true
semanage fcontext -a -t bin_t '/usr/local/lib/jinnpanel/node-(run|npm)\.sh' 2>/dev/null || true
restorecon -R /usr/local/lib/jinnpanel

# Per-site routing rules (cPanel > Domains > Routes): written by the root
# worker only - root-owned so sites, which run as frankenphp, can't edit them.
mkdir -p /var/lib/frankenphp/site-rules
chown -R root:root /var/lib/frankenphp/site-rules
chmod 0755 /var/lib/frankenphp/site-rules
find /var/lib/frankenphp/site-rules -type f -exec chmod 0644 {} +

# Per-site PHP settings: FrankenPHP ignores .user.ini, so a server-wide
# auto_prepend_file includes the site's generated settings file
# (PhpSettingsService) - one is_file() per request.
mkdir -p /var/lib/frankenphp/site-ini
chown frankenphp:frankenphp /var/lib/frankenphp/site-ini
chmod 0755 /var/lib/frankenphp/site-ini
find /var/lib/frankenphp/site-ini -type f -exec chmod 0644 {} +
install -o root -g root -m 0644 "$APP_ROOT/runtime/dispatch.php" /var/lib/frankenphp/site-ini/_dispatch.php
install -o root -g root -m 0644 "$APP_ROOT/runtime/pagecache.php" /var/lib/frankenphp/site-ini/_pagecache.php
# Page cache storage (cPanel > Cache): a folder per domain, written by that
# account's PHP (hostpanel-worker accountSync), cleared by the panel.
mkdir -p /var/lib/jinnpanel-pagecache
chown root:root /var/lib/jinnpanel-pagecache
chmod 0711 /var/lib/jinnpanel-pagecache
semanage fcontext -a -t httpd_sys_rw_content_t '/var/lib/jinnpanel-pagecache(/.*)?' 2>/dev/null || true
restorecon -R /var/lib/jinnpanel-pagecache
semanage fcontext -a -t httpd_sys_rw_content_t '/var/lib/frankenphp/site-ini(/.*)?' 2>/dev/null || true
restorecon -R /var/lib/frankenphp/site-ini
echo "auto_prepend_file = /var/lib/frankenphp/site-ini/_dispatch.php" > /etc/php-zts/conf.d/99-jinnpanel-site-ini.ini

# Real Let's Encrypt certificate once the panel hostname resolves here
# publicly (Caddy's automatic HTTPS, HTTP-01/TLS-ALPN on 80/443); until then
# Caddy's local CA, which browsers warn about. A re-run upgrades it.
PANEL_TLS_LINE="	tls internal"
if [ "$(dig +short A "$PANEL_HOSTNAME" @1.1.1.1 2>/dev/null | tail -n1)" = "$SERVER_IP" ]; then
    PANEL_TLS_LINE=""
fi
cat > "/etc/frankenphp/Caddyfile.d/panel.caddyfile" <<CADDY
# The panel app, also served at https://<every hosted domain>:2083 (the
# site files import this snippet; Caddyfile.d is imported before them).
(jinnpanel_app) {
	encode zstd br gzip
	redir /phpmyadmin /phpmyadmin/
	handle /phpmyadmin/* {
		reverse_proxy 127.0.0.1:8008
	}
	handle {
		root * $APP_ROOT/public
		try_files {path} /index.php
		php_server
	}
}

# The bare hostname: the MX and mail clients use it, so Caddy keeps a real
# certificate for it that MailDnsService hands to Stalwart.
https://$HOSTNAME_FQDN {
	redir https://$PANEL_HOSTNAME{uri}
}

https://$PANEL_HOSTNAME {
$PANEL_TLS_LINE
	import jinnpanel_app
}

# Never over plain HTTP: the login form and session cookie would travel in clear.
http://$PANEL_HOSTNAME {
	redir https://{host}{uri} 308
}
CADDY

frankenphp reload --config /etc/frankenphp/Caddyfile --force || systemctl restart frankenphp
# Per-site PHP settings files (and cPanel .user.ini imports) for every site.
runuser -u frankenphp -- /usr/bin/php-zts "$APP_ROOT/worker/php-settings-import.php" >/dev/null || warn "Writing per-site PHP settings failed."
ok "JinnPanel deployed to $APP_ROOT"

# ---------------------------------------------------------------------------
# 8. Background config worker (runs via systemd, not as a FrankenPHP child -
#    see docs/ARCHITECTURE.md for why that split exists)
# ---------------------------------------------------------------------------

log "Installing the background config worker"
cp "$APP_SRC/worker/hostpanel-worker.php" /usr/local/bin/hostpanel-worker.php
chmod 755 /usr/local/bin/hostpanel-worker.php

# Alt PHP versions (installed by the root worker, run by root's systemd): root's only.
mkdir -p /opt/php-versions
chown root:root /opt/php-versions
chmod 0755 /opt/php-versions

# Scratch space for WHM > cPanel Migration: backups are received/downloaded
# and unpacked here by the migration runner (frankenphp:webusers), and in
# push mode SFTPGo (also in webusers) writes incoming backups into it.
# import/ holds backups to restore without a source server (file mode,
# worker/migration-import.php); files there must be readable by frankenphp.
mkdir -p /var/lib/jinnpanel/migrations/import
chown root:frankenphp /var/lib/jinnpanel
chmod 0755 /var/lib/jinnpanel
chown frankenphp:webusers /var/lib/jinnpanel/migrations /var/lib/jinnpanel/migrations/import
chmod 2770 /var/lib/jinnpanel/migrations /var/lib/jinnpanel/migrations/import
semanage fcontext -a -t httpd_sys_rw_content_t '/var/lib/jinnpanel(/.*)?' 2>/dev/null || true
restorecon -R /var/lib/jinnpanel
chmod 755 "$APP_ROOT/worker/migration-runner.php" 2>/dev/null || true

# The migration runner is a PHP CLI script: make sure the CLI has what it needs.
php_cli_missing() {
    # Written to a file first: `php -m | grep -q` under pipefail can report
    # a false failure when grep exits early and php gets SIGPIPE.
    local mods missing=""
    mods=$(mktemp)
    /usr/bin/php-zts -m > "$mods" 2>/dev/null || true
    for ext in curl openssl pdo_mysql mbstring; do
        grep -qix "$ext" "$mods" || missing="$missing $ext"
    done
    rm -f "$mods"
    printf '%s' "$missing"
}
MISSING_EXT=$(php_cli_missing)
if [ -n "$MISSING_EXT" ]; then
    for ext in $MISSING_EXT; do dnf -y install "php-zts-$ext" >/dev/null 2>&1 || true; done
    MISSING_EXT=$(php_cli_missing)
fi
if [ -n "$MISSING_EXT" ]; then
    warn "PHP CLI is missing:$MISSING_EXT - WHM > cPanel Migration won't run until these extensions are installed for /usr/bin/php."
else
    ok "PHP CLI has everything the cPanel migration runner needs"
fi

cat > /etc/systemd/system/hostpanel-worker.service <<'UNIT'
[Unit]
Description=JinnPanel - apply queued config changes (DNS zones, PHP/MariaDB/SFTPGo settings, service restarts)

[Service]
Type=oneshot
ExecStart=/usr/bin/php-zts -d auto_prepend_file= /usr/local/bin/hostpanel-worker.php
UNIT

cat > /etc/systemd/system/hostpanel-worker.timer <<'UNIT'
[Unit]
Description=Run the JinnPanel config worker every 5 seconds

[Timer]
OnBootSec=5s
OnUnitActiveSec=5s
AccuracySec=1s

[Install]
WantedBy=timers.target
UNIT

systemctl daemon-reload

# Every hosting account: its Linux user (jp_<name>), its site folders handed
# to it, its PHP-FPM pool(s) - then the site configs pointing at those pools
# (rendered after the pools exist, so sites never point at a missing one).
log "Setting up the hosting accounts (Linux users, site folders, PHP-FPM pools)"
# (Each account's sites switch to its pool as soon as that pool is up.)
/usr/bin/php-zts -d auto_prepend_file= /usr/local/bin/hostpanel-worker.php sync-accounts | sed 's/^/    /' \
    || warn "SETTING UP SOME ACCOUNTS FAILED (above) - their sites may not work; fix and re-run the installer."
runuser -u frankenphp -- /usr/bin/php-zts "$APP_ROOT/worker/vhost-rebuild.php" > /tmp/jinnpanel-vhost-rebuild.log 2>&1 \
    || { grep FAILED /tmp/jinnpanel-vhost-rebuild.log | sed 's/^/    /'; warn "Rewriting some site configs failed (above)."; }
# VhostService reloads in the background; here, check and reload for real.
sleep 2
if runuser -u frankenphp -- frankenphp validate --config /etc/frankenphp/Caddyfile >/tmp/jinnpanel-validate.log 2>&1; then
    frankenphp reload --config /etc/frankenphp/Caddyfile --address unix//run/frankenphp/admin.sock --force >/dev/null 2>&1 \
        || warn "Reloading the web server failed - run: systemctl reload frankenphp"
else
    tail -n 5 /tmp/jinnpanel-validate.log | sed 's/^/    /'
    warn "THE WEB SERVER CONFIG IS INVALID (above) - the running config was kept; fix it and re-run the installer."
fi
runuser -u frankenphp -- /usr/bin/php-zts "$APP_ROOT/worker/sftp-sync.php" | sed 's/^/    /' || warn "Updating some SFTP logins failed (above)."

# At boot: measure usage and apply the hard disk quotas right away
# (otherwise the hourly run does it).
cat > /etc/systemd/system/jinnpanel-usage-boot.service <<'UNIT'
[Unit]
Description=JinnPanel - measure account usage and apply disk quotas at boot
After=mariadb.service stalwart.service

[Service]
Type=oneshot
ExecStart=/usr/bin/php-zts -d auto_prepend_file= /usr/local/bin/hostpanel-worker.php usage

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable jinnpanel-usage-boot.service >/dev/null 2>&1

systemctl enable --now hostpanel-worker.timer
ok "Background worker running (every 5s)"

# ---------------------------------------------------------------------------
# DNS: nameservers + this server's own zone
# ---------------------------------------------------------------------------
# Publishes the zone for the hostname's parent (server.example.com ->
# example.com) with ns1/ns2 glue, the hostname and panel.<hostname>, so the
# panel resolves as soon as the registrar's nameservers/glue point here -
# no hosts-file edits. Overrides: JINNPANEL_NS1_HOST / _NS1_IP / _NS2_HOST /
# _NS2_IP, JINNPANEL_DNS_ZONE. Later edits in WHM > DNS Zones are kept.

log "Publishing DNS for $HOSTNAME_FQDN"
# A second public IPv4 on the box, if there is one, is the natural home for ns2.
NS2_IP_DETECTED=$(ip -4 -o addr show scope global | awk '{split($4,a,"/"); print a[1]}' | grep -vxF "$SERVER_IP" | head -n1 || true)
DNS_LINE=$(cd "$APP_ROOT" && runuser -u frankenphp -- env \
    JINNPANEL_NS1_HOST="${JINNPANEL_NS1_HOST:-}" JINNPANEL_NS1_IP="${JINNPANEL_NS1_IP:-}" \
    JINNPANEL_NS2_HOST="${JINNPANEL_NS2_HOST:-}" JINNPANEL_NS2_IP="${JINNPANEL_NS2_IP:-}" \
    JINNPANEL_NS2_IP_DETECTED="$NS2_IP_DETECTED" JINNPANEL_DNS_ZONE="${JINNPANEL_DNS_ZONE:-}" \
    /usr/bin/php-zts worker/dns-bootstrap.php | tail -n1) || DNS_LINE=""
# "-" as the zone means the hostname has no public parent zone; a missing or
# malformed line means the bootstrap itself failed - keep the two apart.
DNS_BOOTSTRAP_FAILED=0
if [ "$(wc -w <<< "$DNS_LINE")" -ne 5 ]; then
    DNS_BOOTSTRAP_FAILED=1
    warn "DNS bootstrap failed - no server DNS zone was published. See $APP_ROOT/storage/logs/app.log and the output above, then re-run the installer."
    DNS_LINE="- - - - -"
fi
read -r DNS_ZONE NS1_HOST NS1_IP NS2_HOST NS2_IP <<< "$DNS_LINE"

PUBLIC_A=""
if [ "$DNS_ZONE" != "-" ]; then
    DNS_SOA=""
    for _ in $(seq 1 30); do
        DNS_SOA=$(dig +norec +short SOA "$DNS_ZONE" @127.0.0.1 2>/dev/null || true)
        [ -n "$DNS_SOA" ] && break
        sleep 1
    done
    if [ -n "$DNS_SOA" ]; then
        ok "Knot is serving $DNS_ZONE (ns1 $NS1_HOST $NS1_IP, ns2 $NS2_HOST $NS2_IP)"
    else
        warn "Knot isn't answering for $DNS_ZONE yet - see WHM > DNS Zones for the last publish result."
    fi
    PUBLIC_A=$(dig +short A "$PANEL_HOSTNAME" @1.1.1.1 2>/dev/null | tail -n1 || true)
elif [ "$DNS_BOOTSTRAP_FAILED" = 0 ]; then
    warn "$HOSTNAME_FQDN isn't a public hostname - no server DNS zone was published."
fi

# ---------------------------------------------------------------------------
# Webmail (Cypht) at https://mail.<domain>/
# ---------------------------------------------------------------------------
# Its own FrankenPHP instance as the "webmail" user on 127.0.0.1:8009: Cypht
# putenv()s its settings, which in the shared FrankenPHP process would leak
# into every customer site, and this keeps it away from site files too.
# The main Caddy proxies mail.<domain> to it (MailDnsService writes those).
log "Installing webmail (Cypht)"
CYPHT_VERSION="2.12.2"
CYPHT_SHA256="2461f0c692d4c89e7107a0e7f4c8978e8682cecd208f00f04e47daf2436d4057"
WEBMAIL_HOME=/opt/jinnpanel-webmail
WEBMAIL_DATA=/var/lib/jinnpanel-webmail
CYPHT_DIR="$WEBMAIL_HOME/cypht-$CYPHT_VERSION"
id webmail >/dev/null 2>&1 || useradd --system --home-dir "$WEBMAIL_DATA" --shell /sbin/nologin webmail
mkdir -p "$WEBMAIL_HOME" "$WEBMAIL_DATA"/{users,attachments,app_data,sessions,caddy}
if [ ! -f "$CYPHT_DIR/index.php" ]; then
    curl -sL -o /tmp/cypht.tar.gz "https://github.com/cypht-org/cypht/releases/download/v$CYPHT_VERSION/cypht.tar.gz"
    if [ "$(sha256sum /tmp/cypht.tar.gz | awk '{print $1}')" != "$CYPHT_SHA256" ]; then
        rm -f /tmp/cypht.tar.gz
        warn "Cypht $CYPHT_VERSION download doesn't match its checksum - not installing webmail."
        exit 1
    fi
    mkdir -p "$CYPHT_DIR" && tar -xzf /tmp/cypht.tar.gz -C "$CYPHT_DIR" && rm -f /tmp/cypht.tar.gz
fi
cat > "$CYPHT_DIR/.env" <<ENV
APP_NAME=Webmail
ENABLE_DEBUG=false
LOG_LEVEL=WARNING
SESSION_TYPE=PHP
AUTH_TYPE=IMAP
IMAP_AUTH_NAME=Mail
IMAP_AUTH_SERVER=$HOSTNAME_FQDN
IMAP_AUTH_PORT=993
IMAP_AUTH_TLS=true
IMAP_AUTH_SIEVE_CONF_HOST=
DEFAULT_SMTP_NAME=Mail
DEFAULT_SMTP_SERVER=$HOSTNAME_FQDN
DEFAULT_SMTP_PORT=465
DEFAULT_SMTP_TLS=true
USER_CONFIG_TYPE=file
USER_SETTINGS_DIR=$WEBMAIL_DATA/users
ATTACHMENT_DIR=$WEBMAIL_DATA/attachments
APP_DATA_DIR=$WEBMAIL_DATA/app_data
CYPHT_MODULES=core,contacts,local_contacts,imap,smtp,account,idle_timer,themes,profiles,inline_message,imap_folders,keyboard_shortcuts,tags,saved_searches,advanced_search,highlights,history
ENV
# Regenerates site/ for this path, with this install's own SITE_ID (the
# release ships the CI machine's).
( cd "$CYPHT_DIR" && php scripts/config_gen.php >/dev/null )
# "info" on mail.example.com logs in as info@example.com.
cat > "$WEBMAIL_HOME/prepend.php" <<'PHP'
<?php
// AUTH_TYPE is also a CGI variable, empty on every request: Cypht's
// env('AUTH_TYPE', 'DB') then falls back to database logins (there is no DB).
putenv('AUTH_TYPE=IMAP');
$_ENV['AUTH_TYPE'] = $_SERVER['AUTH_TYPE'] = 'IMAP';
if (($_SERVER['REQUEST_METHOD'] ?? '') === 'POST' && isset($_POST['username'], $_POST['password'])
    && is_string($_POST['username']) && $_POST['username'] !== '' && !str_contains($_POST['username'], '@')
    && preg_match('/^mail\.([a-z0-9.-]+)$/', strtolower((string) ($_SERVER['HTTP_HOST'] ?? '')), $m)) {
    $_POST['username'] = trim($_POST['username']) . '@' . $m[1];
}
PHP
ln -sfn "$CYPHT_DIR" "$WEBMAIL_HOME/current"
chown -R root:webmail "$WEBMAIL_HOME" && chmod -R g+rX,o-rwx "$WEBMAIL_HOME"
chown -R webmail:webmail "$WEBMAIL_DATA" && chmod 0700 "$WEBMAIL_DATA"
semanage fcontext -a -t httpd_sys_content_t "$WEBMAIL_HOME(/.*)?" 2>/dev/null || true
semanage fcontext -a -t httpd_sys_rw_content_t "$WEBMAIL_DATA(/.*)?" 2>/dev/null || true
restorecon -R "$WEBMAIL_HOME" "$WEBMAIL_DATA"
mkdir -p /etc/jinnpanel
cat > /etc/jinnpanel/webmail.caddyfile <<CADDY
{
	admin off
	auto_https off
	storage file_system $WEBMAIL_DATA/caddy
	frankenphp {
		php_ini session.save_path $WEBMAIL_DATA/sessions
		php_ini auto_prepend_file $WEBMAIL_HOME/prepend.php
		php_ini upload_max_filesize 25M
		php_ini post_max_size 26M
	}
}

http://:8009 {
	bind 127.0.0.1
	root * $WEBMAIL_HOME/current/site
	encode zstd br gzip
	php_server {
		env HTTPS on
	}
}
CADDY
cat > /etc/systemd/system/jinnpanel-webmail.service <<UNIT
[Unit]
Description=JinnPanel webmail (Cypht) on 127.0.0.1:8009
After=network.target

[Service]
User=webmail
Group=webmail
Environment=XDG_DATA_HOME=$WEBMAIL_DATA XDG_CONFIG_HOME=$WEBMAIL_DATA
ExecStart=/usr/bin/frankenphp run --config /etc/jinnpanel/webmail.caddyfile
Restart=on-failure
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$WEBMAIL_DATA

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable jinnpanel-webmail >/dev/null 2>&1
systemctl restart jinnpanel-webmail
ok "Webmail (Cypht $CYPHT_VERSION) on 127.0.0.1:8009"

# Customer cron jobs (cPanel > Cron Jobs), checked every minute.
cat > /etc/systemd/system/jinnpanel-cron.service <<UNIT
[Unit]
Description=JinnPanel - start the customer cron jobs due this minute

[Service]
Type=oneshot
# root: each PHP job runs as its own account's Linux user (CronService).
ExecStart=/usr/bin/php-zts -d auto_prepend_file= $APP_ROOT/worker/cron-run.php
# The jobs are detached children that may run past this oneshot: leave them be.
KillMode=process
# Customer scripts may not bind the Node.js apps' ports (NodeAppService).
SocketBindDeny=ipv4:tcp:24000-24999
SocketBindDeny=ipv6:tcp:24000-24999
UNIT
cat > /etc/systemd/system/jinnpanel-cron.timer <<'UNIT'
[Unit]
Description=JinnPanel customer cron jobs

[Timer]
OnCalendar=*-*-* *:*:00
AccuracySec=1s

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now jinnpanel-cron.timer >/dev/null 2>&1

# ---------------------------------------------------------------------------
# phpMyAdmin at /phpmyadmin/ (panel host and every <domain>:2083)
# ---------------------------------------------------------------------------
# Its own FrankenPHP instance as user "pma" on 127.0.0.1:8008, like webmail.
# Sign-on only: cPanel > MySQL Databases creates a temporary MySQL login for
# the account's databases and hands it over through a one-time token file
# (MysqlService::phpMyAdminUrl -> jp-signon.php).
log "Installing phpMyAdmin"
PMA_VERSION="5.2.3"
PMA_SHA256="12ba1c425fa4071abbd4e7668c9ebdeac0b0755a467a6d6d5026122bb47c102b"
PMA_HOME=/opt/jinnpanel-phpmyadmin
PMA_DATA=/var/lib/jinnpanel-pma
PMA_DIR="$PMA_HOME/phpMyAdmin-$PMA_VERSION"
id pma >/dev/null 2>&1 || useradd --system --home-dir "$PMA_DATA" --shell /sbin/nologin pma
mkdir -p "$PMA_HOME/web" "$PMA_DATA"/{tmp,sessions,tokens}
if [ ! -f "$PMA_DIR/index.php" ]; then
    curl -sL -o /tmp/pma.tar.gz "https://files.phpmyadmin.net/phpMyAdmin/$PMA_VERSION/phpMyAdmin-$PMA_VERSION-all-languages.tar.gz"
    if [ "$(sha256sum /tmp/pma.tar.gz | awk '{print $1}')" != "$PMA_SHA256" ]; then
        rm -f /tmp/pma.tar.gz
        warn "phpMyAdmin $PMA_VERSION download doesn't match its checksum - not installing it."
        exit 1
    fi
    mkdir -p "$PMA_DIR" && tar -xzf /tmp/pma.tar.gz -C "$PMA_DIR" --strip-components=1 && rm -f /tmp/pma.tar.gz
    rm -rf "$PMA_DIR/setup" "$PMA_DIR/test" "$PMA_DIR/examples"
fi
[ -s "$PMA_DATA/secret" ] || { head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' | head -c 32 > "$PMA_DATA/secret"; }
cat > "$PMA_DIR/config.inc.php" <<PHP
<?php
// Generated by JinnPanel's install.sh - edits are overwritten.
\$cfg['blowfish_secret'] = '$(cat "$PMA_DATA/secret")';
\$i = 1;
\$cfg['Servers'][\$i]['auth_type'] = 'signon';
\$cfg['Servers'][\$i]['SignonSession'] = 'JinnPanelPMA';
\$cfg['Servers'][\$i]['SignonCookieParams'] = ['lifetime' => 0, 'path' => '/phpmyadmin/', 'domain' => '', 'secure' => true, 'httponly' => true, 'samesite' => 'Lax'];
\$cfg['Servers'][\$i]['SignonURL'] = '/cpanel/databases';
\$cfg['Servers'][\$i]['LogoutURL'] = '/cpanel/databases';
\$cfg['Servers'][\$i]['host'] = 'localhost';
\$cfg['Servers'][\$i]['AllowRoot'] = false;
\$cfg['Servers'][\$i]['hide_db'] = '^(information_schema|performance_schema|mysql|sys)\$';
\$cfg['AllowArbitraryServer'] = false;
\$cfg['TempDir'] = '$PMA_DATA/tmp';
\$cfg['UploadDir'] = '';
\$cfg['SaveDir'] = '';
\$cfg['VersionCheck'] = false;
\$cfg['SendErrorReports'] = 'never';
\$cfg['PmaNoRelation_DisableWarning'] = true;
PHP
cat > "$PMA_DIR/jp-signon.php" <<'PHP'
<?php
// JinnPanel sign-on: a one-time token from cPanel > MySQL Databases.
declare(strict_types=1);
$token = (string) ($_GET['token'] ?? '');
if (!preg_match('/^[0-9a-f]{64}$/', $token)) {
    http_response_code(400);
    exit('Invalid link - open phpMyAdmin from cPanel > MySQL Databases.');
}
$file = '/var/lib/jinnpanel-pma/tokens/' . hash('sha256', $token) . '.json';
$data = is_file($file) ? json_decode((string) file_get_contents($file), true) : null;
@unlink($file);
if (!is_array($data) || ($data['expires'] ?? 0) < time() || !isset($data['user'], $data['password'])) {
    header('Location: /cpanel/databases');
    exit;
}
session_name('JinnPanelPMA');
session_set_cookie_params(['lifetime' => 0, 'path' => '/phpmyadmin/', 'secure' => true, 'httponly' => true, 'samesite' => 'Lax']);
session_start();
session_regenerate_id(true);
$_SESSION['PMA_single_signon_user'] = (string) $data['user'];
$_SESSION['PMA_single_signon_password'] = (string) $data['password'];
$_SESSION['PMA_single_signon_host'] = 'localhost';
session_write_close();
header('Referrer-Policy: no-referrer');
header('Location: /phpmyadmin/index.php');
PHP
ln -sfn "$PMA_DIR" "$PMA_HOME/web/phpmyadmin"
chown -R root:pma "$PMA_HOME" && chmod -R g+rX,o-rwx "$PMA_HOME"
chown -R pma:pma "$PMA_DATA/tmp" "$PMA_DATA/sessions"; chmod 0700 "$PMA_DATA/tmp" "$PMA_DATA/sessions"
# tokens/: written by the panel (frankenphp), read and deleted by phpMyAdmin.
chown frankenphp:pma "$PMA_DATA/tokens"; chmod 2770 "$PMA_DATA/tokens"
chown root:pma "$PMA_DATA" "$PMA_DATA/secret"; chmod 0751 "$PMA_DATA"; chmod 0640 "$PMA_DATA/secret"
semanage fcontext -a -t httpd_sys_content_t "$PMA_HOME(/.*)?" 2>/dev/null || true
semanage fcontext -a -t httpd_sys_rw_content_t "$PMA_DATA(/.*)?" 2>/dev/null || true
restorecon -R "$PMA_HOME" "$PMA_DATA"
cat > /etc/jinnpanel/phpmyadmin.caddyfile <<CADDY
{
	admin off
	auto_https off
	storage file_system $PMA_DATA/tmp/caddy
	frankenphp {
		php_ini session.save_path $PMA_DATA/sessions
		php_ini upload_max_filesize 256M
		php_ini post_max_size 260M
		php_ini memory_limit 512M
		php_ini max_execution_time 600
	}
}

http://:8008 {
	bind 127.0.0.1
	root * $PMA_HOME/web
	encode zstd br gzip
	php_server {
		env HTTPS on
	}
}
CADDY
cat > /etc/systemd/system/jinnpanel-phpmyadmin.service <<UNIT
[Unit]
Description=JinnPanel phpMyAdmin on 127.0.0.1:8008
After=network.target mariadb.service

[Service]
User=pma
Group=pma
Environment=XDG_DATA_HOME=$PMA_DATA/tmp XDG_CONFIG_HOME=$PMA_DATA/tmp
ExecStart=/usr/bin/frankenphp run --config /etc/jinnpanel/phpmyadmin.caddyfile
Restart=on-failure
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$PMA_DATA

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable jinnpanel-phpmyadmin >/dev/null 2>&1
systemctl restart jinnpanel-phpmyadmin
ok "phpMyAdmin $PMA_VERSION on 127.0.0.1:8008"

# PHP mail(): msmtp hands it to Stalwart on loopback, which relays only for
# this server's mail domains and DKIM-signs it (MailService::ensureMailPolicy).
dnf -y install msmtp >/dev/null
cat > /etc/msmtprc-jinnpanel <<MSMTP
# JinnPanel: PHP mail() -> Stalwart on 127.0.0.1:25 (see MailService::ensureMailPolicy).
defaults
syslog LOG_MAIL
account local
host 127.0.0.1
port 25
auth off
tls off
domain $HOSTNAME_FQDN
from nobody@$HOSTNAME_FQDN
account default : local
MSMTP
chmod 0644 /etc/msmtprc-jinnpanel
MAIL_INI='sendmail_path = "/usr/bin/msmtp -C /etc/msmtprc-jinnpanel --read-envelope-from -t -i"'
if [ "$(cat /etc/php-zts/conf.d/99-jinnpanel-mail.ini 2>/dev/null)" != "$MAIL_INI" ]; then
    echo "$MAIL_INI" > /etc/php-zts/conf.d/99-jinnpanel-mail.ini
    systemctl restart frankenphp   # PHP reads its ini files only at startup
fi

# Mail DNS (DKIM/SPF/DMARC/autoconfig), the autoconfig/MTA-STS site and
# Stalwart's certificate: now, and daily (DKIM keys rotate, certs renew).
log "Syncing mail DNS and the mail server certificate"
cat > /etc/systemd/system/jinnpanel-mail-dns.service <<UNIT
[Unit]
Description=JinnPanel - daily sync: mail DNS records, autoconfig site, mail TLS certificate, Let's Encrypt upgrades
After=stalwart.service frankenphp.service

[Service]
Type=oneshot
User=frankenphp
Group=frankenphp
ExecStart=/usr/bin/php-zts $APP_ROOT/worker/mail-dns-sync.php
ExecStart=/usr/bin/php-zts $APP_ROOT/worker/ssl-sync.php
UNIT
cat > /etc/systemd/system/jinnpanel-mail-dns.timer <<'UNIT'
[Unit]
Description=Hourly JinnPanel mail DNS / certificate sync

[Timer]
# Hourly so a new domain's mail.<domain> certificate reaches the mail server
# (and its mail settings switch to that name) soon after Caddy gets it.
OnBootSec=10min
OnUnitActiveSec=1h
RandomizedDelaySec=5min

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable jinnpanel-mail-dns.timer >/dev/null 2>&1
systemctl start jinnpanel-mail-dns.timer
MAIL_SYNC_OUT=$(runuser -u frankenphp -- /usr/bin/php-zts "$APP_ROOT/worker/mail-dns-sync.php" 2>&1) || warn "Mail DNS sync reported problems (below); the hourly timer retries."
echo "$MAIL_SYNC_OUT" | grep -v '^Deprecated' | sed 's/^/    /'
# Stalwart binds new listeners (587) only at startup.
if grep -q 'submission on 587: added' <<< "$MAIL_SYNC_OUT"; then
    systemctl restart stalwart
fi

# Upgrade guard: after any dnf transaction that touches the web stack, put
# the new binaries into service safely and check every site; plus an hourly
# health check. Problems: journal, /var/lib/jinnpanel/health.txt, SSH login
# banner. See docs/OPERATIONS.md "After a dnf upgrade".
log "Installing the upgrade guard and health check"
install -m 0755 "$SCRIPT_DIR/jinnpanel-after-upgrade.sh" /usr/local/sbin/jinnpanel-after-upgrade
cat > /etc/systemd/system/jinnpanel-after-upgrade.service <<'UNIT'
[Unit]
Description=JinnPanel - after a dnf upgrade of the web stack: restart onto the new binaries safely, then check every site
After=frankenphp.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/jinnpanel-after-upgrade repair
UNIT
cat > /etc/systemd/system/jinnpanel-healthcheck.service <<'UNIT'
[Unit]
Description=JinnPanel - health check: every site's home page, failed units, PHP CLI, access log
After=frankenphp.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/jinnpanel-after-upgrade check
UNIT
cat > /etc/systemd/system/jinnpanel-healthcheck.timer <<'UNIT'
[Unit]
Description=Hourly JinnPanel health check

[Timer]
OnBootSec=15min
OnUnitActiveSec=1h
RandomizedDelaySec=5min

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now jinnpanel-healthcheck.timer >/dev/null 2>&1
# --no-block: dnf finishes first; the guard runs in the background, in the journal.
dnf -y -q install python3-dnf-plugin-post-transaction-actions >/dev/null 2>&1 || warn "Could not install the dnf post-transaction-actions plugin - after a dnf upgrade, run jinnpanel-after-upgrade repair by hand."
mkdir -p /etc/dnf/plugins/post-transaction-actions.d
cat > /etc/dnf/plugins/post-transaction-actions.d/jinnpanel.action <<'ACTION'
# JinnPanel: after these packages change, restart onto them safely and check every site.
frankenphp:in:/usr/bin/systemctl start --no-block jinnpanel-after-upgrade.service
php-zts*:in:/usr/bin/systemctl start --no-block jinnpanel-after-upgrade.service
nginx*:in:/usr/bin/systemctl start --no-block jinnpanel-after-upgrade.service
ACTION
if /usr/local/sbin/jinnpanel-after-upgrade check > /tmp/jinnpanel-health.log 2>&1; then
    ok "Health check: every site answers"
else
    grep '^PROBLEM' /tmp/jinnpanel-health.log | sed 's/^/    /'
    warn "Health check found problems (above; also shown at SSH login)."
fi

if [ "$PUBLIC_A" = "$SERVER_IP" ]; then
    DNS_NOTE="    1. DNS is live: $PANEL_HOSTNAME already resolves to $SERVER_IP."
elif [ "$DNS_BOOTSTRAP_FAILED" = 1 ]; then
    DNS_NOTE="    1. DNS: publishing the server zone failed (see
       $APP_ROOT/storage/logs/app.log); fix it and re-run the installer.
       Until then, map \"$SERVER_IP  $PANEL_HOSTNAME\" in your local hosts
       file to reach the panel."
elif [ "$DNS_ZONE" != "-" ]; then
    DNS_NOTE="    1. DNS: this server now serves the zone $DNS_ZONE. For $PANEL_HOSTNAME
       to resolve publicly, set at the registrar of $DNS_ZONE:
           nameservers   $NS1_HOST, $NS2_HOST
           glue records  $NS1_HOST -> $NS1_IP
                         $NS2_HOST -> $NS2_IP
       Until that propagates, map \"$SERVER_IP  $PANEL_HOSTNAME\" in your
       local hosts file to reach the panel."
else
    DNS_NOTE="    1. On the machine you'll browse from, map this server's IP to its
       hostname - e.g. on Windows add to C:\\Windows\\System32\\drivers\\etc\\hosts:
           $SERVER_IP  $HOSTNAME_FQDN  $PANEL_HOSTNAME"
fi

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------

if [ -n "$SETUP_TOKEN" ]; then
    SETUP_NOTE="    2. Visit:  https://$PANEL_HOSTNAME/setup
       and create the real administrator account, with this one-time
       setup token (also in $STATE_DIR/setup_token):
           $SETUP_TOKEN"
else
    SETUP_NOTE="    2. Sign in at https://$PANEL_HOSTNAME/ (the administrator account exists)."
fi

{
    echo "MARIADB_ROOT_PASSWORD=$MARIADB_ROOT_PW"
    echo "HOSTPANEL_APP_DB_PASSWORD=$DB_APP_PASS"
    echo "HOSTPANEL_PROV_DB_PASSWORD=$DB_PROV_PASS"
    echo "STALWART_ADMIN=$MAIL_ADMIN_USER"
    echo "STALWART_ADMIN_PASSWORD=$MAIL_ADMIN_PASS"
    echo "SFTPGO_ADMIN=panelapi"
    echo "SFTPGO_ADMIN_PASSWORD=$SFTPGO_ADMIN_PASS"
} > "$STATE_DIR/credentials.env"
chmod 600 "$STATE_DIR/credentials.env"

log "Install complete"
cat <<SUMMARY

  JinnPanel is deployed and every service is running.

  Next steps:
$DNS_NOTE
$SETUP_NOTE

  Internal service credentials (DB, Stalwart, SFTPGo admin APIs - not
  needed day-to-day, only for direct troubleshooting) were generated
  randomly and saved to:
       $STATE_DIR/credentials.env   (root-only, chmod 600)

  Full docs: see docs/ in this package (ARCHITECTURE.md, FEATURES.md,
  TROUBLESHOOTING.md).

SUMMARY
