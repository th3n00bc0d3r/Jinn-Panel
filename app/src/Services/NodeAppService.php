<?php
declare(strict_types=1);

/**
 * Node.js applications (cPanel > Node.js Apps), like cPanel's "Setup
 * Node.js App": an app folder inside one of the account's site folders, a
 * startup file, a Node.js version, environment variables, and where it is
 * served - a whole domain/subdomain, or a path on one (e.g. /api).
 *
 * How it runs (hostpanel-worker nodeAppsSync, from these rows): its own
 * systemd unit jinnpanel-node-<username>-<id>, as the account's Linux user,
 * sandboxed (writes only its site folder and the account's home, memory per
 * the package), restarted when it crashes. It gets PORT = a loopback port
 * reserved for it (PORT_MIN..PORT_MAX): the kernel lets it bind that port
 * and no other port of the range, and no other account's code may bind any
 * of them (SocketBindDeny on the PHP-FPM, cron and npm units), so a stopped
 * app's traffic can't be taken over. Caddy proxies the site (or the path)
 * to 127.0.0.1:<port> while the app is enabled; a stopped app's site is
 * served as before (PHP/static files).
 *
 * The panel never runs anything itself: start/stop/changes re-render the
 * site and ask the worker to sync the account; restart and npm install
 * are worker jobs. Output goes to /var/www/<domain>/logs/node-<id>.log
 * (npm: node-<id>-npm.log), written as the account.
 */
final class NodeAppService
{
    public const PORT_MIN = 24000;
    public const PORT_MAX = 24999;
    public const MAX_ENV = 50;
    /** Per Node.js major version: bin/ with node, npm and npx (made by install.sh). */
    public const BIN_DIR = '/usr/local/lib/jinnpanel/node';
    private const PATH_RE = '#^(/[A-Za-z0-9._~-]+){1,8}$#';
    private const REL_RE = '#^[A-Za-z0-9_][A-Za-z0-9._-]*(/[A-Za-z0-9_][A-Za-z0-9._-]*){0,15}$#';
    /** A startup file may sit in a dot-folder (.next/standalone/server.js, .output/server/index.mjs). */
    private const FILE_RE = '#^[A-Za-z0-9_.][A-Za-z0-9._-]*(/[A-Za-z0-9_.][A-Za-z0-9._-]*){0,15}$#';
    /** An npm script name as package.json has them: build, start:prod, db.migrate ... */
    public const SCRIPT_RE = '/^[A-Za-z0-9_][A-Za-z0-9:._-]{0,63}$/';
    private const ENV_NAME_RE = '/^[A-Za-z_][A-Za-z0-9_]{0,63}$/';
    /** Set by the panel for every app; an app can't override them. */
    public const RESERVED_ENV = ['PORT', 'HOME', 'PATH', 'USER', 'LOGNAME'];

    /**
     * Installed Node.js major versions (/usr/bin/node-<major> and its bin
     * folder), newest first.
     *
     * @return list<string>
     */
    public static function versions(): array
    {
        $out = [];
        foreach (glob('/usr/bin/node-[0-9]*') ?: [] as $bin) {
            if (preg_match('#/node-(\d{2})$#', $bin, $m) && is_executable(self::BIN_DIR . "/{$m[1]}/bin/node")) {
                $out[] = $m[1];
            }
        }
        rsort($out, SORT_NUMERIC);
        return $out;
    }

    /** The version new apps get: the newest even (LTS) major installed. */
    public static function defaultVersion(): ?string
    {
        foreach (self::versions() as $v) {
            if ((int) $v % 2 === 0) {
                return $v;
            }
        }
        return self::versions()[0] ?? null;
    }

    /** @return list<array<string,mixed>> the account's apps, with domain_name */
    public static function forUser(int $userId): array
    {
        $s = Database::app()->prepare('SELECT n.*, d.domain_name FROM node_apps n JOIN domains d ON d.id = n.domain_id WHERE n.user_id = ? ORDER BY d.domain_name, n.url_path');
        $s->execute([$userId]);
        return $s->fetchAll();
    }

    public static function find(int $id, int $userId): ?array
    {
        $s = Database::app()->prepare('SELECT n.*, d.domain_name FROM node_apps n JOIN domains d ON d.id = n.domain_id WHERE n.id = ? AND n.user_id = ?');
        $s->execute([$id, $userId]);
        return $s->fetch() ?: null;
    }

