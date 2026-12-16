#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2088 # ok/warn/bad/log always succeed; "~/" and "$" in messages are meant literally
# cpanel-deploy runner: the only cron job a host without SSH needs (cPanel > Cron Jobs, every minute):
#     /bin/bash /home/<user>/<remote_root>/bin/cron.sh >/dev/null 2>&1
#
# Each run acts on what deploy.ps1 dropped in incoming/ over FTP, one thing at a time:
#   release.tar.gz + .sha256   deploy, once the checksum matches (the upload has finished)
#   check.request              server checks                       -> check.log
#   info.request               releases, backups, PHP, disk        -> info.txt
#   backup.request             database backup now                 -> backup.log, backup-latest.sql.gz
#   restore.request            restore the named backup            -> restore.log
#   rollback.request           the release before the live one
#   maintenance.request        "on" or "off"
#   artisan.request            one artisan command from the project's allowed list -> artisan.log
#   cleanup.request            "list" or "apply": old install and leftovers          -> cleanup.log
# Results: incoming/deploy.log and incoming/STATUS. Then it runs the app's scheduler (and queue),
# and a database backup once a day.
# No `set -u`: bash 4.2 (CentOS 7 cPanel servers) treats an empty array as unset.
set -o pipefail

BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$BIN")"
IN="$ROOT/incoming"
LOG="$IN/deploy.log"
STATUS="$IN/STATUS"
LOCK="$IN/.lock"
mkdir -p "$IN"
chmod 700 "$IN" 2>/dev/null

DOCROOT=""
PHP_BIN=""
LEGACY=""
# shellcheck source=/dev/null
[[ -f "$BIN/deploy.conf" ]] && . "$BIN/deploy.conf"

log() { printf '[%s] %s\n' "$(date -u '+%F %T')" "$*" >> "$LOG"; }

# php_memory_limit from bin/project.json (the last release's, or -Setup's), for every PHP this run
# starts and every PHP those start: an extra settings folder after the server's own, through the
# environment, because child processes (the scheduler's jobs, an app's own artisan calls) do not
# inherit -d options. Hosts often give the command line 128M, less than a large app needs.
use_memory_limit() {
  local m
  m="$(grep -oE '"php_memory_limit"[[:space:]]*:[[:space:]]*"[^"]*"' "$BIN/project.json" 2>/dev/null | sed -E 's/.*:[[:space:]]*"(.*)"/\1/')"
  if [[ "$m" =~ ^(-1|[1-9][0-9]*[KMG]?)$ ]]; then
    mkdir -p "$BIN/php.d" && printf 'memory_limit = %s\n' "$m" > "$BIN/php.d/zz-cpanel-deploy.ini" || return 0
    case ":${PHP_INI_SCAN_DIR:-}:" in *":$BIN/php.d:"*) ;; *) export PHP_INI_SCAN_DIR="${PHP_INI_SCAN_DIR:-}:$BIN/php.d" ;; esac
  else
    rm -f "$BIN/php.d/zz-cpanel-deploy.ini"
  fi
}
use_memory_limit
set_status() { printf '%s %s\n' "$1" "$(date -u '+%F %T') UTC" > "$STATUS"; log "STATUS $1"; }

PHP_MIN_WANTED="8.3.0"
project_min_php() { # from the live release's project file, when there is one
  local f="$ROOT/current/deploy/project.json" v
  [[ -f "$f" ]] || return 0
  v="$(grep -oE '"php_min"[[:space:]]*:[[:space:]]*"[0-9.]+"' "$f" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | tail -n1)"
  [[ -n "$v" ]] && PHP_MIN_WANTED="$v"
}

find_php() { # the configured PHP, else the newest CLI PHP that meets the minimum
  local c out
  # shellcheck disable=SC2012 # fixed system paths, no odd names
  for c in ${PHP_BIN:+$PHP_BIN} $(ls -d /opt/cpanel/ea-php*/root/usr/bin/php /opt/alt/php8*/usr/bin/php /usr/local/php8*/bin/php 2>/dev/null | sort -rV) $(command -v php 2>/dev/null) /usr/local/bin/php /usr/bin/php; do
    [[ -x "$c" ]] || continue
    # php-cgi (often plain "php" on cPanel) answers -r with its help text: only a printed marker counts.
    out="$("$c" -r "if (PHP_SAPI === 'cli' && version_compare(PHP_VERSION, '$PHP_MIN_WANTED', '>=')) echo 'PHP-OK';" 2>/dev/null)"
    [[ "$out" == PHP-OK ]] && { echo "$c"; return 0; }
  done
  return 1
}

