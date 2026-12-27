<?php
declare(strict_types=1);

/** cPanel > Node.js Apps (NodeAppService has the rules). */
final class NodeAppController
{
    public static function index(): void
    {
        $me = self::guard();
        $apps = NodeAppService::forUser((int) $me['id']);
        foreach ($apps as &$a) {
            $a['state'] = NodeAppService::state($a);
        }
        unset($a);
        View::render('cpanel/nodejs', [
            'title' => 'Node.js Apps',
            'apps' => $apps,
            'domains' => self::domains((int) $me['id']),
            'versions' => NodeAppService::versions(),
            'defaultVersion' => NodeAppService::defaultVersion(),
            'limit' => NodeAppService::limit((int) $me['id']),
            'memoryMb' => NodeAppService::memoryMb((int) $me['id']),
        ], 'cpanel');
    }

    public static function show(array $params): void
    {
        $me = self::guard();
        $app = self::app($params, $me);
        $app['state'] = NodeAppService::state($app);
        View::render('cpanel/nodejs_app', [
            'title' => 'Node.js app · ' . $app['domain_name'] . $app['url_path'],
            'app' => $app,
            'domains' => self::domains((int) $me['id']),
            'versions' => NodeAppService::versions(),
            'log' => NodeAppService::tail(NodeAppService::logFile($app)),
            'npmLog' => NodeAppService::tail(NodeAppService::npmLogFile($app)),
            'npmState' => NodeAppService::npmState($app),
            'scripts' => NodeAppService::scripts($app),
            'memoryMb' => NodeAppService::memoryMb((int) $me['id']),
        ], 'cpanel');
    }

    public static function store(): void
    {
        $me = self::guard();
        Csrf::requireValid();
        try {
            $id = NodeAppService::create($me, $_POST);
            Flash::ok('Node.js app created. It starts within a few seconds; run npm install if it has dependencies.');
            self::back("/cpanel/nodejs/$id");
        } catch (InvalidArgumentException $e) {
            Flash::error($e->getMessage());
        } catch (Throwable $e) {
            error_log('node app create: ' . $e->getMessage());
            Flash::error($e instanceof RuntimeException ? $e->getMessage() : 'The app could not be created. Please try again.');
        }
        self::back('/cpanel/nodejs#add-app');
    }

    public static function update(array $params): void
    {
        $me = self::guard();
        Csrf::requireValid();
        $app = self::app($params, $me);
        try {
            NodeAppService::update($me, $app, $_POST);
            Flash::ok('Saved. The app restarts with the new settings within a few seconds.');
        } catch (InvalidArgumentException $e) {
            Flash::error($e->getMessage());
        } catch (Throwable $e) {
            error_log('node app update: ' . $e->getMessage());
            Flash::error('The app could not be saved. Please try again.');
        }
        self::back("/cpanel/nodejs/{$app['id']}");
    }

    public static function start(array $params): void
    {
        self::action($params, function (array $app): void {
            NodeAppService::setEnabled($app, true);
            Flash::ok('Starting - the site is served by the app within a few seconds.');
        });
    }

    public static function stop(array $params): void
    {
        self::action($params, function (array $app): void {
            NodeAppService::setEnabled($app, false);
            Flash::ok($app['url_path'] === '' ? 'Stopped. The site is served from its folder again (PHP and files).' : 'Stopped. ' . $app['url_path'] . ' is served from the site\'s folder again.');
        });
    }

    public static function restart(array $params): void
    {
        self::action($params, function (array $app): void {
            if ((int) $app['enabled'] !== 1) {
                Flash::error('The app is stopped - start it instead.');
                return;
            }
            NodeAppService::restart($app);
            Flash::ok('Restarting within a few seconds.');
        });
    }

    public static function npm(array $params): void
    {
        self::action($params, function (array $app): void {
            NodeAppService::npmInstall($app);
            Flash::ok('npm install starts within a few seconds - its output appears below. Restart the app when it has finished.');
        }, '#npm');
    }

    public static function npmRun(array $params): void
    {
        self::action($params, function (array $app): void {
            $script = (string) ($_POST['script'] ?? '');
            try {
                NodeAppService::npmRun($app, $script);
                Flash::ok("npm run $script starts within a few seconds - its output appears below. Restart the app when it has finished.");
            } catch (InvalidArgumentException $e) {
                Flash::error($e->getMessage());
            }
        }, '#npm');
    }

    public static function destroy(array $params): void
    {
        $me = self::guard();
        Csrf::requireValid();
        $app = self::app($params, $me);
        try {
            NodeAppService::delete($app);
            Flash::ok('Node.js app deleted. Its files were left in ' . $app['app_root'] . '.');
        } catch (Throwable $e) {
            error_log('node app delete: ' . $e->getMessage());
            Flash::error('The app could not be deleted. Please try again.');
        }
        self::back('/cpanel/nodejs');
    }

    private static function action(array $params, callable $fn, string $anchor = ''): never
    {
        $me = self::guard();
        Csrf::requireValid();
        $app = self::app($params, $me);
        try {
            $fn($app);
        } catch (Throwable $e) {
            error_log('node app action: ' . $e->getMessage());
            Flash::error('That didn\'t work. Please try again.');
        }
        self::back("/cpanel/nodejs/{$app['id']}$anchor");
    }

    /** @return array<string,mixed> the signed-in hosting account */
    private static function guard(): array
    {
        Auth::requireRole(['user']);
        Features::require('nodejs', '/cpanel/nodejs');
        return Auth::user();
    }

    private static function app(array $params, array $me): array
    {
        $app = NodeAppService::find((int) ($params['id'] ?? 0), (int) $me['id']);
        if (!$app) {
            Flash::error('Node.js app not found.');
            self::back('/cpanel/nodejs');
        }
        return $app;
    }

    /** @return list<array<string,mixed>> id, domain_name, docroot */
    private static function domains(int $userId): array
    {
        $d = Database::app()->prepare('SELECT id, domain_name FROM domains WHERE user_id = ? ORDER BY domain_name');
        $d->execute([$userId]);
        return $d->fetchAll();
    }

    private static function back(string $to): never
    {
        header('Location: ' . $to);
        exit;
    }
}
