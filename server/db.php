<?php

/**
 * Database backup and restore for hosts where mysqldump / mysql cannot be used.
 *
 *   php db.php dump    <.env> <out.sql.gz>   every table: structure, then rows in batches
 *   php db.php restore <.env> <in.sql.gz>    runs a dump made by this script or by mysqldump
 *   php db.php ping    <.env>                prints OK when the database answers
 *   php db.php tables  <.env>                prints how many tables the database has, and
 *                                            "migrations" when Laravel's migrations table is there
 *   php db.php mycnf   <.env>                prints a [client] option file for mysqldump / mysql
 *   php db.php check   - <file.sql.gz>       exits 0 when the file is a complete backup
 *   php db.php drop-all <.env>               drops every table and view (a restore starts with it,
 *                                            so tables the backup does not have are not left over)
 *
 * Reads DB_HOST, DB_PORT, DB_DATABASE, DB_USERNAME, DB_PASSWORD (and DB_SOCKET) from the .env.
 * MySQL and MariaDB only. Writes to <out>.part and renames, so a cut-off dump is never mistaken
 * for a whole one. The dump ends with a "-- dump complete" line that restore checks for.
 */

declare(strict_types=1);

const BATCH_ROWS = 500;
const COMPLETE_MARK = '-- dump complete';

[$self, $action, $envFile, $path] = $argv + [null, '', '', ''];

try {
    if ($action === 'check') {
        exit(ends_complete($path) ? 0 : 1);
    }
    $env = read_env($envFile);
    if ($action === 'mycnf') {
        echo mycnf($env);
        exit(0);
    }
    $pdo = connect($env);

    match ($action) {
        'ping' => print("OK\n"),
        'tables' => tables($pdo),
        'dump' => dump($pdo, $env['DB_DATABASE'], $path),
        'restore' => restore($pdo, $path),
        'drop-all' => drop_all($pdo),
        default => throw new InvalidArgumentException('usage: php db.php dump|restore|ping|tables|mycnf|check <.env> [file]'),
    };
} catch (Throwable $e) {
    fwrite(STDERR, $e->getMessage()."\n");
    exit(1);
}

/** @return array<string, string> */
function read_env(string $file): array
{
    if (! is_readable($file)) {
        throw new RuntimeException("cannot read {$file}");
    }
    $env = [];
    foreach (file($file, FILE_IGNORE_NEW_LINES) ?: [] as $line) {
        if (! preg_match('/^\s*(?:export\s+)?([A-Z0-9_]+)\s*=\s*(.*)$/', $line, $m)) {
            continue;
        }
        $value = trim($m[2]);
        if ($value !== '' && ($value[0] === '"' || $value[0] === "'")) {
            $quote = $value[0];
            $end = strrpos($value, $quote);
            $value = $end > 0 ? substr($value, 1, $end - 1) : substr($value, 1);
            if ($quote === '"') {
                $value = str_replace(['\\"', '\\\\'], ['"', '\\'], $value);
            }
        } else {
            $value = preg_replace('/\s+#.*$/', '', $value) ?? $value;
        }
        $env[$m[1]] = $value;
    }
    if (($env['DB_DATABASE'] ?? '') === '') {
        throw new RuntimeException("DB_DATABASE is empty in {$file}");
    }

    return $env;
}

/** @param array<string, string> $env */
function connect(array $env): PDO
{
    $dsn = ($env['DB_SOCKET'] ?? '') !== ''
        ? sprintf('mysql:unix_socket=%s;dbname=%s;charset=utf8mb4', $env['DB_SOCKET'], $env['DB_DATABASE'])
        : sprintf('mysql:host=%s;port=%s;dbname=%s;charset=utf8mb4', $env['DB_HOST'] ?? 'localhost', $env['DB_PORT'] ?? '3306', $env['DB_DATABASE']);

    return new PDO($dsn, $env['DB_USERNAME'] ?? '', $env['DB_PASSWORD'] ?? '', [
        PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,
        PDO::ATTR_TIMEOUT => 10,
        PDO::MYSQL_ATTR_USE_BUFFERED_QUERY => false,
    ]);
}

