<?php

/**
 * Turns a project's deploy/project.json into bash assignments the server scripts can source.
 *
 *   php manifest.php <project.json>      prints  APP_NAME='…'  SHARED_DIRS=('storage' …)  …
 *
 * Every value is single-quoted, so nothing in the file can run as shell code. Unknown keys
 * are ignored; missing keys get the defaults below. Exits 1 with a message on a broken file.
 */

declare(strict_types=1);

$file = $argv[1] ?? '';
if ($file === '' || ! is_readable($file)) {
    fwrite(STDERR, "project file not found: {$file}\n");
    exit(1);
}

try {
    $p = json_decode((string) file_get_contents($file), true, 32, JSON_THROW_ON_ERROR);
} catch (JsonException $e) {
    fwrite(STDERR, "{$file} is not valid JSON: {$e->getMessage()}\n");
    exit(1);
}
if (! is_array($p) || ! isset($p['app']) || ! preg_match('/^[a-z0-9][a-z0-9._-]{0,40}$/', (string) $p['app'])) {
    fwrite(STDERR, "{$file}: \"app\" is required (lower-case letters, digits, . _ -)\n");
    exit(1);
}

$hooks = (array) ($p['hooks'] ?? []);
$defaults = [
    'app' => '',
    'php_min' => '8.3.0',
    'php_extensions' => ['bcmath', 'ctype', 'curl', 'dom', 'fileinfo', 'mbstring', 'openssl', 'pdo_mysql', 'tokenizer', 'xml'],
    'php_extensions_optional' => ['gd', 'intl', 'zip'],
    'php_memory_limit' => '',
    'php_functions' => ['proc_open', 'proc_close', 'escapeshellarg', 'symlink', 'putenv'],
    'shared_dirs' => ['storage'],
    'shared_files' => ['.env'],
    'writable_dirs' => ['bootstrap/cache'],
    'remove_files' => [],
    'env_required' => ['APP_KEY', 'APP_URL', 'DB_DATABASE', 'DB_USERNAME'],
    'env_add' => [],
    'env_example' => 'deploy/env.example',
    'health_path' => '/up',
    'keep_releases' => 5,
    'keep_backups' => 14,
    'backup_hour' => 2,
    'scheduler' => 'schedule:run',
    'queue' => '',
    'maintenance' => 'pending',
    'artisan_allowed' => ['about', 'migrate:status', 'optimize:clear', 'optimize', 'queue:restart', 'storage:link'],
];
$p += $defaults;

$out = [];
$scalar = static function (string $name, mixed $value) use (&$out): void {
    $out[] = $name.'='.q((string) $value);
};
$list = static function (string $name, mixed $values) use (&$out, $file): void {
    if (! is_array($values) || array_is_list($values) === false) {
        fwrite(STDERR, "{$file}: {$name} must be a list\n");
        exit(1);
    }
    $out[] = $name.'=('.implode(' ', array_map(static fn ($v) => q((string) $v), $values)).')';
};

foreach (['shared_dirs', 'shared_files', 'writable_dirs', 'remove_files'] as $key) {
    foreach ((array) $p[$key] as $path) {
        if (! is_string($path) || $path === '' || str_starts_with($path, '/') || str_contains($path, '..')) {
            fwrite(STDERR, "{$file}: {$key} entries must be paths inside the project ({$path})\n");
            exit(1);
        }
    }
}

if (! preg_match('/^(|-1|[1-9][0-9]*[KMG]?)$/', (string) $p['php_memory_limit'])) {
    fwrite(STDERR, "{$file}: php_memory_limit must look like 512M, 1G or -1\n");
    exit(1);
}

$scalar('APP_NAME', $p['app']);
$scalar('PHP_MEMORY_LIMIT', $p['php_memory_limit']);
$scalar('PHP_MIN', $p['php_min']);
$list('PHP_EXTENSIONS', $p['php_extensions']);
$list('PHP_EXTENSIONS_OPTIONAL', $p['php_extensions_optional']);
$list('PHP_FUNCTIONS', $p['php_functions']);
$list('SHARED_DIRS', $p['shared_dirs']);
$list('SHARED_FILES', $p['shared_files']);
$list('WRITABLE_DIRS', $p['writable_dirs']);
$list('REMOVE_FILES', $p['remove_files']);
$list('ENV_REQUIRED', $p['env_required']);
$scalar('ENV_EXAMPLE', $p['env_example']);
$scalar('HEALTH_PATH', $p['health_path']);
$scalar('KEEP_RELEASES', max(2, (int) $p['keep_releases']));
$scalar('KEEP_BACKUPS', max(1, (int) $p['keep_backups']));
$scalar('BACKUP_HOUR', $p['backup_hour'] === null || $p['backup_hour'] === '' ? '' : (int) $p['backup_hour']);
$scalar('SCHEDULER', $p['scheduler']);
$scalar('QUEUE', $p['queue']);
$scalar('MAINTENANCE', in_array($p['maintenance'], ['always', 'pending', 'never'], true) ? $p['maintenance'] : 'pending');
$list('ARTISAN_ALLOWED', $p['artisan_allowed']);

// env_add: KEY => value, added to shared/.env only when the key is absent.
$envAdd = (array) $p['env_add'];
$keys = [];
$vals = [];
foreach ($envAdd as $k => $v) {
    if (! preg_match('/^[A-Z][A-Z0-9_]*$/', (string) $k)) {
        fwrite(STDERR, "{$file}: env_add key {$k} is not an environment variable name\n");
        exit(1);
    }
    $keys[] = (string) $k;
    $vals[] = is_bool($v) ? ($v ? 'true' : 'false') : (string) $v;
}
$list('ENV_ADD_KEYS', $keys);
$list('ENV_ADD_VALUES', $vals);

// Hooks: lists of artisan commands (a leading "!" runs a shell command instead).
foreach (['install', 'before', 'migrate', 'after_migrate', 'after', 'after_switch'] as $stage) {
    $list('HOOK_'.strtoupper($stage), array_values((array) ($hooks[$stage] ?? match ($stage) {
        'migrate' => ['migrate --force'],
        'install' => ['migrate --force'],
        'after' => ['storage:link --force', 'optimize'],
        'after_switch' => ['queue:restart'],
        default => [],
    })));
}

// Once hooks: run a single time per server, remembered in shared/.deploy-once.
$once = (array) ($hooks['once'] ?? []);
$onceIds = [];
$onceCmds = [];
foreach ($once as $id => $commands) {
    if (! preg_match('/^[A-Za-z0-9._-]+$/', (string) $id)) {
        fwrite(STDERR, "{$file}: hooks.once name {$id} may only use letters, digits, . _ -\n");
        exit(1);
    }
    foreach ((array) $commands as $command) {
        $onceIds[] = (string) $id;
        $onceCmds[] = (string) $command;
    }
}
$list('HOOK_ONCE_IDS', $onceIds);
$list('HOOK_ONCE_CMDS', $onceCmds);

echo implode("\n", $out), "\n";

function q(string $value): string
{
    if (preg_match('/[\x00-\x08\x0a-\x1f]/', $value)) {
        fwrite(STDERR, "control characters are not allowed in project values\n");
        exit(1);
    }

    return "'".str_replace("'", "'\\''", $value)."'";
}
