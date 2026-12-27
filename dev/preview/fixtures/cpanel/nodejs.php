<?php
$app = fn(array $a) => $a + [
    'user_id' => 10, 'domain_id' => 1, 'domain_name' => 'acme.test', 'url_path' => '', 'startup_file' => 'app.js',
    'node_version' => '24', 'app_mode' => 'production', 'env_vars' => null, 'enabled' => 1, 'state' => 'running',
    'created_at' => '2026-12-20 10:00:00',
];
$apps = [
    $app(['id' => 1, 'domain_id' => 3, 'domain_name' => 'app.acme.test', 'app_root' => '/var/www/app.acme.test/nodeapp', 'startup_file' => 'server.js', 'port' => 24000]),
    $app(['id' => 2, 'url_path' => '/api', 'app_root' => '/var/www/acme.test/api', 'startup_file' => 'dist/main.js', 'node_version' => '22', 'port' => 24001, 'state' => 'down']),
    $app(['id' => 3, 'domain_id' => 2, 'domain_name' => 'shop.acme.test', 'app_root' => '/var/www/shop.acme.test/storefront', 'app_mode' => 'development', 'port' => 24002, 'enabled' => 0, 'state' => 'stopped']),
];
return [
    'layout' => 'cpanel',
    'role' => 'user',
    'path' => '/cpanel/nodejs',
    'data' => [
        'title' => 'Node.js Apps',
        'apps' => $apps,
        'domains' => [['id' => 1, 'domain_name' => 'acme.test'], ['id' => 2, 'domain_name' => 'shop.acme.test'], ['id' => 3, 'domain_name' => 'app.acme.test']],
        'versions' => ['24', '22'],
        'defaultVersion' => '24',
        'limit' => 5,
        'memoryMb' => 512,
    ],
    'variants' => [
        'empty' => ['apps' => []],
        'full' => ['limit' => 3],
        'no-domains' => ['apps' => [], 'domains' => []],
        'no-node' => ['apps' => [], 'versions' => [], 'defaultVersion' => null],
    ],
];
