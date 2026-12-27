<?php
/** @var list<array<string,mixed>> $apps with domain_name, state */
/** @var list<array<string,mixed>> $domains id, domain_name */
/** @var list<string> $versions installed Node.js major versions */
/** @var string|null $defaultVersion */
/** @var int $limit apps the package allows (Quota::UNLIMITED = any) */
/** @var int $memoryMb memory per app */
View::slot('desc', e('Run Node.js applications on your domains and subdomains - a whole site, or a path such as /api - like any server listening on process.env.PORT.'));
$full = !Quota::unlimited($limit) && count($apps) >= $limit;
if ($domains && $versions && !$full) {
    View::slot('actions', '<a href="#add-app" class="btn btn-primary">' . icon('plus') . 'Create app</a>');
}
$states = ['running' => ['Running', 'success'], 'down' => ['Not responding', 'danger'], 'stopped' => ['Stopped', 'neutral']];
$address = fn(array $a) => $a['domain_name'] . ($a['url_path'] !== '' ? $a['url_path'] : '');
?>
<div class="grid grid-cols-1 items-start gap-6 xl:grid-cols-3">
    <section class="card xl:col-span-2" aria-labelledby="apps-title">
        <div class="card-header">
            <div class="min-w-0">
                <h2 id="apps-title" class="card-title"><?= e(Ui::plural(count($apps), 'Node.js app')) ?></h2>
                <p class="card-desc">Each app runs as your account, restarts by itself if it crashes, and may use up to <?= e(Quota::fmtMb($memoryMb)) ?> of memory.</p>
            </div>
            <span class="text-xs text-subtle"><?= count($apps) ?> of <?= e(Quota::fmtCount($limit)) ?></span>
        </div>
        <div class="table-wrap">
            <table class="table">
                <thead>
                    <tr>
                        <th scope="col">Application URL</th>
                        <th scope="col" class="hidden md:table-cell">Status</th>
                        <th scope="col" class="text-right"><span class="sr-only">Actions</span></th>
                    </tr>
                </thead>
                <tbody>
                    <?php foreach ($apps as $a):
                        $id = (int) $a['id'];
                        [$label, $tone] = $states[$a['state']] ?? $states['stopped'];
                        $on = (int) $a['enabled'] === 1; ?>
                    <tr>
                        <td class="min-w-[12rem]">
                            <a href="/cpanel/nodejs/<?= $id ?>" class="font-medium text-fg hover:underline [overflow-wrap:anywhere]"><?= e($address($a)) ?></a>
                            <div class="mt-1.5 flex flex-wrap items-center gap-x-2 gap-y-1 text-xs text-muted">
                                <code class="chip [overflow-wrap:anywhere]"><?= e((string) $a['app_root']) ?>/<?= e((string) $a['startup_file']) ?></code>
                                <span>Node.js <?= e((string) $a['node_version']) ?></span>
                                <?php if ($a['app_mode'] === 'development'): ?><?= Ui::badge('Development', 'warning') ?><?php endif; ?>
                                <span class="md:hidden"><?= Ui::badge($label, $tone, true) ?></span>
                            </div>
                        </td>
                        <td class="hidden whitespace-nowrap md:table-cell"><?= Ui::badge($label, $tone, true) ?></td>
                        <td class="w-px">
                            <div class="flex items-center justify-end gap-1">
                                <a href="/cpanel/nodejs/<?= $id ?>" class="btn btn-secondary btn-sm">Manage</a>
                                <?= Ui::actionForm("/cpanel/nodejs/$id/" . ($on ? 'stop' : 'start'), $on ? 'pause' : 'play', $on ? 'Stop' : 'Start') ?>
                                <?= Ui::deleteForm("/cpanel/nodejs/$id/delete", 'Delete this app? It stops, and its address is served from the site\'s folder again. Its files stay where they are.', 'Delete app') ?>
                            </div>
                        </td>
                    </tr>
                    <?php endforeach; ?>
                    <?php if (!$apps): ?>
                    <?= Ui::emptyRow(3, 'No Node.js apps yet', 'Create one to run an Express, Fastify, Next.js or any other Node.js server on one of your domains.', 'terminal') ?>
                    <?php endif; ?>
                </tbody>
            </table>
        </div>
    </section>

    <section class="card h-fit scroll-mt-20" id="add-app" aria-labelledby="add-app-title">
        <div class="card-header">
            <div class="min-w-0">
                <h2 id="add-app-title" class="card-title">Create an app</h2>
                <p class="card-desc"><?= Quota::unlimited($limit) ? 'As many as you need.' : 'Up to ' . e(Ui::plural($limit, 'app')) . ' on your package.' ?></p>
            </div>
        </div>
        <?php if (!$versions): ?>
        <div class="card-body"><?= Ui::alert('Node.js isn\'t installed on this server yet. Ask your hosting provider.', 'warning') ?></div>
        <?php elseif (!$domains): ?>
        <div class="card-body"><?= Ui::alert('Add a domain or subdomain first - an app is served on one of them.', 'info') ?></div>
        <?php elseif ($full): ?>
        <div class="card-body"><?= Ui::alert('You have all the apps your package allows. Delete one to create another, or ask for a bigger package.', 'info') ?></div>
        <?php else: ?>
        <form method="post" action="/cpanel/nodejs" class="card-body space-y-4">
            <?= Csrf::field() ?>
            <?= Ui::select('domain_id', 'Domain', array_column(array_map(fn($d) => ['id' => $d['id'], 'name' => $d['domain_name']], $domains), 'name', 'id'), null, ['required' => true]) ?>
            <?= Ui::field('url_path', 'Path', [
                'mono' => true, 'optional' => true, 'placeholder' => '/api',
                'hint' => 'Empty: the app serves the whole domain. A path: only that part (it sees the full path); the rest stays your site.',
                'attrs' => ['autocomplete' => 'off', 'spellcheck' => 'false', 'autocapitalize' => 'off', 'maxlength' => 100],
            ]) ?>
            <?= Ui::field('app_root', 'App folder', [
                'mono' => true, 'required' => true, 'value' => Ui::old('app_root') ?? 'nodeapp',
                'hint' => 'Inside the domain\'s folder, next to public/ - e.g. nodeapp is /var/www/<domain>/nodeapp. Created if it doesn\'t exist, with a starter app.',
                'attrs' => ['autocomplete' => 'off', 'spellcheck' => 'false', 'autocapitalize' => 'off', 'maxlength' => 200],
            ]) ?>
            <?= Ui::field('startup_file', 'Startup file', [
                'mono' => true, 'required' => true, 'value' => Ui::old('startup_file') ?? 'app.js',
                'hint' => 'In the app folder: app.js, server.js, dist/main.js, .next/standalone/server.js ...',
                'attrs' => ['autocomplete' => 'off', 'spellcheck' => 'false', 'autocapitalize' => 'off', 'maxlength' => 200],
            ]) ?>
            <div class="grid gap-4 sm:grid-cols-2 xl:grid-cols-1 2xl:grid-cols-2">
                <?= Ui::select('node_version', 'Node.js version', array_combine($versions, array_map(fn($v) => "Node.js $v" . ((int) $v % 2 === 0 ? ' LTS' : ''), $versions)), Ui::old('node_version') ?? $defaultVersion) ?>
                <?= Ui::select('app_mode', 'Mode', ['production' => 'Production', 'development' => 'Development'], null, ['hint' => 'Sets NODE_ENV.']) ?>
            </div>
            <?= Ui::textarea('env_secrets', 'Environment variables', '', [
                'mono' => true, 'rows' => 4, 'optional' => true, 'placeholder' => "DATABASE_URL=mysql://user:pass@localhost/db\nAPI_KEY=...",
                'hint' => 'One NAME=value per line. PORT is set for you.',
                'attrs' => ['autocomplete' => 'off', 'spellcheck' => 'false', 'autocapitalize' => 'off'],
            ]) ?>
            <button type="submit" class="btn btn-primary btn-block"><?= icon('plus') ?>Create app</button>
            <p class="hint">Your app must listen on <code>process.env.PORT</code>. Upload its files with the File Manager or SFTP, then run npm install from its page.</p>
        </form>
        <?php endif; ?>
    </section>
</div>
