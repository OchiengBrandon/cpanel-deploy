<?php
// Fills tables with FK-consistent rows: php fill.php db table:count ...
$pdo = new PDO('mysql:unix_socket=/run/mysqld/mysqld.sock;dbname='.$argv[1], 'root', '', [PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION]);
$fks = [];
foreach ($pdo->query("select table_name,column_name,referenced_table_name from information_schema.key_column_usage where table_schema=database() and referenced_table_name is not null") as $r) {
    $fks[$r['table_name']][$r['column_name']] = $r['referenced_table_name'];
}
foreach (array_slice($argv, 2) as $spec) {
    [$table, $n] = explode(':', $spec);
    $cols = $pdo->query("select * from information_schema.columns where table_schema=database() and table_name='$table' order by ordinal_position")->fetchAll(PDO::FETCH_ASSOC);
    for ($i = 1; $i <= $n; $i++) {
        $row = [];
        foreach ($cols as $c) {
            $name = $c['COLUMN_NAME'];
            if ($c['EXTRA'] === 'auto_increment' || str_contains($c['EXTRA'], 'GENERATED')) continue;
            $type = $c['DATA_TYPE'];
            if (isset($fks[$table][$name])) {
                $ref = $fks[$table][$name];
                $ids = $pdo->query("select id from `$ref` order by id")->fetchAll(PDO::FETCH_COLUMN);
                if (!$ids) { if ($c['IS_NULLABLE'] === 'YES') continue; die("no rows in $ref for $table.$name\n"); }
                $row[$name] = $name === 'tenant_id' ? 1 : $ids[$i % count($ids)];
                continue;
            }
            if ($c['IS_NULLABLE'] === 'YES' && !in_array($name, ['email','phone','name','amount','total','description'])) continue;
            if ($c['COLUMN_DEFAULT'] !== null && $c['IS_NULLABLE'] === 'NO' && !in_array($name, ['status'])) continue;
            $u = $table.'-'.$i.'-'.bin2hex(random_bytes(3));
            $row[$name] = match (true) {
                $type === 'enum' => trim(explode(',', substr($c['COLUMN_TYPE'], 5, -1))[0], "'"),
                in_array($type, ['int','bigint','smallint','tinyint','mediumint']) => $i % 3 + 1,
                in_array($type, ['decimal','double','float']) => 100 * $i + 0.5,
                in_array($type, ['date']) => date('Y-m-d'),
                in_array($type, ['datetime','timestamp']) => date('Y-m-d H:i:s'),
                $type === 'year' => 2026,
                $type === 'json' => '{"seed":'.$i.'}',
                $name === 'email' => "$u@example.test",
                default => substr("$u ".($name), 0, (int) ($c['CHARACTER_MAXIMUM_LENGTH'] ?: 60)),
            };
        }
        $sql = "insert into `$table` (`".implode('`,`', array_keys($row))."`) values (".implode(',', array_fill(0, count($row), '?')).")";
        $pdo->prepare($sql)->execute(array_values($row));
    }
    echo "$table +$n\n";
}
