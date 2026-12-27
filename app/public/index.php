<?php
declare(strict_types=1);

require __DIR__ . '/../src/bootstrap.php';

$router = new Router();

$router->get('/', function () {
    header('Location: ' . (Auth::check() ? (Auth::role() === 'user' ? '/cpanel' : '/whm') : '/login'));
    exit;
});

$router->get('/setup', ['SetupController', 'index']);
$router->post('/setup', ['SetupController', 'store']);

// Mail client autoconfig / Outlook autodiscover (reached via autoconfig./autodiscover.<domain>, no login).
$router->get('/mail/config-v1.1.xml', ['AutoconfigController', 'thunderbird']);
$router->get('/.well-known/autoconfig/mail/config-v1.1.xml', ['AutoconfigController', 'thunderbird']);
foreach (['/autodiscover/autodiscover.xml', '/Autodiscover/Autodiscover.xml'] as $autodiscoverPath) {
    $router->post($autodiscoverPath, ['AutoconfigController', 'outlook']);
    $router->get($autodiscoverPath, ['AutoconfigController', 'outlook']);
}

$router->get('/login', ['AuthController', 'showLogin']);
$router->get('/login/handoff', ['AuthController', 'handoff']);
$router->post('/login', ['AuthController', 'login']);
$router->get('/login/2fa', ['AuthController', 'showTwoFactor']);
$router->post('/login/2fa', ['AuthController', 'twoFactor']);
$router->post('/logout', ['AuthController', 'logout']);
$router->get('/login/forgot', ['AuthController', 'showForgot']);
$router->post('/login/forgot', ['AuthController', 'forgot']);
$router->get('/login/reset', ['AuthController', 'showReset']);
$router->post('/login/reset', ['AuthController', 'reset']);
// Back from "Log in as" (the session is the hosting account's until then).
$router->post('/impersonate/stop', ['AccountController', 'stopImpersonating']);

// Login security (password, two-factor) for every role.
foreach (['/whm/security', '/cpanel/security'] as $sec) {
    $router->get($sec, ['SecurityController', 'index']);
    $router->post("$sec/password", ['SecurityController', 'password']);
    $router->post("$sec/2fa/start", ['SecurityController', 'twoFactorStart']);
    $router->post("$sec/2fa/confirm", ['SecurityController', 'twoFactorConfirm']);
    $router->post("$sec/2fa/disable", ['SecurityController', 'twoFactorDisable']);
    $router->post("$sec/2fa/recovery", ['SecurityController', 'recoveryCodes']);
}

// Ctrl-K: accounts and domains by name (any signed-in user, scoped to what they may open)
$router->get('/search', ['SearchController', 'index']);

// Provisioning API (WHM API 1 compatible subset) and its tokens - docs/API.md.
$router->get('/json-api/{fn}', ['ApiController', 'handle']);
$router->post('/json-api/{fn}', ['ApiController', 'handle']);
$router->get('/whm/api-tokens', ['ApiController', 'tokens']);
$router->post('/whm/api-tokens', ['ApiController', 'tokenCreate']);
$router->post('/whm/api-tokens/{id}/delete', ['ApiController', 'tokenDelete']);