    /** How many apps the account may have (Quota::UNLIMITED = any). */
    public static function limit(int $userId): int
    {
        $pkg = Quota::package($userId);
        return $pkg ? (int) ($pkg['max_node_apps'] ?? 2) : 0; // no package = nothing to provision
    }

    /** Memory per app in MB (Quota::UNLIMITED = no limit). */
    public static function memoryMb(int $userId): int
    {
        return (int) (Quota::package($userId)['node_memory_mb'] ?? 512);
    }

    /**
     * What Caddy sends to Node.js on a site: its enabled apps, longest path
     * first ('' = the whole site, last). Nothing for an account without the
     * feature.
     *
     * @return list<array{path:string,port:int}>
     */
    public static function routesFor(string $domain): array
    {
        try {
            $s = Database::app()->prepare('SELECT n.url_path, n.port, n.user_id FROM node_apps n JOIN domains d ON d.id = n.domain_id WHERE d.domain_name = ? AND n.enabled = 1');
            $s->execute([$domain]);
            $rows = $s->fetchAll();
        } catch (PDOException) {
            return []; // before the schema has node_apps
        }
        $out = [];
        foreach ($rows as $r) {
            if (!Features::has('nodejs', (int) $r['user_id'])) {
                continue;
            }
            $path = (string) $r['url_path'];
            $port = (int) $r['port'];
            if (($path === '' || preg_match(self::PATH_RE, $path)) && $port >= self::PORT_MIN && $port <= self::PORT_MAX) {
                $out[] = ['path' => $path, 'port' => $port];
            }
        }
        usort($out, fn($a, $b) => strlen($b['path']) <=> strlen($a['path']));
        return $out;
    }

    /**
     * @param array<string,mixed> $in domain_id, url_path, app_root, startup_file, node_version, app_mode, env_secrets
     */
    public static function create(array $me, array $in): int
    {
        $userId = (int) $me['id'];
        $limit = self::limit($userId);
        if (!Quota::unlimited($limit) && count(self::forUser($userId)) >= $limit) {
            throw new InvalidArgumentException($limit === 0
                ? 'Your package doesn\'t include Node.js apps.'
                : 'Your package allows ' . Ui::plural($limit, 'Node.js app') . '. Delete one to add another.');
        }
        Quota::requireDiskSpace($userId);
        $v = self::validate($me, $in);
        $pdo = Database::app();
        for ($try = 0; ; $try++) {
            $port = self::freePort();
            try {
                $pdo->prepare('INSERT INTO node_apps (user_id, domain_id, url_path, app_root, startup_file, node_version, app_mode, env_vars, port, enabled) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 1)')
                    ->execute([$userId, $v['domain_id'], $v['url_path'], $v['app_root'], $v['startup_file'], $v['node_version'], $v['app_mode'], $v['env_vars'], $port]);
                break;
            } catch (PDOException $e) {
                if (self::isDuplicate($e, 'uq_node_url')) {
                    throw new InvalidArgumentException('Another app is already served at that address.');
                }
                if ($try >= 3 || !self::isDuplicate($e, 'uq_node_port')) {
                    throw $e;
                }
            }
        }
        $id = (int) $pdo->lastInsertId();
        self::apply($userId, [(int) $v['domain_id']]);
        return $id;
    }

    public static function update(array $me, array $app, array $in): void
    {
        $v = self::validate($me, $in, (int) $app['id']);
        try {
            Database::app()->prepare('UPDATE node_apps SET domain_id = ?, url_path = ?, app_root = ?, startup_file = ?, node_version = ?, app_mode = ?, env_vars = ? WHERE id = ? AND user_id = ?')
                ->execute([$v['domain_id'], $v['url_path'], $v['app_root'], $v['startup_file'], $v['node_version'], $v['app_mode'], $v['env_vars'], $app['id'], $me['id']]);
        } catch (PDOException $e) {
            if (self::isDuplicate($e, 'uq_node_url')) {
                throw new InvalidArgumentException('Another app is already served at that address.');
            }
            throw $e;
        }
        // The worker restarts the app when its unit (version, file, variables) changed.
        self::apply((int) $me['id'], array_unique([(int) $app['domain_id'], (int) $v['domain_id']]));
    }

    /** Start (route the site to it) or stop (serve the site as before). */
    public static function setEnabled(array $app, bool $on): void
    {
        Database::app()->prepare('UPDATE node_apps SET enabled = ? WHERE id = ?')->execute([$on ? 1 : 0, $app['id']]);
        self::apply((int) $app['user_id'], [(int) $app['domain_id']]);
    }