take_lock() { # one job at a time; a lock older than 45 minutes is stale
  if [[ -d "$LOCK" && -n "$(find "$LOCK" -maxdepth 0 -mmin +45 2>/dev/null)" ]]; then rmdir "$LOCK"; fi
  mkdir "$LOCK" 2>/dev/null || return 1
  trap 'rmdir "$LOCK" 2>/dev/null' EXIT
}
drop_lock() { rmdir "$LOCK" 2>/dev/null; trap - EXIT; }

# The server scripts that run a deploy come from the release itself, so a new release brings
# its own. cron.sh replaces itself only after a deploy succeeds (by rename: the copy running
# now is not touched).
take_scripts() { # take_scripts <tarball>
  local tmp f
  tmp="$(mktemp -d "$IN/.scripts.XXXXXX")"
  tar -xzf "$1" -C "$tmp" --wildcards '*deploy/server/*' '*deploy/project.json' 2>/dev/null
  [[ -d "$tmp/deploy/server" ]] || { rm -rf "$tmp"; return 1; }
  for f in activate.sh preflight.sh manifest.php db.php; do
    [[ -f "$tmp/deploy/server/$f" ]] && tr -d '\r' < "$tmp/deploy/server/$f" > "$BIN/$f.new" && mv -f "$BIN/$f.new" "$BIN/$f"
  done
  [[ -f "$tmp/deploy/server/cron.sh" ]] && tr -d '\r' < "$tmp/deploy/server/cron.sh" > "$BIN/cron.sh.next"
  cp -f "$tmp/deploy/project.json" "$BIN/project.json" 2>/dev/null
  rm -rf "$tmp"
}

load_project() { # project values for this runner (adoption, allowed commands)
  local out
  [[ -f "$BIN/project.json" ]] || return 1
  out="$("$PHP" "$BIN/manifest.php" "$BIN/project.json" 2>&1)" || { log "$out"; return 1; }
  eval "$out"
}

# ------------------------------------------------------------------ adopting an in-place install
# The first deploy onto a server where the app already runs from one folder (the old way:
# upload over the files, ops.php to migrate). Its .env, with the APP_KEY that decrypts stored
# data, and its shared folders are copied into shared/; the old folder is left as it is.
adopt() {
  local legacy="$HOME/$LEGACY" d
  [[ -f "$legacy/artisan" ]] || { log "adopt: no Laravel app at $legacy (check legacy_path)"; return 1; }
  [[ -f "$legacy/.env" ]] || { log "adopt: $legacy/.env not found"; return 1; }
  case "$ROOT/" in "$legacy/"*) log "adopt: remote_root must not be inside the old install ($LEGACY)"; return 1 ;; esac
  mkdir -p "$ROOT/shared"
  cp -p "$legacy/.env" "$ROOT/shared/.env" && chmod 600 "$ROOT/shared/.env"
  log "adopt: settings copied from $LEGACY/.env (APP_KEY kept)"
  for d in "${SHARED_DIRS[@]}"; do
    [[ -e "$legacy/$d" && ! -e "$ROOT/shared/$d" ]] || continue
    mkdir -p "$(dirname "$ROOT/shared/$d")"
    if cp -a "$legacy/$d" "$ROOT/shared/$d"; then
      echo "$d" >> "$ROOT/shared/.adopt-copied"
      log "adopt: copied $d ($(du -sh "$ROOT/shared/$d" 2>/dev/null | cut -f1))"
    else
      log "adopt: copying $d failed (disk space?)"; rm -rf "${ROOT:?}/shared/$d"; return 1
    fi
  done
  # A host that refused the storage link may have had a real public/storage folder, filled by hand.
  # Its files go to the public disk; nothing there is overwritten.
  if grep -qx storage "$ROOT/shared/.adopt-copied" 2>/dev/null && [[ -d "$legacy/public/storage" && ! -L "$legacy/public/storage" ]]; then
    mkdir -p "$ROOT/shared/storage/app/public"
    if cp -an "$legacy/public/storage/." "$ROOT/shared/storage/app/public/"; then
      log "adopt: merged the old public/storage folder into storage/app/public"
    else
      log "adopt: copying public/storage failed (disk space?)"; return 1
    fi
  fi
  # compiled views, cached config and sessions files of the old code
  rm -rf "$ROOT/shared/storage/framework/views/"* "$ROOT/shared/storage/framework/cache/data/"* "$ROOT/shared/storage/framework/down" 2>/dev/null
  echo "$LEGACY" > "$ROOT/shared/.adopted-from"
}

