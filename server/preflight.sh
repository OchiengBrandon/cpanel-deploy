#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2088 # ok/warn/bad/log always succeed; "~/" and "$" in messages are meant literally
# cpanel-deploy server checks. Run by cron.sh before every deploy (MODE=deploy) and on request
# (deploy.ps1 -Check, MODE=check). One line per check; exits 1 when a [FAIL] is found.
#
# Environment: PHP_BIN, APP_ROOT, DOCROOT (under $HOME), LEGACY (old in-place install, under
#   $HOME, optional), MODE (check | deploy). Project values come from bin/project.json.
set -o pipefail

PHP="${PHP_BIN:-php}"
ROOT="${APP_ROOT:?}"
BIN="$ROOT/bin"
DOC="${DOCROOT:-}"
LEGACY="${LEGACY:-}"
MODE="${MODE:-check}"
fail=0

ok()   { printf '  [ OK ]  %s\n' "$*"; }
warn() { printf '  [WARN]  %s\n' "$*"; }
bad()  { printf '  [FAIL]  %s\n' "$*"; fail=1; }

echo "Server checks ($MODE) on $(hostname) as $(id -un), $(date -u '+%F %T') UTC"

# project values (defaults when no release has been uploaded yet)
PHP_MIN="8.3.0"; PHP_EXTENSIONS=(bcmath ctype curl dom fileinfo mbstring openssl pdo_mysql tokenizer xml)
PHP_EXTENSIONS_OPTIONAL=(gd intl zip); PHP_FUNCTIONS=(proc_open proc_close escapeshellarg symlink putenv)
SHARED_DIRS=(storage); APP_NAME="app"
if [[ -f "$BIN/project.json" ]] && out="$("$PHP" "$BIN/manifest.php" "$BIN/project.json" 2>&1)"; then
  eval "$out"
elif [[ -f "$BIN/project.json" ]]; then
  bad "deploy/project.json: $out"
fi

# --- PHP ------------------------------------------------------------------------------------
ver="$("$PHP" -r 'echo PHP_SAPI === "cli" ? "PHP-".PHP_VERSION : "SAPI-".PHP_SAPI;' 2>/dev/null)"
if [[ "$ver" == PHP-* ]]; then
  if "$PHP" -r "exit(version_compare(PHP_VERSION, '$PHP_MIN', '>=') ? 0 : 1);"; then
    ok "PHP ${ver#PHP-} at $PHP"
  else
    bad "PHP ${ver#PHP-} at $PHP: $APP_NAME needs $PHP_MIN or newer (cPanel > MultiPHP Manager, and \"php_bin\" in the client file)"
  fi
else
  # shellcheck disable=SC2012 # fixed system paths, no odd names
  bad "no PHP command-line program found (php-cgi does not count). Installed: $(ls -d /opt/cpanel/ea-php*/root/usr/bin/php /opt/alt/php8*/usr/bin/php 2>/dev/null | tr '\n' ' ')"
fi

if [[ $fail -eq 0 ]]; then
  missing="$("$PHP" -r 'echo implode(" ", array_filter(array_slice($argv, 1), fn ($e) => ! extension_loaded($e)));' -- "${PHP_EXTENSIONS[@]}")"
  if [[ -z "$missing" ]]; then ok "PHP extensions: ${PHP_EXTENSIONS[*]}"
  else
    bad "PHP extensions missing in $PHP: $missing (cPanel > Select PHP Version > Extensions, or ask the host)"
    # shellcheck disable=SC2012 # fixed system paths, no odd names
    for other in $(ls -d /opt/cpanel/ea-php*/root/usr/bin/php /opt/alt/php8*/usr/bin/php /usr/local/php8*/bin/php 2>/dev/null | sort -rV); do
      [[ "$other" == "$PHP" ]] && continue
      "$other" -r "foreach (array_slice(\$argv, 1) as \$e) { if (! extension_loaded(\$e)) exit(1); } exit(version_compare(PHP_VERSION, '$PHP_MIN', '>=') ? 0 : 1);" -- "${PHP_EXTENSIONS[@]}" 2>/dev/null \
        && warn "  $other has all of them: set \"php_bin\": \"$other\" in the client file and run -Setup"
    done
  fi
  optional="$("$PHP" -r 'echo implode(" ", array_filter(array_slice($argv, 1), fn ($e) => ! extension_loaded($e)));' -- "${PHP_EXTENSIONS_OPTIONAL[@]}")"
  [[ -z "$optional" ]] || warn "optional PHP extensions missing: $optional"
  disabled="$("$PHP" -r '$off = array_map("trim", explode(",", (string) ini_get("disable_functions"))); echo implode(" ", array_intersect(array_slice($argv, 1), $off));' -- "${PHP_FUNCTIONS[@]}")"
  [[ -z "$disabled" ]] && ok "PHP functions the app needs are enabled" || bad "disabled PHP functions: $disabled (ask the host to enable them for the command line)"
  ok "PHP memory_limit $("$PHP" -r 'echo ini_get("memory_limit");'), max_execution_time $("$PHP" -r 'echo ini_get("max_execution_time");')"
  if [[ -n "${PHP_MEMORY_LIMIT:-}" ]]; then # cron.sh sets it for every PHP it starts (PHP_INI_SCAN_DIR)
    raised="$("$PHP" -r 'echo ini_get("memory_limit");' 2>/dev/null)"
    [[ "$raised" == "$PHP_MEMORY_LIMIT" ]] && ok "commands run with memory_limit $PHP_MEMORY_LIMIT (project.json php_memory_limit)" \
      || bad "commands get memory_limit ${raised:-unknown}, not the project's $PHP_MEMORY_LIMIT: ask the host whether PHP_INI_SCAN_DIR works for cron jobs"
  fi