// WHM (admin + reseller)
$router->get('/whm', ['WhmDashboardController', 'index']);
$router->get('/whm/analytics', ['WhmDashboardController', 'analytics']);
$router->get('/whm/accounts', ['AccountController', 'index']);
$router->get('/whm/accounts/create', ['AccountController', 'create']);
$router->post('/whm/accounts', ['AccountController', 'store']);
$router->post('/whm/accounts/bulk', ['AccountController', 'bulk']);
$router->get('/whm/accounts/{id}', ['AccountController', 'show']);
$router->get('/whm/accounts/{id}/edit', ['AccountController', 'edit']);
$router->post('/whm/accounts/{id}', ['AccountController', 'update']);
$router->post('/whm/accounts/{id}/login-as', ['AccountController', 'loginAs']);
$router->post('/whm/accounts/{id}/package', ['AccountController', 'package']);
$router->post('/whm/accounts/{id}/features', ['AccountController', 'features']);
$router->post('/whm/accounts/{id}/suspend', ['AccountController', 'suspend']);
$router->post('/whm/accounts/{id}/unsuspend', ['AccountController', 'unsuspend']);
$router->post('/whm/accounts/{id}/delete', ['AccountController', 'destroy']);
$router->post('/whm/accounts/{id}/reset-2fa', ['SecurityController', 'resetTwoFactor']);
$router->post('/whm/accounts/{id}/php-exec', ['AccountController', 'phpExec']);
$router->get('/whm/activity', ['ActivityController', 'index']);
$router->get('/whm/alerts', ['AlertController', 'index']);
$router->get('/whm/ssl', ['SslController', 'index']);
$router->post('/whm/ssl/autossl', ['SslController', 'autossl']);
$router->post('/whm/ssl/{id}', ['SslController', 'update']);
$router->get('/whm/notifications', ['NotificationController', 'index']);
$router->post('/whm/notifications', ['NotificationController', 'save']);
$router->post('/whm/notifications/test', ['NotificationController', 'test']);
$router->get('/whm/backups', ['BackupController', 'whm']);
$router->post('/whm/backups/settings', ['BackupController', 'whmSettings']);
$router->post('/whm/backups/run', ['BackupController', 'whmRun']);
$router->post('/whm/backups/{id}/restore', ['BackupController', 'whmRestore']);
$router->get('/whm/backups/{id}/download', ['BackupController', 'whmDownload']);
$router->get('/whm/packages', ['PackageController', 'index']);
$router->get('/whm/packages/create', ['PackageController', 'create']);
$router->post('/whm/packages', ['PackageController', 'store']);
$router->get('/whm/packages/{id}', ['PackageController', 'show']);
$router->get('/whm/packages/{id}/edit', ['PackageController', 'edit']);
$router->post('/whm/packages/{id}/duplicate', ['PackageController', 'duplicate']);
$router->post('/whm/packages/{id}/move', ['PackageController', 'move']);
$router->post('/whm/packages/{id}', ['PackageController', 'update']);
$router->post('/whm/packages/{id}/delete', ['PackageController', 'destroy']);

// cPanel/WHM migrations (admin + reseller). /create must stay above /{id}.
$router->get('/whm/migrations', ['MigrationController', 'index']);
$router->get('/whm/migrations/create', ['MigrationController', 'create']);
$router->post('/whm/migrations/connect', ['MigrationController', 'connect']);
$router->post('/whm/migrations/from-files', ['MigrationController', 'fromFiles']);
$router->post('/whm/migrations/s3-fetch', ['MigrationController', 's3Fetch']);
$router->get('/whm/migrations/{id}', ['MigrationController', 'show']);
$router->get('/whm/migrations/{id}/select', ['MigrationController', 'select']);
$router->get('/whm/migrations/{id}/status', ['MigrationController', 'status']);
$router->post('/whm/migrations/{id}/start', ['MigrationController', 'start']);
$router->post('/whm/migrations/{id}/cancel', ['MigrationController', 'cancel']);
$router->post('/whm/migrations/{id}/retry', ['MigrationController', 'retry']);
$router->post('/whm/migrations/{id}/restore-mail', ['MigrationController', 'restoreMail']);
$router->post('/whm/migrations/{id}/delete', ['MigrationController', 'destroy']);
$router->post('/whm/migrations/{id}/discard-secret', ['MigrationController', 'discardSecret']);

// Server Config (admin only)
$router->get('/whm/server-config/mail', ['ServerConfigController', 'mailIndex']);
$router->get('/whm/server-config/mail/{object}', ['ServerConfigController', 'mailEdit']);
$router->post('/whm/server-config/mail/{object}', ['ServerConfigController', 'mailUpdate']);
$router->get('/whm/server-config/sftp', ['ServerConfigController', 'sftpIndex']);
$router->post('/whm/server-config/sftp', ['ServerConfigController', 'sftpUpdate']);
$router->get('/whm/server-config/php', ['ServerConfigController', 'phpIndex']);
$router->post('/whm/server-config/php', ['ServerConfigController', 'phpUpdate']);
$router->get('/whm/server-config/database', ['ServerConfigController', 'databaseIndex']);
$router->post('/whm/server-config/database', ['ServerConfigController', 'databaseUpdate']);
$router->get('/whm/server-config/tuning', ['ServerConfigController', 'tuningIndex']);
$router->post('/whm/server-config/tuning', ['ServerConfigController', 'tuningApply']);
$router->get('/whm/server-config/php-extensions', ['ServerConfigController', 'phpExtensions']);
$router->post('/whm/server-config/php-extensions', ['ServerConfigController', 'phpExtensionChange']);
$router->get('/whm/server-config/php-versions', ['PhpVersionController', 'index']);
$router->post('/whm/server-config/php-versions', ['PhpVersionController', 'install']);
$router->post('/whm/server-config/php-versions/{version}/remove', ['PhpVersionController', 'remove']);
$router->post('/whm/logs/pull', ['WhmDashboardController', 'pullLog']);