    public static function restart(array $app): void
    {
        SystemWorkerService::enqueue('node-restart-' . (int) $app['id'], ['type' => 'node_restart', 'app_id' => (int) $app['id']]);
    }

    /** npm install in the app folder, as the account (output: npmLogFile()). */
    public static function npmInstall(array $app): void
    {
        SystemWorkerService::enqueue('node-npm-' . (int) $app['id'], ['type' => 'node_npm', 'app_id' => (int) $app['id']]);
    }

    /** npm run <script> (one of package.json's scripts) in the app folder, as the account, with the app's variables. */
    public static function npmRun(array $app, string $script): void
    {
        if (!preg_match(self::SCRIPT_RE, $script) || !array_key_exists($script, self::scripts($app))) {
            throw new InvalidArgumentException('Choose one of the scripts in the app\'s package.json.');
        }
        SystemWorkerService::enqueue('node-npm-' . (int) $app['id'], ['type' => 'node_npm', 'app_id' => (int) $app['id'], 'script' => $script]);
    }

    /**
     * The "scripts" of the app's package.json (name => command), as far as
     * the panel can read it; [] when there is none.
     *
     * @return array<string,string>
     */
    public static function scripts(array $app): array
    {
        $file = $app['app_root'] . '/package.json';
        if (is_link($file) || !is_file($file) || (int) filesize($file) > 1048576) {
            return [];
        }
        $json = json_decode((string) @file_get_contents($file), true);
        $out = [];
        foreach (is_array($json['scripts'] ?? null) ? $json['scripts'] : [] as $name => $cmd) {
            if (is_string($name) && is_string($cmd) && preg_match(self::SCRIPT_RE, $name)) {
                $out[$name] = $cmd;
            }
        }
        return $out;
    }

    public static function delete(array $app): void
    {
        Database::app()->prepare('DELETE FROM node_apps WHERE id = ?')->execute([$app['id']]);
        self::apply((int) $app['user_id'], [(int) $app['domain_id']]);
    }

    /** After apps of these domains changed: their sites, then the account's units. @param list<int> $domainIds */
    public static function apply(int $userId, array $domainIds): void
    {
        $s = Database::app()->prepare('SELECT domain_name, php_version, ssl_mode FROM domains WHERE id = ? AND user_id = ?');
        foreach ($domainIds as $id) {
            $s->execute([$id, $userId]);
            if ($d = $s->fetch()) {
                VhostService::create((string) $d['domain_name'], (string) $d['php_version'], (string) $d['ssl_mode'], false, false);
            }
        }
        VhostService::reload();
        AccountRuntime::sync($userId);
    }