fi

# --- server tools ---------------------------------------------------------------------------
for tool in tar gzip sha256sum find readlink mv ln cp du awk sed; do
  command -v "$tool" >/dev/null 2>&1 || bad "command '$tool' is not available"
done
grep -q -- '-T' <<< "$(mv --help 2>&1)" || warn "'mv -T' is not supported: the release switch may not be atomic"
command -v curl >/dev/null 2>&1 && ok "curl (health check and OPcache reset)" || warn "curl missing: no health check after a deploy"
command -v mysqldump >/dev/null 2>&1 && ok "mysqldump (backups)" || warn "mysqldump missing: backups use the slower PHP dumper"
command -v crontab >/dev/null 2>&1 || warn "crontab command missing: old cron lines must be removed by hand"
echo "  bash ${BASH_VERSION}"

# --- folders and permissions -------------------------------------------------------------------
if mkdir -p "$ROOT/incoming" 2>/dev/null && touch "$ROOT/incoming/.write-test" 2>/dev/null; then
  rm -f "$ROOT/incoming/.write-test"; ok "can write to ${ROOT#"$HOME"/}"
else bad "cannot write to $ROOT"; fi
if [[ -d "$ROOT/shared" ]]; then
  for d in "${SHARED_DIRS[@]}"; do
    [[ -d "$ROOT/shared/$d" ]] || continue
    if touch "$ROOT/shared/$d/.write-test" 2>/dev/null; then rm -f "$ROOT/shared/$d/.write-test"; ok "shared/$d is writable"
    else bad "shared/$d is not writable: chmod -R u+rwX $ROOT/shared/$d"; fi
  done
