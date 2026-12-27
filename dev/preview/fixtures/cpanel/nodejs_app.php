<?php
$app = [
    'id' => 2, 'user_id' => 10, 'domain_id' => 1, 'domain_name' => 'acme.test', 'url_path' => '/api',
    'app_root' => '/var/www/acme.test/api', 'startup_file' => 'dist/main.js', 'node_version' => '24', 'app_mode' => 'production',
    'env_vars' => json_encode(['DATABASE_URL' => 'mysql://acme_api:secret@localhost/acme_api', 'JWT_SECRET' => ' starts with a space', 'LOG_LEVEL' => 'info']),
    'port' => 24001, 'enabled' => 1, 'state' => 'running', 'created_at' => '2026-12-20 10:00:00',
];
return [
    'layout' => 'cpanel',
    'role' => 'user',
    'path' => '/cpanel/nodejs/2',
    'data' => [
        'title' => 'Node.js app · acme.test/api',
        'app' => $app,
        'domains' => [['id' => 1, 'domain_name' => 'acme.test'], ['id' => 2, 'domain_name' => 'shop.acme.test']],
        'versions' => ['24', '22'],
        'log' => "[2026-12-27 14:02:11] [jinnpanel] starting dist/main.js with Node.js v24.24.0 on port 24001\n[Nest] 4120  - 12/27/2026, 2:02:12 PM     LOG [NestFactory] Starting Nest application...\n[Nest] 4120  - 12/27/2026, 2:02:12 PM     LOG [InstanceLoader] AppModule dependencies initialized +18ms\n[Nest] 4120  - 12/27/2026, 2:02:12 PM     LOG [NestApplication] Nest application successfully started +3ms",
        'npmLog' => "[2026-12-27 14:01:30] [jinnpanel] npm install in /var/www/acme.test/api\n\nadded 214 packages in 18s\n[jinnpanel] npm finished with exit code 0",
        'npmState' => 0,
        'scripts' => ['build' => 'nest build', 'start' => 'node dist/main.js', 'start:dev' => 'nest start --watch', 'migrate' => 'typeorm migration:run -d dist/data-source.js'],
        'memoryMb' => 512,
    ],
    'variants' => [
        'down' => ['app' => ['state' => 'down'] + $app, 'log' => "[2026-12-27 14:02:11] [jinnpanel] starting dist/main.js with Node.js v24.24.0 on port 24001\nnode:internal/modules/cjs/loader:1228\n  throw err;\n  ^\n\nError: Cannot find module 'express'\nRequire stack:\n- /var/www/acme.test/api/dist/main.js", 'npmLog' => '', 'npmState' => null],
        'stopped' => ['app' => ['state' => 'stopped', 'enabled' => 0, 'url_path' => ''] + $app],
        'no-scripts' => ['scripts' => []],
        'npm-running' => ['npmState' => 'running', 'npmLog' => "[2026-12-27 14:01:30] [jinnpanel] npm install in /var/www/acme.test/api\n"],
        'npm-failed' => ['npmState' => 1, 'npmLog' => "[2026-12-27 14:01:30] [jinnpanel] npm install in /var/www/acme.test/api\nThere is no package.json in /var/www/acme.test/api - nothing to install.\n[jinnpanel] npm finished with exit code 1"],
    ],
];