    /**
     * The form, checked: the domain is the account's, the folder is inside
     * that domain's site folder but not inside its document root (the code
     * and its .env would be downloadable), the startup file a .js file in it.
     *
     * @return array{domain_id:int,url_path:string,app_root:string,startup_file:string,node_version:string,app_mode:string,env_vars:?string}
     */
    public static function validate(array $me, array $in, ?int $appId = null): array
    {
        $s = Database::app()->prepare('SELECT * FROM domains WHERE id = ? AND user_id = ?');
        $s->execute([(int) ($in['domain_id'] ?? 0), $me['id']]);
        $domain = $s->fetch() ?: throw new InvalidArgumentException('Choose one of your domains.');
        $name = (string) $domain['domain_name'];

        $path = self::normalisePath((string) ($in['url_path'] ?? ''));

        $rel = trim(str_replace('\\', '/', (string) ($in['app_root'] ?? '')), '/');
        if (!self::isRelPath($rel)) {
            throw new InvalidArgumentException("Enter the app folder as a path inside /var/www/$name/, e.g. nodeapp (letters, digits, . _ -).");
        }
        $root = VhostService::siteDir($name) . '/' . $rel;
        if (in_array(explode('/', $rel)[0], ['logs'], true)) {
            throw new InvalidArgumentException('The logs folder can\'t hold an app. Choose another folder, e.g. nodeapp.');
        }
        $docroot = VhostService::effectiveDocroot($name);
        if ($root === $docroot || str_starts_with($root . '/', $docroot . '/') || self::insideDocroot($name, $root)) {
            throw new InvalidArgumentException("The app folder must not be inside the site's document root ($docroot): visitors could download its code. Use a folder next to it, e.g. /var/www/$name/nodeapp.");
        }
        if (file_exists($root) || is_link($root)) {
            $real = realpath($root);
            $base = realpath(VhostService::siteDir($name));
            if ($real === false || $base === false || $real !== $root || !is_dir($real)) {
                throw new InvalidArgumentException("/var/www/$name/$rel must be a folder (not a link or a file).");
            }
        }
        $dup = Database::app()->prepare('SELECT COUNT(*) FROM node_apps WHERE app_root = ? AND id <> ?');
        $dup->execute([$root, $appId ?? 0]);
        if ((int) $dup->fetchColumn() > 0) {
            throw new InvalidArgumentException('Another app already uses that folder.');
        }

        $file = trim(str_replace('\\', '/', (string) ($in['startup_file'] ?? '')), '/');
        if ($file === '') {
            $file = 'app.js';
        }
        if (!self::isStartupPath($file)) {
            throw new InvalidArgumentException('The startup file must be a .js, .mjs or .cjs file inside the app folder, e.g. app.js, dist/server.js or .next/standalone/server.js.');
        }

        $version = (string) ($in['node_version'] ?? '');
        if (!in_array($version, self::versions(), true)) {
            throw new InvalidArgumentException('Choose one of the Node.js versions offered.');
        }
        $mode = ($in['app_mode'] ?? 'production') === 'development' ? 'development' : 'production';
        $env = self::parseEnv((string) ($in['env_secrets'] ?? ''));

        return ['domain_id' => (int) $domain['id'], 'url_path' => $path, 'app_root' => $root, 'startup_file' => $file,
            'node_version' => $version, 'app_mode' => $mode, 'env_vars' => $env ? (string) json_encode($env, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE) : null];
    }

    /** "" (the whole site) or "/a/b" - no trailing slash. */
    public static function normalisePath(string $path): string
    {
        $path = trim($path);
        if ($path === '' || $path === '/') {
            return '';
        }
        $path = '/' . trim($path, '/');
        if (strlen($path) > 100 || !preg_match(self::PATH_RE, $path) || preg_match('#/\.\.?(/|$)#', $path)) {
            throw new InvalidArgumentException('The path must look like /api or /app/v1 (letters, digits, . _ ~ -), or be empty for the whole site.');
        }
        foreach (['/jpanel', '/.well-known'] as $taken) {
            if ($path === $taken || str_starts_with($path, $taken . '/')) {
                throw new InvalidArgumentException("$taken is used by the server itself. Choose another path.");
            }
        }
        return $path;
    }

    /** A relative path without . / .. segments or a leading dot, e.g. "nodeapp" or "dist/server.js". */
    public static function isRelPath(string $rel): bool
    {
        return strlen($rel) <= 200 && preg_match(self::REL_RE, $rel) === 1 && !preg_match('#(^|/)\.\.?(/|$)#', $rel);
    }

    /** A startup file path: like isRelPath, but folders may start with a dot (never . or ..), and it ends in .js/.mjs/.cjs. */
    public static function isStartupPath(string $file): bool
    {
        return strlen($file) <= 200 && preg_match(self::FILE_RE, $file) === 1 && !preg_match('#(^|/)\.\.?(/|$)#', $file)
            && preg_match('/[^\/]\.(js|mjs|cjs)$/', $file) === 1;
    }

    /** Whether $dir is inside the domain's document root as it really is on disk (a docroot reached through a link). */
    private static function insideDocroot(string $domain, string $dir): bool
    {
        $doc = realpath(VhostService::effectiveDocroot($domain));
        $parent = $dir;
        while (!file_exists($parent) && $parent !== dirname($parent)) {
            $parent = dirname($parent);
        }
        $real = realpath($parent);
        return $doc !== false && $real !== false && str_starts_with($real . '/', $doc . '/');
    }

