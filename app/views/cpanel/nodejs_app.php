<?php
/** @var array<string,mixed> $app with domain_name, state */
/** @var list<array<string,mixed>> $domains id, domain_name */
/** @var list<string> $versions */
/** @var string $log the app's output (tail) */
/** @var string $npmLog */
/** @var string|int|null $npmState null, 'running' or the exit code */
/** @var array<string,string> $scripts package.json scripts: name => command */
/** @var int $memoryMb */
$id = (int) $app['id'];
$on = (int) $app['enabled'] === 1;
$url = 'https://' . $app['domain_name'] . ($app['url_path'] !== '' ? $app['url_path'] : '/');
$states = ['running' => ['Running', 'success', 'It answers on its port; visitors reach it.'],
    'down' => ['Not responding', 'danger', 'Starting, crashed, or not listening on process.env.PORT - see the output below.'],
    'stopped' => ['Stopped', 'neutral', 'Its address is served from the site\'s folder (PHP and files).']];
[$stLabel, $stTone, $stHint] = $states[$app['state']] ?? $states['stopped'];

View::breadcrumbs([['Node.js Apps', '/cpanel/nodejs'], [$app['domain_name'] . $app['url_path']]]);
View::slot('desc', e('Runs ' . $app['app_root'] . '/' . $app['startup_file'] . ' with Node.js ' . $app['node_version'] . ' as your account.'));
View::slot('actions',
    ($on ? '<form method="post" action="/cpanel/nodejs/' . $id . '/restart">' . Csrf::field() . '<button class="btn btn-secondary">' . icon('refresh') . 'Restart</button></form>' : '')
    . '<form method="post" action="/cpanel/nodejs/' . $id . '/' . ($on ? 'stop' : 'start') . '">' . Csrf::field()
    . '<button class="btn ' . ($on ? 'btn-secondary' : 'btn-primary') . '">' . icon($on ? 'pause' : 'play') . ($on ? 'Stop' : 'Start') . '</button></form>'
    . '<a href="' . e($url) . '" class="btn btn-secondary" target="_blank" rel="noopener">' . icon('external') . 'Open</a>');