// DNS zones (admin only). Static paths before /{id}.
$router->get('/whm/dns', ['WhmDnsController', 'index']);
$router->post('/whm/dns/zones', ['WhmDnsController', 'storeZone']);
$router->post('/whm/dns/server-zone', ['WhmDnsController', 'ensureServerZone']);
$router->post('/whm/dns/nameservers', ['WhmDnsController', 'saveNameservers']);
$router->get('/whm/dns/{id}', ['WhmDnsController', 'show']);
$router->post('/whm/dns/{id}/records', ['WhmDnsController', 'addRecord']);
$router->post('/whm/dns/{id}/records/{record}/delete', ['WhmDnsController', 'deleteRecord']);
$router->post('/whm/dns/{id}/republish', ['WhmDnsController', 'republish']);
$router->post('/whm/dns/{id}/delete', ['WhmDnsController', 'destroyZone']);

// cPanel (end user)
$router->get('/cpanel', ['CpanelDashboardController', 'index']);
$router->get('/cpanel/nodejs', ['NodeAppController', 'index']);
$router->post('/cpanel/nodejs', ['NodeAppController', 'store']);
$router->get('/cpanel/nodejs/{id}', ['NodeAppController', 'show']);
$router->post('/cpanel/nodejs/{id}', ['NodeAppController', 'update']);
$router->post('/cpanel/nodejs/{id}/start', ['NodeAppController', 'start']);
$router->post('/cpanel/nodejs/{id}/stop', ['NodeAppController', 'stop']);
$router->post('/cpanel/nodejs/{id}/restart', ['NodeAppController', 'restart']);
$router->post('/cpanel/nodejs/{id}/npm', ['NodeAppController', 'npm']);
$router->post('/cpanel/nodejs/{id}/npm-run', ['NodeAppController', 'npmRun']);
$router->post('/cpanel/nodejs/{id}/delete', ['NodeAppController', 'destroy']);
$router->get('/cpanel/domains', ['DomainController', 'index']);
$router->get('/cpanel/domains/{id}', ['DomainController', 'show']);
$router->post('/cpanel/domains/{id}/docroot', ['DomainController', 'docroot']);
$router->post('/cpanel/domains/{id}/autossl', ['DomainController', 'autossl']);
$router->post('/cpanel/domains/{id}/clear-cache', ['DomainController', 'clearCache']);
$router->post('/cpanel/domains/{id}/php', ['DomainController', 'phpSettings']);
$router->post('/cpanel/domains/{id}/aliases', ['DomainController', 'aliasAdd']);
$router->post('/cpanel/domains/{id}/aliases/delete', ['DomainController', 'aliasRemove']);
$router->get('/cpanel/domains/{id}/routes', ['DomainController', 'routes']);
$router->get('/cpanel/domains/{id}/stats', ['DomainController', 'stats']);
$router->get('/cpanel/domains/{id}/exposed', ['DomainController', 'exposed']);
$router->post('/cpanel/domains/{id}/exposed', ['DomainController', 'makePrivate']);
$router->post('/cpanel/domains/{id}/routes', ['DomainController', 'routesSave']);
$router->post('/cpanel/domains', ['DomainController', 'store']);
$router->post('/cpanel/domains/{id}/delete', ['DomainController', 'destroy']);
$router->post('/cpanel/domains/{id}/settings', ['DomainController', 'updateSettings']);
$router->get('/cpanel/databases', ['DatabaseController', 'index']);
$router->post('/cpanel/databases', ['DatabaseController', 'store']);
$router->post('/cpanel/databases/{id}/delete', ['DatabaseController', 'destroy']);
$router->post('/cpanel/databases/users', ['DatabaseController', 'userStore']);
$router->post('/cpanel/databases/users/action', ['DatabaseController', 'userAction']);
$router->post('/cpanel/databases/remote', ['DatabaseController', 'remote']);
$router->post('/cpanel/databases/phpmyadmin', ['DatabaseController', 'phpmyadmin']);
$router->get('/cpanel/email', ['EmailController', 'index']);
$router->post('/cpanel/email', ['EmailController', 'store']);
$router->post('/cpanel/email/{id}/delete', ['EmailController', 'destroy']);
$router->post('/cpanel/email/{id}/password', ['EmailController', 'password']);
$router->post('/cpanel/email/{id}/autoresponder', ['EmailController', 'autoresponderSave']);
$router->post('/cpanel/email/{id}/autoresponder/delete', ['EmailController', 'autoresponderDestroy']);
$router->post('/cpanel/email-forwarders', ['EmailController', 'forwarderStore']);
$router->post('/cpanel/email-forwarders/{id}/delete', ['EmailController', 'forwarderDestroy']);
$router->post('/cpanel/email-default-address', ['EmailController', 'defaultAddress']);
$router->get('/cpanel/ftp', ['FtpController', 'index']);
$router->post('/cpanel/ftp', ['FtpController', 'store']);
$router->post('/cpanel/ftp/{id}/delete', ['FtpController', 'destroy']);
$router->post('/cpanel/ftp/{id}/keys', ['FtpController', 'keys']);
$router->get('/cpanel/dns', ['DnsController', 'index']);
$router->post('/cpanel/dns/{id}/reprovision', ['DnsController', 'reprovision']);
$router->post('/cpanel/dns/{id}/records', ['DnsController', 'addRecord']);
$router->post('/cpanel/dns/{id}/records/{record}', ['DnsController', 'updateRecord']);
$router->post('/cpanel/dns/{id}/records/{record}/delete', ['DnsController', 'deleteRecord']);
$router->get('/cpanel/cache', ['CacheController', 'index']);
$router->post('/cpanel/cache/object', ['CacheController', 'objectCache']);
$router->post('/cpanel/cache/domains/{id}', ['CacheController', 'pageCache']);
$router->post('/cpanel/cache/static/{id}', ['CacheController', 'staticCache']);
$router->get('/cpanel/cron', ['CronController', 'index']);
$router->post('/cpanel/cron', ['CronController', 'store']);
$router->post('/cpanel/cron/{id}/toggle', ['CronController', 'toggle']);
$router->post('/cpanel/cron/{id}/run', ['CronController', 'runNow']);
$router->post('/cpanel/cron/{id}/delete', ['CronController', 'destroy']);
$router->get('/cpanel/backups', ['BackupController', 'cpanel']);
$router->post('/cpanel/backups', ['BackupController', 'cpanelRun']);
$router->post('/cpanel/backups/{id}/restore', ['BackupController', 'cpanelRestore']);
$router->get('/cpanel/backups/{id}/download', ['BackupController', 'cpanelDownload']);
$router->get('/cpanel/files', ['FileManagerController', 'index']);
$router->post('/cpanel/files/upload', ['FileManagerController', 'upload']);
$router->post('/cpanel/files/mkdir', ['FileManagerController', 'mkdir']);
$router->post('/cpanel/files/delete', ['FileManagerController', 'delete']);
$router->post('/cpanel/files/action', ['FileManagerController', 'action']);
$router->get('/cpanel/files/download', ['FileManagerController', 'download']);
$router->get('/cpanel/files/edit', ['FileManagerController', 'edit']);
$router->post('/cpanel/files/save', ['FileManagerController', 'save']);

try {
    $path = parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH) ?: '/';
    // WHM (and the first-run setup) only on the panel's own hostname: on a
    // customer's <domain>:2083 those pages would run in that domain's origin.
    if ((str_starts_with($path, '/whm') || $path === '/setup') && !Auth::onPanelHost()) {
        // Logged in here as admin/reseller: carry the session over (cookies are per host).
        $to = Auth::check() && Auth::role() !== 'user' ? Auth::handoffUrl($path) : 'https://' . Auth::panelHost() . $_SERVER['REQUEST_URI'];
        header('Location: ' . $to, true, 302);
        exit;
    }
    if ($path !== '/setup' && !SetupController::isComplete()) {
        header('Location: /setup');
        exit;
    }
    $router->dispatch($_SERVER['REQUEST_METHOD'], $_SERVER['REQUEST_URI']);
} catch (Throwable $e) {
    error_log($e->getMessage() . "\n" . $e->getTraceAsString());
    http_response_code(500);
    View::render('errors/500', [], 'blank');
}