function tables(PDO $pdo): void
{
    $names = $pdo->query('SHOW TABLES')->fetchAll(PDO::FETCH_COLUMN);
    echo count($names), in_array('migrations', $names, true) ? ' migrations' : '', "\n";
}

/** @param array<string, string> $env */
function mycnf(array $env): string
{
    $q = static fn (string $v): string => '"'.str_replace(['\\', '"'], ['\\\\', '\\"'], $v).'"';
    $lines = ['[client]', 'user='.$q($env['DB_USERNAME'] ?? ''), 'password='.$q($env['DB_PASSWORD'] ?? '')];
    if (($env['DB_SOCKET'] ?? '') !== '') {
        $lines[] = 'socket='.$q($env['DB_SOCKET']);
    } else {
        $lines[] = 'host='.$q($env['DB_HOST'] ?? 'localhost');
        $lines[] = 'port='.(int) ($env['DB_PORT'] ?? 3306);
    }

    return implode("\n", $lines)."\n";
}

function dump(PDO $pdo, string $database, string $path): void
{
    if ($path === '') {
        throw new InvalidArgumentException('dump needs an output file');
    }
    $part = $path.'.part';
    $gz = gzopen($part, 'wb6');
    if ($gz === false) {
        throw new RuntimeException("cannot write {$part}");
    }
    $w = static function (string $s) use ($gz): void {
        if (gzwrite($gz, $s) === false) {
            throw new RuntimeException('write failed (disk full?)');
        }
    };

    $w("-- database {$database}, ".gmdate('Y-m-d H:i:s')." UTC\n");
    $w("SET NAMES utf8mb4;\nSET FOREIGN_KEY_CHECKS=0;\nSET UNIQUE_CHECKS=0;\nSET SQL_MODE='NO_AUTO_VALUE_ON_ZERO';\n\n");

    $pdo->exec('SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ');
    $pdo->exec('START TRANSACTION WITH CONSISTENT SNAPSHOT');

    $tables = [];
    $views = [];
    foreach ($pdo->query('SHOW FULL TABLES')->fetchAll(PDO::FETCH_NUM) as [$name, $type]) {
        $type === 'VIEW' ? $views[] = $name : $tables[] = $name;
    }

    foreach ($tables as $table) {
        $create = $pdo->query('SHOW CREATE TABLE '.ident($table))->fetch(PDO::FETCH_NUM)[1];
        $w('DROP TABLE IF EXISTS '.ident($table).";\n{$create};\n");

        $columns = [];
        $binary = [];
        foreach ($pdo->query('SHOW COLUMNS FROM '.ident($table))->fetchAll(PDO::FETCH_ASSOC) as $col) {
            $generated = str_contains(strtolower((string) $col['Extra']), 'generated');
            if ($generated) {
                continue;
            }
            $columns[] = $col['Field'];
            $binary[$col['Field']] = (bool) preg_match('/blob|binary/i', (string) $col['Type']);
        }
        if ($columns === []) {
            continue;
        }
        $list = implode(',', array_map('ident', $columns));
        $stmt = $pdo->query("SELECT {$list} FROM ".ident($table));
        $rows = [];
        while (($row = $stmt->fetch(PDO::FETCH_ASSOC)) !== false) {
            $values = [];
            foreach ($row as $field => $value) {
                $values[] = match (true) {
                    $value === null => 'NULL',
                    $binary[$field] => '0x'.bin2hex((string) $value),
                    default => $pdo->quote((string) $value),
                };
            }
            $rows[] = '('.implode(',', $values).')';
            if (count($rows) >= BATCH_ROWS) {
                $w('INSERT INTO '.ident($table)." ({$list}) VALUES\n".implode(",\n", $rows).";\n");
                $rows = [];
            }
        }
        $stmt->closeCursor();
        if ($rows !== []) {
            $w('INSERT INTO '.ident($table)." ({$list}) VALUES\n".implode(",\n", $rows).";\n");
        }
        $w("\n");
    }

    foreach ($views as $view) {
        $create = $pdo->query('SHOW CREATE VIEW '.ident($view))->fetch(PDO::FETCH_NUM)[1];
        $create = preg_replace('/DEFINER=`[^`]*`@`[^`]*`\s*/', '', $create) ?? $create;
        $w('DROP VIEW IF EXISTS '.ident($view).";\n{$create};\n");
    }

    $pdo->exec('COMMIT');
    $w("\nSET FOREIGN_KEY_CHECKS=1;\nSET UNIQUE_CHECKS=1;\n".COMPLETE_MARK."\n");
    gzclose($gz);
    if (! rename($part, $path)) {
        throw new RuntimeException("cannot rename {$part}");
    }
    echo 'OK '.basename($path).' '.count($tables)." tables\n";
}