$versionOptions = array_combine($versions, array_map(fn($v) => "Node.js $v" . ((int) $v % 2 === 0 ? ' LTS' : ''), $versions));
if (!isset($versionOptions[$app['node_version']])) {
    $versionOptions[$app['node_version']] = ['Node.js ' . $app['node_version'] . ' (not installed)', true];
}
$rel = substr((string) $app['app_root'], strlen(VhostService::siteDir((string) $app['domain_name'])) + 1);
?>
<div class="stack">
    <div class="grid grid-cols-1 gap-4 md:grid-cols-3">
        <div class="stat">
            <div class="stat-icon"><?= icon('activity') ?></div>
            <div class="min-w-0">
                <p class="stat-label">Status</p>
                <p class="mt-1"><?= Ui::badge($stLabel, $stTone, true) ?></p>
                <p class="mt-1 text-xs text-muted"><?= e($stHint) ?></p>
            </div>
        </div>
        <div class="stat">
            <div class="stat-icon"><?= icon('globe') ?></div>
            <div class="min-w-0">
                <p class="stat-label">Application URL</p>
                <p class="mt-1 truncate font-medium text-fg"><a href="<?= e($url) ?>" class="hover:underline" target="_blank" rel="noopener"><?= e($app['domain_name'] . $app['url_path']) ?></a></p>
                <p class="mt-1 text-xs text-muted"><?= $app['url_path'] === '' ? 'The whole site' : 'Only ' . e((string) $app['url_path']) . ' and below' ?></p>
            </div>
        </div>
        <div class="stat">
            <div class="stat-icon"><?= icon('cpu') ?></div>
            <div class="min-w-0">
                <p class="stat-label">Runtime</p>
                <p class="stat-value text-lg">Node.js <?= e((string) $app['node_version']) ?></p>
                <p class="mt-0.5 text-xs text-muted"><?= e(ucfirst((string) $app['app_mode'])) ?> · PORT <?= (int) $app['port'] ?> · up to <?= e(Quota::fmtMb($memoryMb)) ?> memory</p>
            </div>
        </div>
    </div>

    <div class="grid grid-cols-1 items-start gap-6 xl:grid-cols-3">
        <div class="stack xl:col-span-2">
            <section class="card" aria-labelledby="out-title">
                <div class="card-header">
                    <div class="min-w-0">
                        <h2 id="out-title" class="card-title">Output</h2>
                        <p class="card-desc">What the app writes to stdout and stderr: <code><?= e(NodeAppService::logFile($app)) ?></code></p>
                    </div>
                    <a href="/cpanel/nodejs/<?= $id ?>" class="btn btn-ghost btn-sm"><?= icon('refresh') ?>Reload</a>
                </div>
                <div class="card-body">
                    <pre class="log max-h-[32rem]"><?= e($log !== '' ? $log : '(nothing yet)') ?></pre>
                </div>
            </section>

            <section class="card scroll-mt-20" id="npm" aria-labelledby="npm-title">
                <div class="card-header">
                    <div class="min-w-0">
                        <h2 id="npm-title" class="card-title">npm</h2>
                        <p class="card-desc">Install the dependencies in package.json, or run one of its scripts (a build, a migration) with the app's environment variables - as your account, up to 20 minutes. Restart the app afterwards.</p>
                    </div>
                    <?php if ($npmState !== 'running'): ?>
                    <form method="post" action="/cpanel/nodejs/<?= $id ?>/npm">
                        <?= Csrf::field() ?>
                        <button type="submit" class="btn btn-secondary btn-sm"><?= icon('download') ?>Run npm install</button>
                    </form>
                    <?php endif; ?>
                </div>
                <div class="card-body space-y-3">
                    <?php if ($npmState !== 'running'): ?>
                    <?php if ($scripts): ?>
                    <form method="post" action="/cpanel/nodejs/<?= $id ?>/npm-run" class="flex flex-wrap items-end gap-2">
                        <?= Csrf::field() ?>
                        <?= Ui::select('script', 'Run a script', array_combine(array_keys($scripts), array_map(fn($n, $c) => mb_strimwidth("$n - $c", 0, 90, '...'), array_keys($scripts), $scripts)), isset($scripts['build']) ? 'build' : null, ['wrap' => 'min-w-0 flex-1']) ?>
                        <button type="submit" class="btn btn-secondary"><?= icon('play') ?>Run script</button>
                    </form>
                    <?php else: ?>
                    <p class="text-sm text-muted">Scripts from the <code>scripts</code> of package.json (e.g. <code>build</code>) can be run here once the app folder has one.</p>
                    <?php endif; ?>
                    <?php endif; ?>
                    <?php if ($npmState === 'running'): ?>
                    <?= Ui::busy('npm is running.') ?>
                    <?php elseif ($npmState === 0): ?>
                    <?= Ui::alert('The last npm run finished without errors.', 'success') ?>
                    <?php elseif (is_int($npmState)): ?>
                    <?= Ui::alert('The last npm run failed (exit code ' . $npmState . ') - see its output.', 'danger') ?>
                    <?php endif; ?>
                    <?php if ($npmLog !== ''): ?>
                    <pre class="log max-h-80"><?= e($npmLog) ?></pre>
                    <?php else: ?>
                    <p class="text-sm text-muted">Not run yet.</p>
                    <?php endif; ?>
                </div>
            </section>
        </div>

        <section class="card h-fit" aria-labelledby="settings-title">
            <div class="card-header">
                <div class="min-w-0">
                    <h2 id="settings-title" class="card-title">Settings</h2>
                    <p class="card-desc">Saving restarts the app.</p>
                </div>
            </div>
            <form method="post" action="/cpanel/nodejs/<?= $id ?>" class="card-body space-y-4">
                <?= Csrf::field() ?>
                <?= Ui::select('domain_id', 'Domain', array_column($domains, 'domain_name', 'id'), Ui::old('domain_id') ?? (string) $app['domain_id'], ['required' => true]) ?>
                <?= Ui::field('url_path', 'Path', [
                    'mono' => true, 'optional' => true, 'value' => Ui::old('url_path') ?? (string) $app['url_path'], 'placeholder' => '/api',
                    'hint' => 'Empty: the whole domain.',
                    'attrs' => ['autocomplete' => 'off', 'spellcheck' => 'false', 'autocapitalize' => 'off', 'maxlength' => 100],
                ]) ?>
                <?= Ui::field('app_root', 'App folder', [
                    'mono' => true, 'required' => true, 'value' => Ui::old('app_root') ?? $rel,
                    'hint' => 'Inside the domain\'s folder (/var/www/<domain>/).',
                    'attrs' => ['autocomplete' => 'off', 'spellcheck' => 'false', 'autocapitalize' => 'off', 'maxlength' => 200],
                ]) ?>
                <?= Ui::field('startup_file', 'Startup file', [
                    'mono' => true, 'required' => true, 'value' => Ui::old('startup_file') ?? (string) $app['startup_file'],
                    'attrs' => ['autocomplete' => 'off', 'spellcheck' => 'false', 'autocapitalize' => 'off', 'maxlength' => 200],
                ]) ?>
                <?= Ui::select('node_version', 'Node.js version', $versionOptions, Ui::old('node_version') ?? (string) $app['node_version']) ?>
                <?= Ui::select('app_mode', 'Mode', ['production' => 'Production', 'development' => 'Development'], Ui::old('app_mode') ?? (string) $app['app_mode'], ['hint' => 'Sets NODE_ENV.']) ?>
                <?= Ui::textarea('env_secrets', 'Environment variables', NodeAppService::envText($app['env_vars'] ?? null), [
                    'mono' => true, 'rows' => 6, 'optional' => true, 'placeholder' => 'NAME=value',
                    'hint' => 'One NAME=value per line. Only you and the app can read them.',
                    'attrs' => ['autocomplete' => 'off', 'spellcheck' => 'false', 'autocapitalize' => 'off'],
                ]) ?>
                <button type="submit" class="btn btn-primary btn-block"><?= icon('save') ?>Save and restart</button>
            </form>
            <div class="card-footer justify-between">
                <span class="text-xs text-muted">Files stay in the app folder.</span>
                <form method="post" action="/cpanel/nodejs/<?= $id ?>/delete" data-confirm="Delete this app? It stops, and its address is served from the site's folder again. Its files stay where they are." data-confirm-action="Delete app" data-confirm-danger>
                    <?= Csrf::field() ?>
                    <button type="submit" class="btn btn-danger btn-sm"><?= icon('trash') ?>Delete app</button>
                </form>
            </div>
        </section>
    </div>
</div>
