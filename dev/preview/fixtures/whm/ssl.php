<?php
$t = time();
$cert = fn(int $days) => ['valid_to' => $t + $days * 86400, 'issuer' => "Let's Encrypt", 'ca' => 'letsencrypt'];
$name = fn(string $n, string $state, ?array $c, ?array $addrs = null, ?bool $here = null) => ['name' => $n, 'cert' => $c, 'state' => $state, 'addresses' => $addrs, 'points_here' => $here];
$row = fn(array $r) => $r + ['user_id' => 10, 'username' => 'acme', 'ssl_pinned' => 0, 'addresses' => ['203.0.113.10'], 'points_here' => true];
$rows = [
    $row(['id' => 1, 'domain_name' => 'acme.test', 'ssl_mode' => 'letsencrypt', 'state' => 'ok', 'expires' => $t + 62 * 86400,
        'names' => [$name('acme.test', 'valid', $cert(62)), $name('www.acme.test', 'valid', $cert(62))]]),
    $row(['id' => 2, 'domain_name' => 'shop.acme.test', 'ssl_mode' => 'letsencrypt', 'state' => 'expiring', 'expires' => $t + 9 * 86400,
        'names' => [$name('shop.acme.test', 'expiring', $cert(9), ['203.0.113.10'], true), $name('www.shop.acme.test', 'expiring', $cert(9), ['203.0.113.10'], true)]]),
    $row(['id' => 3, 'domain_name' => 'oldsite.example', 'username' => 'bob', 'user_id' => 11, 'ssl_mode' => 'letsencrypt', 'state' => 'problem', 'expires' => null,
        'addresses' => ['198.51.100.7'], 'points_here' => false,
        'names' => [$name('oldsite.example', 'missing', null, ['198.51.100.7'], false), $name('www.oldsite.example', 'missing', null, [], false)]]),
    $row(['id' => 4, 'domain_name' => 'staging.acme.test', 'ssl_mode' => 'self_signed', 'ssl_pinned' => 1, 'state' => 'pinned', 'expires' => null,
        'names' => [$name('staging.acme.test', 'self_signed', null), $name('www.staging.acme.test', 'self_signed', null)]]),
];
return [
    'layout' => 'whm',
    'role' => 'admin',
    'path' => '/whm/ssl',
    'data' => [
        'title' => 'SSL/TLS',
        'rows' => $rows,
        'counts' => ['ok' => 1, 'expiring' => 1, 'problem' => 1, 'self_signed' => 1],
        'show' => '',
    ],
    'variants' => [
        'attention' => ['show' => 'attention', 'rows' => array_slice($rows, 1)],
        'empty' => ['rows' => [], 'counts' => ['ok' => 0, 'expiring' => 0, 'problem' => 0, 'self_signed' => 0]],
    ],
];