function drop_all(PDO $pdo): void
{
    $pdo->setAttribute(PDO::MYSQL_ATTR_USE_BUFFERED_QUERY, true);
    $pdo->exec('SET FOREIGN_KEY_CHECKS=0');
    $n = 0;
    foreach ($pdo->query('SHOW FULL TABLES')->fetchAll(PDO::FETCH_NUM) as [$name, $type]) {
        $pdo->exec(($type === 'VIEW' ? 'DROP VIEW IF EXISTS ' : 'DROP TABLE IF EXISTS ').ident($name));
        $n++;
    }
    $pdo->exec('SET FOREIGN_KEY_CHECKS=1');
    echo "OK dropped {$n} tables\n";
}

function restore(PDO $pdo, string $path): void
{
    if (! is_readable($path)) {
        throw new RuntimeException("cannot read {$path}");
    }
    if (! ends_complete($path)) {
        throw new RuntimeException(basename($path).' is not a complete backup (no end marker); nothing was changed');
    }
    drop_all($pdo);

    $gz = gzopen($path, 'rb');
    $pdo->setAttribute(PDO::MYSQL_ATTR_USE_BUFFERED_QUERY, true);
    $statement = '';
    $count = 0;
    $delimiter = ';';
    while (($line = gzgets($gz)) !== false) {
        $trim = rtrim($line, "\r\n");
        if ($statement === '' && ($trim === '' || str_starts_with($trim, '-- ') || $trim === '--')) {
            continue;
        }
        if ($statement === '' && preg_match('/^DELIMITER\s+(\S+)/i', $trim, $m)) {
            $delimiter = $m[1];

            continue;
        }
        $statement .= $line;
        if (str_ends_with(rtrim($trim), $delimiter) && in_string_balance($statement)) {
            $sql = substr(rtrim($statement), 0, -strlen($delimiter));
            if (trim($sql) !== '' && ! preg_match('#^/\*!\d+\s+SET\s+@OLD_#', ltrim($sql))) {
                $pdo->exec($sql);
                $count++;
            }
            $statement = '';
        }
    }
    gzclose($gz);
    if (trim($statement) !== '') {
        $pdo->exec($statement);
        $count++;
    }
    echo "OK restored ".basename($path)." ({$count} statements)\n";
}

/** True when the statement has no open quote, so a ";" at the end really ends it. */
function in_string_balance(string $sql): bool
{
    $open = null;
    $len = strlen($sql);
    for ($i = 0; $i < $len; $i++) {
        $c = $sql[$i];
        if ($open !== null) {
            if ($c === '\\') {
                $i++;
            } elseif ($c === $open) {
                if ($i + 1 < $len && $sql[$i + 1] === $open) {
                    $i++;
                } else {
                    $open = null;
                }
            }
        } elseif ($c === "'" || $c === '"' || $c === '`') {
            $open = $c;
        }
    }

    return $open === null;
}

function ends_complete(string $path): bool
{
    $gz = gzopen($path, 'rb');
    if ($gz === false) {
        return false;
    }
    $tail = '';
    while (! gzeof($gz)) {
        $tail = substr($tail.gzread($gz, 65536), -4096);
    }
    gzclose($gz);

    // ours, or mysqldump's own end line
    return str_contains($tail, COMPLETE_MARK) || str_contains($tail, '-- Dump completed');
}

function ident(string $name): string
{
    return '`'.str_replace('`', '``', $name).'`';
}