# The old install's own cron lines would keep running the old code against the new database.
disable_legacy_cron() {
  [[ -n "$LEGACY" ]] && command -v crontab >/dev/null || return 0
  local legacy="$HOME/$LEGACY" before after
  before="$(crontab -l 2>/dev/null)" || return 0
  after="$(awk -v p="$legacy" '
    /^[[:space:]]*#/ { print; next }
    { i = index($0, p); c = substr($0, i + length(p), 1) }
    i > 0 && (c == "/" || c == " " || c == "" || c == ";" || c == "&") { print "# cpanel-deploy turned off (old install): " $0; next }
    { print }' <<< "$before")"
  [[ "$before" == "$after" ]] && return 0
  if printf '%s\n' "$after" | crontab -; then
    log "turned off the old install's cron lines (they are kept, commented, in cPanel > Cron Jobs)"
  else
    log "could not edit the cron jobs: in cPanel > Cron Jobs, delete the lines that run $legacy"
  fi
}

# bin/cron.sh runs the scheduler, so a cron line that runs it from current/ would run every task
# twice (an earlier deploy script's line, for example).
disable_second_scheduler() {
  command -v crontab >/dev/null || return 0
  local before after
  before="$(crontab -l 2>/dev/null)" || return 0
  after="$(awk -v p="$ROOT/current" '
    /^[[:space:]]*#/ { print; next }
    index($0, p) > 0 && index($0, "schedule:run") > 0 && index($0, "bin/cron.sh") == 0 { print "# cpanel-deploy turned off (bin/cron.sh runs the scheduler): " $0; next }
    { print }' <<< "$before")"
  [[ "$before" == "$after" ]] && return 0
  if printf '%s\n' "$after" | crontab -; then
    log "turned off a second scheduler cron line (kept, commented, in cPanel > Cron Jobs)"
  else
    log "could not edit the cron jobs: in cPanel > Cron Jobs, delete the line that runs schedule:run in $ROOT/current"
  fi
}

# ------------------------------------------------------------------ clean-up
# cleanup.request holds "list" or "apply". Removes what is left over once the new layout runs:
# the adopted old install's application files, folders moved aside on the first deploy, releases
# taken off by a rollback, and failed uploads. Only names it knows are removed; anything else in
# the old folder is reported and left. The old install goes only when the live release has run for
# CLEANUP_DAYS days since adoption and none of the old install's cron lines is still active.
CLEANUP_DAYS=2
LEGACY_APP_NAMES=(app bootstrap config database lang resources routes storage tests vendor node_modules
  artisan server.php composer.json composer.lock composer.phar package.json package-lock.json yarn.lock
  vite.config.js vite.config.ts vite.config.mjs webpack.mix.js tailwind.config.js postcss.config.js
  phpunit.xml phpstan.neon .env .env.example .env.backup .editorconfig .gitattributes .gitignore
  .styleci.yml .prettierrc .npmrc README.md CHANGELOG.md AGENTS.md CLAUDE.md docs setup.php
  .setup_complete progress.txt php.ini database-updates.sql .git .github .claude .vscode .idea)