    /**
     * NAME=value lines (blank lines and # comments skipped; a value may be
     * wrapped in matching quotes) -> name => value.
     *
     * @return array<string,string>
     */
    public static function parseEnv(string $text): array
    {
        $out = [];
        foreach (preg_split('/\r?\n/', $text) as $n => $line) {
            $line = trim($line);
            if ($line === '' || $line[0] === '#') {
                continue;
            }
            if (str_starts_with($line, 'export ')) {
                $line = ltrim(substr($line, 7));
            }
            $eq = strpos($line, '=');
            $name = $eq === false ? $line : rtrim(substr($line, 0, $eq));
            if ($eq === false || !preg_match(self::ENV_NAME_RE, $name)) {
                throw new InvalidArgumentException('Environment variables: line ' . ($n + 1) . ' isn\'t NAME=value (names: letters, digits and _, not starting with a digit).');
            }
            if (in_array(strtoupper($name), self::RESERVED_ENV, true)) {
                throw new InvalidArgumentException("Environment variables: $name is set by the server and can't be changed.");
            }
            $value = ltrim(substr($line, $eq + 1));
            if (strlen($value) >= 2 && ($value[0] === '"' || $value[0] === "'") && str_ends_with($value, $value[0])) {
                $value = substr($value, 1, -1);
            }
            if (strlen($value) > 4096 || preg_match('/[\x00-\x08\x0a-\x1f\x7f]/', $value)) {
                throw new InvalidArgumentException("Environment variables: the value of $name is too long or has control characters.");
            }
            $out[$name] = $value;
        }
        if (count($out) > self::MAX_ENV) {
            throw new InvalidArgumentException('At most ' . self::MAX_ENV . ' environment variables per app.');
        }
        return $out;
    }

    /** Back to the textarea form. */
    public static function envText(?string $json): string
    {
        $vars = json_decode((string) $json, true);
        $lines = [];
        foreach (is_array($vars) ? $vars : [] as $k => $v) {
            $v = (string) $v;
            $lines[] = $k . '=' . (preg_match('/^\s|\s$|^["\']/', $v) ? '"' . $v . '"' : $v);
        }
        return implode("\n", $lines);
    }

    /** The lowest port of the range no app has. */
    private static function freePort(): int
    {
        $used = array_flip(array_map('intval', Database::app()->query('SELECT port FROM node_apps')->fetchAll(PDO::FETCH_COLUMN)));
        for ($p = self::PORT_MIN; $p <= self::PORT_MAX; $p++) {
            if (!isset($used[$p])) {
                return $p;
            }
        }
        throw new RuntimeException('This server has no free ports left for Node.js apps. Ask your hosting provider.');
    }

    private static function isDuplicate(PDOException $e, string $key): bool
    {
        return (string) $e->getCode() === '23000' && str_contains($e->getMessage(), $key);
    }

    public static function unitName(string $username, int $id): string
    {
        return 'jinnpanel-node-' . strtolower($username) . '-' . $id;
    }

    /** The app's output (stdout and stderr), written by the app's unit as the account. */
    public static function logFile(array $app): string
    {
        return VhostService::siteDir((string) $app['domain_name']) . '/logs/node-' . (int) $app['id'] . '.log';
    }

    public static function npmLogFile(array $app): string
    {
        return VhostService::siteDir((string) $app['domain_name']) . '/logs/node-' . (int) $app['id'] . '-npm.log';
    }

    /** The last $bytes of a log ('' when there's none yet). */
    public static function tail(string $file, int $bytes = 65536): string
    {
        if (!is_file($file) || is_link($file)) {
            return '';
        }
        $size = (int) filesize($file);
        $h = @fopen($file, 'rb');
        if ($h === false) {
            return '';
        }
        if ($size > $bytes) {
            fseek($h, -$bytes, SEEK_END);
        }
        $text = (string) stream_get_contents($h);
        fclose($h);
        if ($size > $bytes && ($nl = strpos($text, "\n")) !== false) {
            $text = substr($text, $nl + 1); // from the first whole line
        }
        return mb_scrub($text);
    }

    /**
     * What the app is doing: 'running' (it answers on its port), 'down'
     * (enabled, but nothing listens: starting, crashed, or not listening on
     * PORT), 'stopped'.
     */
    public static function state(array $app): string
    {
        if ((int) $app['enabled'] !== 1) {
            return 'stopped';
        }
        $c = @fsockopen('127.0.0.1', (int) $app['port'], $errno, $err, 0.3);
        if ($c === false) {
            return 'down';
        }
        fclose($c);
        return 'running';
    }

    /** npm install: null (never run), 'running', or its exit code. */
    public static function npmState(array $app): string|int|null
    {
        $log = self::tail(self::npmLogFile($app), 4096);
        if ($log === '') {
            return null;
        }
        if (preg_match('/\[jinnpanel\] npm finished with exit code (\d+)\s*$/', $log, $m)) {
            return (int) $m[1];
        }
        return 'running';
    }
}