fi
home_mode="$(stat -c '%a' "$HOME")"
(( (8#$home_mode & 8#001) != 0 )) && ok "home folder can be passed through by the web server ($home_mode)" \
  || warn "home folder mode $home_mode: if the site answers 403, set it to 711"
if [[ -d "$ROOT" ]]; then
  root_mode="$(stat -c '%a' "$ROOT")"
  (( (8#$root_mode & 8#001) != 0 )) || bad "$ROOT mode $root_mode blocks the web server: chmod 755 $ROOT"
fi

# --- domain folder --------------------------------------------------------------------------
if [[ -n "$DOC" ]]; then
  doc="$HOME/$DOC"
  [[ -d "$(dirname "$doc")" ]] && ok "domain folder's parent ~/$(dirname "$DOC") exists" \
    || bad "~/$(dirname "$DOC") not found: create the domain in cPanel > Domains, or fix docroot"
  if [[ -L "$doc" ]]; then
    t="$(readlink "$doc")"
    [[ "$t" == "$ROOT/current/public" ]] && ok "~/$DOC -> current/public" || warn "~/$DOC points to $t (it becomes current/public on deploy)"
  elif [[ -d "$doc" ]]; then
    warn "~/$DOC is a real folder ($(find "$doc" -mindepth 1 -maxdepth 1 | wc -l) items): on the first deploy it is moved aside, never deleted"
    [[ -f "$doc/ops.php" ]] && warn "~/$DOC/ops.php exists: an old operations panel. It stops being served after the deploy; delete it now if you can"
  else
    ok "~/$DOC does not exist yet: it is created on the first deploy"
  fi
else
  warn "no docroot set: the deploy will not link the domain"
fi

# --- an old in-place install to adopt ----------------------------------------------------------
if [[ -n "$LEGACY" && ! -f "$ROOT/shared/.env" ]]; then
  legacy="$HOME/$LEGACY"
  echo "--- old install to take over: ~/$LEGACY"
  if [[ ! -f "$legacy/artisan" ]]; then bad "no Laravel app at ~/$LEGACY (legacy_path)"
  elif [[ ! -f "$legacy/.env" ]]; then bad "~/$LEGACY/.env not found"
  else
    ok "found the old install; its .env and APP_KEY will be kept"
    case "$ROOT/" in "$legacy/"*) bad "remote_root is inside the old install: choose a folder beside it" ;; esac
    need=0
    for d in "${SHARED_DIRS[@]}"; do
      [[ -d "$legacy/$d" ]] || continue
      kb="$(du -sk "$legacy/$d" 2>/dev/null | cut -f1)"; need=$(( need + ${kb:-0} ))
      ok "will copy $d ($(( ${kb:-0} / 1024 )) MB)"
    done
    free_kb="$(df -Pk "$HOME" | awk 'NR==2 {print $4}')"
    [[ -n "$free_kb" ]] && (( free_kb < need * 2 + 512000 )) && warn "low disk space for the copy: $(( free_kb / 1024 )) MB free"
    if command -v crontab >/dev/null && grep -v '^[[:space:]]*#' <<< "$(crontab -l 2>/dev/null)" | grep -F "$legacy" >/dev/null; then
      warn "cron lines run the old install; they are turned off (commented) after a successful deploy:"
      crontab -l 2>/dev/null | grep -v '^[[:space:]]*#' | grep -F "$legacy" | sed 's/^/          /'
    fi
    real_doc="$(readlink -f "$HOME/$DOC" 2>/dev/null)"
    if [[ -n "$DOC" && "$real_doc" != "$(readlink -f "$legacy")/public" && "$real_doc" != "$(readlink -f "$legacy")" ]]; then
      warn "~/$DOC is not the old install's public folder: check docroot (cPanel > Domains shows it)"
    fi
  fi
fi

# --- an install that already uses releases/ and shared/ (an earlier deploy script) -------------
if [[ -f "$ROOT/shared/.env" && -L "$ROOT/current" && ! -f "$ROOT/current/deploy/project.json" ]]; then
  echo "--- existing install in ~/${ROOT#"$HOME"/}"
  ok "its shared/.env and shared folders are used as they are; its $(find "$ROOT/releases" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l) releases stay for rollback until pruned"
fi
# The runner starts the scheduler itself: another cron line running it would run every task twice.
if command -v crontab >/dev/null && grep -v '^[[:space:]]*#' <<< "$(crontab -l 2>/dev/null)" | grep -F "$ROOT/current" | grep 'schedule:run' >/dev/null; then
  warn "a cron line runs the scheduler from ~/${ROOT#"$HOME"/}/current: it is turned off (commented) after a successful deploy, since bin/cron.sh runs it:"
  crontab -l 2>/dev/null | grep -v '^[[:space:]]*#' | grep -F "$ROOT/current" | grep 'schedule:run' | sed 's/^/          /'
fi

# --- settings and database ---------------------------------------------------------------------
envf="$ROOT/shared/.env"
[[ ! -f "$envf" && -n "$LEGACY" ]] && envf="$HOME/$LEGACY/.env"
if [[ -f "$envf" && -f "$BIN/db.php" ]]; then
  [[ "$envf" == "$ROOT/shared/.env" ]] && { m="$(stat -c '%a' "$envf")"; (( (8#$m & 8#077) == 0 )) && ok ".env permissions $m" || warn ".env can be read by others ($m)"; }
  grep -qE '^APP_KEY=.+' "$envf" && ok "APP_KEY is set" || bad "APP_KEY is empty in $envf"
  grep -qE '^APP_DEBUG=true' "$envf" && warn "APP_DEBUG=true in .env: visitors would see error details"
  if t="$("$PHP" "$BIN/db.php" tables "$envf" 2>&1)"; then
    ok "database connection (${t%% *} tables$([[ "$t" == *migrations* ]] && echo ', Laravel migrations found'))"
  else
    bad "database: $t"
  fi
elif [[ "$MODE" == deploy && -z "$LEGACY" && ! -f "$ROOT/incoming/env.new" ]]; then
  bad "no settings yet: run deploy.ps1 -Setup"
else
  warn "no settings file yet (deploy.ps1 -Setup)"
fi

# --- disk --------------------------------------------------------------------------------------
free_mb="$(df -Pm "$HOME" | awk 'NR==2 {print $4}')"
if [[ -n "$free_mb" ]] && (( free_mb < 500 )); then warn "only ${free_mb} MB free (each release is about 100 MB)"
else ok "disk: ${free_mb:-?} MB free on the server's disk (your hosting quota may be lower)"; fi

if [[ $fail -ne 0 ]]; then echo "Fix the [FAIL] items above, then run again."; exit 1; fi
echo "All checks passed."