cleanup_list() { # prints "path<TAB>why" lines of what can go; reasons for keeping go to stderr
  local legacy adopted age days f name doc doc_real
  doc="${DOCROOT:+$HOME/$DOCROOT}"
  doc_real="$(readlink -f "$doc" 2>/dev/null)"
  for f in "$ROOT"/releases/.rolled-back-* "$ROOT"/releases/*.failed "$IN/release.failed.tar.gz"; do
    [[ -e "$f" ]] && printf '%s\t%s\n' "$f" "left over from a rollback or a failed deploy"
  done
  adopted="$(cat "$ROOT/shared/.adopted-from" 2>/dev/null)"
  [[ -n "$adopted" ]] || { echo "no old install was taken over here" >&2; return 0; }
  legacy="$HOME/$adopted"
  # folders the first deploy moved aside, next to the docroot or in the old install
  for f in "$legacy"/*.old-[0-9]* ${doc:+"$(dirname "$doc")"/*.old-[0-9]*}; do
    [[ -d "$f" && ! -L "$f" ]] && printf '%s\t%s\n' "$f" "moved aside by the first deploy"
  done
  [[ -d "$legacy" ]] || return 0
  case "$legacy/" in "$ROOT/"*|"$HOME/") echo "~/$adopted is not a folder that can be cleaned" >&2; return 0 ;; esac
  case "$ROOT/" in "$legacy/"*) echo "~/$adopted holds the deploy folder: left as it is" >&2; return 0 ;; esac
  age=$(( ($(date +%s) - $(stat -c %Y "$ROOT/shared/.adopted-from")) / 86400 ))
  if (( age < CLEANUP_DAYS )); then
    days=$(( CLEANUP_DAYS - age ))
    echo "the old install ~/$adopted can be removed in $days day(s): the new version has to run for $CLEANUP_DAYS days first" >&2
    return 0
  fi
  if command -v crontab >/dev/null && grep -v '^[[:space:]]*#' <<< "$(crontab -l 2>/dev/null)" | grep -F "$legacy/" >/dev/null; then
    echo "a cron line still runs the old install ~/$adopted: turn it off in Cron Jobs first" >&2
    return 0
  fi
  for name in "${LEGACY_APP_NAMES[@]}"; do
    f="$legacy/$name"
    [[ -e "$f" || -L "$f" ]] || continue
    [[ -L "$f" ]] && continue
    [[ -n "$doc_real" && ( "$(readlink -f "$f")" == "$doc_real" || "$doc_real/" == "$(readlink -f "$f")/"* ) ]] && continue
    printf '%s\t%s\n' "$f" "old install's application"
  done
  # public/ of the old install, unless it is (or holds) the live docroot link
  f="$legacy/public"
  if [[ -d "$f" && ! -L "$f" && "$f" != "$doc" && "$doc/" != "$f/"* ]]; then
    printf '%s\t%s\n' "$f" "old install's public folder"
  fi
  local other=()
  for f in "$legacy"/* "$legacy"/.[!.]*; do
    [[ -e "$f" || -L "$f" ]] || continue
    name="$(basename "$f")"
    [[ " ${LEGACY_APP_NAMES[*]} public " == *" $name "* || "$name" == *.old-[0-9]* || "$f" == "$doc" ]] && continue
    other+=("$name")
  done
  (( ${#other[@]} )) && echo "left in ~/$adopted (not part of the old app): ${other[*]}" >&2
  return 0
}

cleanup_request() {
  [[ -f "$IN/cleanup.request" ]] || return 0
  take_lock || return 0
  local mode line path why total=0 kb
  mode="$(head -n1 "$IN/cleanup.request" | tr -d '\r\n ')"
  rm -f "$IN/cleanup.request"
  {
    if [[ ! -f "$ROOT/current/artisan" ]] || [[ "$(cat "$STATUS" 2>/dev/null)" != OK* ]]; then
      echo "FAILED: the live release is not in a good state (STATUS: $(cat "$STATUS" 2>/dev/null)); nothing is removed"
    else
      local list; list="$(cleanup_list 2>"$IN/cleanup.notes" | sort -u)"
      while IFS=$'\t' read -r path why; do
        [[ -n "$path" ]] || continue
        kb="$(du -sk "$path" 2>/dev/null | cut -f1)"; total=$(( total + ${kb:-0} ))
        if [[ "$mode" == apply ]]; then
          if rm -rf -- "$path"; then echo "removed  ~/${path#"$HOME"/}  ($(( ${kb:-0} / 1024 )) MB, $why)"
          else echo "FAILED to remove ~/${path#"$HOME"/}"; fi
        else
          echo "can go   ~/${path#"$HOME"/}  ($(( ${kb:-0} / 1024 )) MB, $why)"
        fi
      done <<< "$list"
      sed 's/^/note     /' "$IN/cleanup.notes"
      rm -f "$IN/cleanup.notes"
      if [[ -z "$list" ]]; then echo "OK nothing to remove"
      elif [[ "$mode" == apply ]]; then echo "OK removed $(( total / 1024 )) MB"; log "cleanup: removed $(( total / 1024 )) MB"
      else echo "OK $(( total / 1024 )) MB can be removed"; fi
    fi
  } > "$IN/cleanup.log.tmp" 2>&1
  mv -f "$IN/cleanup.log.tmp" "$IN/cleanup.log"
  drop_lock
}

# ------------------------------------------------------------------ jobs
deploy() {
  local tarball="$IN/release.tar.gz" rc adopting=""
  [[ -f "$tarball" && -f "$tarball.sha256" ]] || return 0
  (cd "$IN" && sha256sum -c release.tar.gz.sha256 >/dev/null 2>&1) || return 0 # still uploading
  take_lock || return 0
  log "=== deploy $(cut -c1-12 "$tarball.sha256")"
  set_status RUNNING
  fail() { log "$1"; mv -f "$tarball" "$IN/release.failed.tar.gz"; rm -f "$tarball.sha256"; set_status FAILED; drop_lock; }

  take_scripts "$tarball" || { fail "the release has no deploy/server folder"; return 1; }
  use_memory_limit # the new release's
  PHP_MIN_WANTED="$(grep -oE '"php_min"[[:space:]]*:[[:space:]]*"[0-9.]+"' "$BIN/project.json" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | tail -n1)"
  PHP_MIN_WANTED="${PHP_MIN_WANTED:-8.3.0}"
  PHP="$(find_php)" || { fail "no PHP CLI $PHP_MIN_WANTED or newer found; set php_bin in the client file and run -Setup"; return 1; }
  load_project || { fail "deploy/project.json in the release is not valid"; return 1; }

  if ! PHP_BIN="$PHP" APP_ROOT="$ROOT" DOCROOT="$DOCROOT" LEGACY="$LEGACY" MODE=deploy bash "$BIN/preflight.sh" >> "$LOG" 2>&1; then
    fail "server checks failed; nothing was changed"; return 1
  fi

  if [[ ! -f "$ROOT/shared/.env" ]]; then
    if [[ -f "$IN/env.new" ]]; then
      mkdir -p "$ROOT/shared" && mv "$IN/env.new" "$ROOT/shared/.env" && chmod 600 "$ROOT/shared/.env"
      log "shared/.env created from -Setup"
    elif [[ -n "$LEGACY" ]]; then
      adopt || { fail "adopting the old install failed; nothing was changed"; return 1; }
      adopting=1
    else
      fail "no settings file: run deploy.ps1 -Setup first"; return 1
    fi
  fi
  rm -f "$IN/env.new"

  APP_ROOT="$ROOT" PHP_BIN="$PHP" DOCROOT="$DOCROOT" INSTALL_ENV="$IN/install.env" \
    LIVE_DIR="${adopting:+$HOME/$LEGACY}" bash "$BIN/activate.sh" "$tarball" >> "$LOG" 2>&1
  rc=$?
  if [[ $rc -eq 0 ]]; then
    rm -f "$tarball" "$tarball.sha256" "$IN/release.failed.tar.gz" "$IN/install.env"
    [[ -f "$BIN/cron.sh.next" ]] && mv -f "$BIN/cron.sh.next" "$BIN/cron.sh"
    [[ -n "$adopting" ]] && { disable_legacy_cron; rm -f "$ROOT/shared/.adopt-copied"; }
    disable_second_scheduler
    set_status "OK $(cat "$ROOT/current/REVISION" 2>/dev/null || echo release)"
    drop_lock
  else
    rm -f "$BIN/cron.sh.next"
    # An adoption that did not go live starts again from the old install next time.
    # Its copies of the old folders go too: the old ones keep changing until the switch.
    if [[ -n "$adopting" && ! -e "$ROOT/current" ]]; then
      local copied
      while IFS= read -r copied; do
        [[ -n "$copied" && "$copied" != *..* ]] && rm -rf "${ROOT:?}/shared/$copied"
      done < <(cat "$ROOT/shared/.adopt-copied" 2>/dev/null)
      rm -f "$ROOT/shared/.env" "$ROOT/shared/.adopted-from" "$ROOT/shared/.adopt-copied"
    fi
    if [[ $rc -eq 3 ]]; then fail "the new release did not answer and was taken back off; see above"
    else fail "the release was not activated; the old version is still live"; fi
    return 1
  fi
}

check() {
  [[ -f "$IN/check.request" ]] || return 0
  take_lock || return 0
  rm -f "$IN/check.request"
  project_min_php
  [[ -f "$BIN/project.json" ]] && PHP_MIN_WANTED="$(grep -oE '"php_min"[[:space:]]*:[[:space:]]*"[0-9.]+"' "$BIN/project.json" | grep -oE '[0-9.]+$' | tail -n1)"
  PHP_MIN_WANTED="${PHP_MIN_WANTED:-8.3.0}"
  local php; php="$(find_php || echo php)"
  PHP_BIN="$php" APP_ROOT="$ROOT" DOCROOT="$DOCROOT" LEGACY="$LEGACY" MODE=check bash "$BIN/preflight.sh" > "$IN/check.log.tmp" 2>&1
  mv -f "$IN/check.log.tmp" "$IN/check.log"
  drop_lock
}

WHY=""
need_live() { # sets PHP; on failure sets WHY and returns 1. Not in $( ): PHP must reach the caller.
  project_min_php
  PHP="$(find_php)" || { WHY="no PHP CLI $PHP_MIN_WANTED or newer"; return 1; }
  [[ -f "$ROOT/current/artisan" ]] || { WHY="no live release yet"; return 1; }
}

rollback() {
  [[ -f "$IN/rollback.request" ]] || return 0
  take_lock || return 0
  rm -f "$IN/rollback.request"
  log "=== rollback"
  need_live || { log "rollback: $WHY"; set_status FAILED; drop_lock; return 1; }
  if APP_ROOT="$ROOT" PHP_BIN="$PHP" DOCROOT="$DOCROOT" bash "$BIN/activate.sh" --rollback >> "$LOG" 2>&1; then
    set_status "OK rollback to $(basename "$(readlink -f "$ROOT/current")")"
  else
    set_status FAILED
  fi
  drop_lock
}

backup_now() { # backup_now <label>: prints the file
  APP_ROOT="$ROOT" PHP_BIN="$PHP" bash -c '. "$0"; load_project "$(readlink -f "$APP_ROOT/current")"; backup "$1"' "$BIN/activate-lib.sh" "$1"
}

backup_request() {
  [[ -f "$IN/backup.request" ]] || return 0
  take_lock || return 0
  rm -f "$IN/backup.request" "$IN"/backup-latest.sql.gz
  local file
  if ! need_live; then echo "FAILED: $WHY" > "$IN/backup.log"
  elif file="$(backup_now manual 2>"$IN/backup.err")" && [[ -f "$file" ]]; then
    cp -f "$file" "$IN/backup-latest.sql.gz" && chmod 600 "$IN/backup-latest.sql.gz"
    { cat "$IN/backup.err"; echo "OK $(basename "$file")"; } > "$IN/backup.log"
  else
    { cat "$IN/backup.err"; echo "FAILED"; } > "$IN/backup.log"
  fi
  rm -f "$IN/backup.err"
  log "backup: $(tail -n 1 "$IN/backup.log")"
  drop_lock
}

# restore.request holds the name of a file in shared/backups. A backup of the database as it is
# now is taken first, so a restore can itself be undone.
restore_request() {
  [[ -f "$IN/restore.request" ]] || return 0
  take_lock || return 0
  local name file safety
  name="$(head -n1 "$IN/restore.request" | tr -d '\r\n')"
  rm -f "$IN/restore.request"
  file="$ROOT/shared/backups/$name"
  {
    echo "=== restore $name"
    if [[ ! "$name" =~ ^[A-Za-z0-9._-]+\.sql\.gz$ || ! -f "$file" ]]; then echo "FAILED: no backup called $name (see -Info)"
    elif ! need_live; then echo "FAILED: $WHY"
    elif ! "$PHP" "$BIN/db.php" check - "$file"; then echo "FAILED: $name is not a complete backup; nothing was changed"
    elif ! safety="$(backup_now before-restore)"; then echo "FAILED: could not back up the database as it is now; nothing was changed"
    else
      echo "backup of the database as it was: $(basename "$safety")"
      (cd "$ROOT/current" && "$PHP" artisan down --retry=30 --no-ansi >/dev/null 2>&1)
      if restore_file "$file"; then
        (cd "$ROOT/current" && "$PHP" artisan migrate:status --no-ansi | tail -n 3; "$PHP" artisan optimize:clear --no-ansi >/dev/null; "$PHP" artisan optimize --no-ansi >/dev/null)
        echo "OK restored $name"
      else
        echo "FAILED: the restore stopped part way. Restore $(basename "$safety") to go back."
      fi
      (cd "$ROOT/current" && "$PHP" artisan up --no-ansi >/dev/null 2>&1) || rm -f "$ROOT/shared/storage/framework/down"
    fi
  } > "$IN/restore.log" 2>&1
  log "restore: $(tail -n 1 "$IN/restore.log")"
  drop_lock
}

restore_file() {
  local cnf
  if command -v mysql >/dev/null 2>&1; then
    # empty first: tables the backup does not have (made by newer migrations) must not stay
    "$PHP" "$BIN/db.php" drop-all "$ROOT/shared/.env" || return 1
    cnf="$(mktemp "$ROOT/shared/.my.cnf.XXXXXX")"; chmod 600 "$cnf"
    "$PHP" "$BIN/db.php" mycnf "$ROOT/shared/.env" > "$cnf"
    local db; db="$(grep -E '^DB_DATABASE=' "$ROOT/shared/.env" | tail -n1 | cut -d= -f2- | tr -d '"'"'\r")"
    if gzip -dc "$1" | mysql --defaults-extra-file="$cnf" --default-character-set=utf8mb4 "$db"; then rm -f "$cnf"; return 0; fi
    rm -f "$cnf"
    echo "the mysql client failed; trying the PHP loader"
  fi
  "$PHP" "$BIN/db.php" restore "$ROOT/shared/.env" "$1"
}

maintenance_request() {
  [[ -f "$IN/maintenance.request" ]] || return 0
  take_lock || return 0
  local want; want="$(head -n1 "$IN/maintenance.request" | tr -d '\r\n ')"
  rm -f "$IN/maintenance.request"
  if need_live; then
    if [[ "$want" == on ]]; then (cd "$ROOT/current" && "$PHP" artisan down --retry=60 --no-ansi >/dev/null 2>&1) && set_status "OK maintenance on"
    else (cd "$ROOT/current" && "$PHP" artisan up --no-ansi >/dev/null 2>&1 || rm -f "$ROOT/shared/storage/framework/down"); set_status "OK maintenance off"; fi
  else log "maintenance: $WHY"; fi
  drop_lock
}

artisan_request() {
  [[ -f "$IN/artisan.request" ]] || return 0
  take_lock || return 0
  local line cmd a allowed=""
  line="$(head -n1 "$IN/artisan.request" | tr -d '\r')"
  rm -f "$IN/artisan.request"
  {
    if ! need_live; then echo "FAILED: $WHY"
    else
      cp -f "$ROOT/current/deploy/project.json" "$BIN/project.json" 2>/dev/null
      load_project
      read -ra words <<< "$line"
      cmd="${words[0]:-}"
      for a in "${ARTISAN_ALLOWED[@]}"; do [[ "$a" == "$cmd" ]] && allowed=1; done
      if [[ -z "$allowed" ]]; then echo "FAILED: '$cmd' is not in artisan_allowed in deploy/project.json"
      elif [[ "$line" =~ [\;\&\|\`\$\<\>] ]]; then echo "FAILED: only plain arguments are allowed"
      else
        echo "\$ php artisan $line"
        (cd "$ROOT/current" && "$PHP" -d max_execution_time=0 artisan "${words[@]}" --no-ansi --no-interaction 2>&1); echo "EXIT $?"
      fi
    fi
  } > "$IN/artisan.log.tmp" 2>&1
  mv -f "$IN/artisan.log.tmp" "$IN/artisan.log"
  log "artisan $line: $(tail -n 1 "$IN/artisan.log")"
  drop_lock
}

info_request() {
  [[ -f "$IN/info.request" ]] || return 0
  rm -f "$IN/info.request"
  project_min_php
  {
    echo "app root:  $ROOT"
    echo "live:      $(basename "$(readlink -f "$ROOT/current" 2>/dev/null)" 2>/dev/null) ($(cat "$ROOT/current/REVISION" 2>/dev/null || echo '-'))"
    echo "status:    $(cat "$STATUS" 2>/dev/null || echo '-')"
    echo "PHP:       $(p="$(find_php)" && "$p" -r 'echo PHP_VERSION." at ";' && echo "$p" || echo "none >= $PHP_MIN_WANTED")"
    echo "domain:    ${DOCROOT:--} -> $(readlink "$HOME/$DOCROOT" 2>/dev/null || echo 'not linked')"
    [[ -f "$ROOT/shared/.adopted-from" ]] && echo "adopted:   from ~/$(cat "$ROOT/shared/.adopted-from")"
    echo "disk:      $(du -sh "$ROOT" 2>/dev/null | cut -f1) used by the app"
    echo "releases:"
    find "$ROOT/releases" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort | while read -r r; do
      echo "  $r $(cat "$ROOT/releases/$r/REVISION" 2>/dev/null)$([[ "$ROOT/releases/$r" == "$(readlink -f "$ROOT/current")" ]] && echo '  <- live')"
    done
    echo "backups (shared/backups):"
    find "$ROOT/shared/backups" -maxdepth 1 -name '*.sql.gz' -printf '  %f  %s\n' 2>/dev/null | sort | awk '{ printf "  %s  %.1f MB\n", $1, $2 / 1048576 }'
  } > "$IN/info.txt" 2>&1
}

nightly_backup() { # once a day at BACKUP_HOUR (server time), when the day's backup is missing
  [[ -f "$ROOT/current/artisan" && -f "$BIN/project.json" ]] || return 0
  local hour stamp
  hour="$(grep -oE '"backup_hour"[[:space:]]*:[[:space:]]*[0-9]+' "$BIN/project.json" | grep -oE '[0-9]+$')"
  hour="${hour:-2}"
  [[ "$(date +%H | sed 's/^0//')" == "$hour" ]] || return 0
  stamp="$ROOT/shared/backups/.nightly-$(date +%Y%m%d)"
  [[ -f "$stamp" ]] && return 0
  take_lock || return 0
  PHP="$(find_php)" || { drop_lock; return 0; }
  local file
  if file="$(backup_now nightly 2>>"$LOG")"; then
    touch "$stamp"; find "$ROOT/shared/backups" -name '.nightly-*' -mtime +3 -delete 2>/dev/null
    log "nightly backup: $(basename "$file")"
    APP_ROOT="$ROOT" PHP_BIN="$PHP" bash -c '. "$0"; load_project "$(readlink -f "$APP_ROOT/current")"; prune_backups' "$BIN/activate-lib.sh" >> "$LOG" 2>&1
  else
    log "nightly backup failed"
  fi
  drop_lock
}

# keep the log small
if [[ -f "$LOG" ]] && (( $(wc -c < "$LOG") > 1048576 )); then tail -n 3000 "$LOG" > "$LOG.tmp" && mv -f "$LOG.tmp" "$LOG"; fi

# activate-lib.sh: activate.sh's functions without running main (backup and prune from here)
if [[ -f "$BIN/activate.sh" && ( ! -f "$BIN/activate-lib.sh" || "$BIN/activate.sh" -nt "$BIN/activate-lib.sh" ) ]]; then
  sed '/^main "\$@"$/d' "$BIN/activate.sh" > "$BIN/activate-lib.sh"
fi

check
info_request
rollback
deploy
backup_request
restore_request
maintenance_request
artisan_request
cleanup_request
nightly_backup

# the app's own scheduler and queue, from the live release
if [[ -f "$ROOT/current/artisan" ]]; then
  project_min_php
  if PHP="$(find_php)"; then
    sched="$(grep -oE '"scheduler"[[:space:]]*:[[:space:]]*"[^"]*"' "$ROOT/current/deploy/project.json" 2>/dev/null | sed -E 's/.*:[[:space:]]*"(.*)"/\1/')"
    queue="$(grep -oE '"queue"[[:space:]]*:[[:space:]]*"[^"]*"' "$ROOT/current/deploy/project.json" 2>/dev/null | sed -E 's/.*:[[:space:]]*"(.*)"/\1/')"
    [[ -f "$ROOT/current/deploy/project.json" ]] || sched="schedule:run"
    # shellcheck disable=SC2086
    [[ -n "$sched" ]] && (cd "$ROOT/current" && "$PHP" artisan $sched --no-ansi >> /dev/null 2>&1)
    # shellcheck disable=SC2086
    [[ -n "$queue" ]] && (cd "$ROOT/current" && timeout 58 "$PHP" artisan $queue --no-ansi >> /dev/null 2>&1)
  fi
fi
exit 0
