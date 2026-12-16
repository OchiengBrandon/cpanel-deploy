#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2088 # ok/warn/bad/log always succeed; "~/" and "$" in messages are meant literally
# cpanel-deploy self-tests. Needs bash and PHP 8.1+. With MYSQL_TEST_DSN set (a database that
# may be emptied), also runs backup/restore round trips. With pwsh on PATH, also parses deploy.ps1.
#
#   tests/run.sh
#   MYSQL_TEST_ENV=/path/to/test.env tests/run.sh     (.env with DB_* for a throw-away database;
#                                                      plain values, no quotes: the helpers read it simply)
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PHP="${PHP_BIN:-php}"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }
check() { local name="$1"; shift; if "$@" >/tmp/cpd-test.out 2>&1; then ok "$name"; else bad "$name"; sed 's/^/        /' /tmp/cpd-test.out | head -20; fi; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT

echo "syntax"
for f in "$HERE"/server/*.sh; do check "bash -n $(basename "$f")" bash -n "$f"; done
for f in "$HERE"/server/*.php "$HERE"/bin/cpanel-deploy; do check "php -l $(basename "$f")" "$PHP" -l "$f"; done
if command -v shellcheck >/dev/null; then
  check "shellcheck finds nothing" shellcheck "$HERE"/server/*.sh "$HERE"/install.sh "$HERE"/tests/run.sh
fi
check "no Windows line endings in server/" bash -c "! grep -l \$'\r' '$HERE'/server/*"
if command -v pwsh >/dev/null; then
  for f in client/deploy.ps1 install.ps1; do
    check "PowerShell parses $f" pwsh -NoProfile -Command "\$e=\$null; [void][Management.Automation.Language.Parser]::ParseFile('$HERE/$f',[ref]\$null,[ref]\$e); if (\$e) { \$e; exit 1 }"
  done
fi

echo "project file"
sed 's/CHANGE-app-name/demo/' "$HERE/templates/project.json" > "$T/template.json"
check "template parses once named" "$PHP" "$HERE/server/manifest.php" "$T/template.json"
check "template's placeholder name is refused" bash -c "! '$PHP' '$HERE/server/manifest.php' '$HERE/templates/project.json'"
cat > "$T/p.json" <<'J'
{"app":"demo","shared_dirs":["storage","public/uploads"],"env_add":{"BRAND":"It's $(rm -rf /)"},
 "hooks":{"once":{"v2-roles":["permissions:sync --reset"]},"migrate":["migrate --force"]}}
J
out="$("$PHP" "$HERE/server/manifest.php" "$T/p.json")"
check "values are quoted, never run" bash -c "eval \"\$1\"; [[ \"\${ENV_ADD_VALUES[0]}\" == 'It'\"'\"'s \$(rm -rf /)' ]]" _ "$out"
check "defaults fill missing keys" bash -c "eval \"\$1\"; [[ \$KEEP_RELEASES == 5 && \${HOOK_AFTER[1]} == optimize ]]" _ "$out"
check "once hooks keep their name" bash -c "eval \"\$1\"; [[ \${HOOK_ONCE_IDS[0]} == v2-roles ]]" _ "$out"
echo '{"app":"Bad Name"}' > "$T/bad.json";            check "bad app name refused" bash -c "! '$PHP' '$HERE/server/manifest.php' '$T/bad.json'"
echo '{"app":"x","shared_dirs":["../etc"]}' > "$T/b2.json"; check "paths outside the project refused" bash -c "! '$PHP' '$HERE/server/manifest.php' '$T/b2.json'"
echo '{"app":"x",' > "$T/b3.json";                    check "broken JSON refused" bash -c "! '$PHP' '$HERE/server/manifest.php' '$T/b3.json'"

echo ".env reading"
cat > "$T/.env" <<'E'
DB_HOST=db.local
DB_DATABASE=shop # comment
DB_USERNAME="user"
DB_PASSWORD="p@ss\"word #1"
E
cnf="$("$PHP" "$HERE/server/db.php" mycnf "$T/.env")"
check "quoted password with quote and #" grep -qF 'password="p@ss\"word #1"' <<< "$cnf"
check "host passed through" grep -qF 'host="db.local"' <<< "$cnf"

echo ".env saved on Windows (CRLF)"
mkdir -p "$T/crlf/shared"
printf 'APP_URL="https://shop.test"\r\nDB_DATABASE=acct_shop\r\nDB_PASSWORD=pw\r\n' > "$T/crlf/shared/.env"
check "db.php ignores the CR" bash -c "'$PHP' '$HERE/server/db.php' mycnf '$T/crlf/shared/.env' | grep -qx 'password=\"pw\"'"
lib="$(sed '/^main "\$@"/,$d' "$HERE/server/activate.sh")"
check "env_value drops the CR" bash -c "APP_ROOT='$T/crlf'; eval \"\$1\"; [[ \"\$(env_value DB_DATABASE)\" == acct_shop && \"\$(env_value APP_URL)\" == https://shop.test ]]" _ "$lib"

echo "backup files"
printf 'SELECT 1;\n-- dump complete\n' | gzip > "$T/good.sql.gz"
printf 'SELECT 1;\n' | gzip > "$T/cut.sql.gz"
check "complete backup accepted" "$PHP" "$HERE/server/db.php" check - "$T/good.sql.gz"
check "cut-off backup refused" bash -c "! '$PHP' '$HERE/server/db.php' check - '$T/cut.sql.gz'"

if [[ -n "${MYSQL_TEST_ENV:-}" ]]; then
  echo "database round trip (MYSQL_TEST_ENV)"
  E="$MYSQL_TEST_ENV"
  "$PHP" -r '
    $e = []; foreach (file($argv[1], FILE_IGNORE_NEW_LINES) as $l) if (preg_match("/^([A-Z_]+)=\"?(.*?)\"?$/", $l, $m)) $e[$m[1]] = $m[2];
    $p = new PDO("mysql:host={$e["DB_HOST"]};dbname={$e["DB_DATABASE"]}", $e["DB_USERNAME"], $e["DB_PASSWORD"] ?? "");
    $p->exec("SET FOREIGN_KEY_CHECKS=0"); foreach ($p->query("SHOW TABLES")->fetchAll(PDO::FETCH_COLUMN) as $t) $p->exec("DROP TABLE `$t`");
    $p->exec("CREATE TABLE a (id INT PRIMARY KEY AUTO_INCREMENT, s TEXT, b BLOB, n DECIMAL(10,2) NULL, j JSON NULL)");
    $p->exec("CREATE TABLE c (id INT PRIMARY KEY, a_id INT, FOREIGN KEY (a_id) REFERENCES a(id))");
    $s = $p->prepare("INSERT INTO a (s,b,n,j) VALUES (?,?,?,?)");
    for ($i = 0; $i < 1200; $i++) $s->execute(["row $i; it'"'"'s \"q\" \\ ;\n-- not a comment", random_bytes(20), $i % 7 ? $i / 3 : null, json_encode(["i" => $i])]);
    $p->exec("INSERT INTO c VALUES (1, 5)");
  ' "$E"
  sum() { "$PHP" -r '$e=[]; foreach (file($argv[1], FILE_IGNORE_NEW_LINES) as $l) if (preg_match("/^([A-Z_]+)=\"?(.*?)\"?$/", $l, $m)) $e[$m[1]]=$m[2];
    $p=new PDO("mysql:host={$e["DB_HOST"]};dbname={$e["DB_DATABASE"]}", $e["DB_USERNAME"], $e["DB_PASSWORD"] ?? "");
    echo md5(json_encode($p->query("SELECT * FROM a ORDER BY id")->fetchAll(PDO::FETCH_NUM))), count($p->query("SHOW TABLES")->fetchAll());' "$E"; }
  before="$(sum)"
  [[ "$before" =~ ^[0-9a-f]{32}2$ ]] || { bad "test database not reachable ($before)"; echo "$pass passed, $fail failed"; exit 1; }
  check "PHP dump" "$PHP" "$HERE/server/db.php" dump "$E" "$T/rt.sql.gz"
  "$PHP" -r '$e=[]; foreach (file($argv[1], FILE_IGNORE_NEW_LINES) as $l) if (preg_match("/^([A-Z_]+)=\"?(.*?)\"?$/", $l, $m)) $e[$m[1]]=$m[2];
    $p=new PDO("mysql:host={$e["DB_HOST"]};dbname={$e["DB_DATABASE"]}", $e["DB_USERNAME"], $e["DB_PASSWORD"] ?? "");
    $p->exec("DELETE FROM c"); $p->exec("DELETE FROM a WHERE id < 100"); $p->exec("CREATE TABLE newer (id INT)");' "$E"
  check "PHP restore" "$PHP" "$HERE/server/db.php" restore "$E" "$T/rt.sql.gz"
  check "every row and table back, newer tables gone" test "$before" == "$(sum)"
fi

echo
echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
