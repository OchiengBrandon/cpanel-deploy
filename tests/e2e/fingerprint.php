<?php
// php fingerprint.php db save|compare file : md5 of every original column, per table
$pdo = new PDO('mysql:unix_socket=/run/mysqld/mysqld.sock;dbname='.$argv[1], 'root', '');
$file = $argv[3];
if ($argv[2] === 'save') {
    $out = [];
    foreach ($pdo->query('show tables')->fetchAll(PDO::FETCH_COLUMN) as $t) {
        $cols = $pdo->query("select column_name from information_schema.columns where table_schema=database() and table_name='$t' order by ordinal_position")->fetchAll(PDO::FETCH_COLUMN);
        $out[$t] = $cols;
    }
    file_put_contents($file.'.cols', json_encode($out));
}
$cols = json_decode(file_get_contents($file.'.cols'), true);
$res = [];
$renamed = ['document_templates' => 'legacy_document_templates']; // kept on purpose by the new migration
foreach ($cols as $t => $c) {
    if ($argv[2] === 'compare' && isset($renamed[$t])) { $orig = $t; $t = $renamed[$t]; }
    $exists = $pdo->query("select count(*) from information_schema.tables where table_schema=database() and table_name='$t'")->fetchColumn();
    if (!$exists) { $res[$orig ?? $t] = "MISSING"; unset($orig); continue; }
    $list = implode(',', array_map(fn($x) => "`$x`", $c));
    $order = in_array('id', $c) ? 'order by id' : 'order by 1';
    $h = hash_init('md5'); $n = 0;
    foreach ($pdo->query("select $list from `$t` $order", PDO::FETCH_NUM) as $r) { hash_update($h, json_encode($r)); $n++; }
    $res[$orig ?? $t] = "$n ".hash_final($h);
    unset($orig);
}
if ($argv[2] === 'save') { file_put_contents($file, json_encode($res, JSON_PRETTY_PRINT)); echo count($res)," tables saved\n"; exit; }
$before = json_decode(file_get_contents($file), true); $bad = 0;
foreach ($before as $t => $v) { if (($res[$t] ?? '') !== $v) { echo "CHANGED $t: before $v, after ".($res[$t] ?? '-')."\n"; $bad++; } }
echo $bad ? "$bad tables differ\n" : "all ".count($before)." original tables: every row and column unchanged\n";
exit($bad ? 1 : 0);
