#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2088,SC2046,SC2086 # ok/warn/bad/log always succeed; "~/" and "$" in messages are meant literally; the memory flag is one word or none
# cpanel-deploy: puts a release live with one symlink switch, after a database backup.
#
#   activate.sh <release.tar.gz>      extract, verify (<tarball>.sha256), activate
#   activate.sh --dir <path>          activate an already-extracted directory (tests, manual use)
#   activate.sh --rollback            point `current` back to the release before it
#
# Layout under APP_ROOT:
#   releases/<id>/   shared/{.env,storage,...}   shared/backups/   current -> releases/<id>
# Environment: APP_ROOT, PHP_BIN, DOCROOT (the domain's folder, relative to $HOME), LIVE_DIR (the
#   app serving the site now when it is not `current`: an in-place install being adopted),
#   RELEASE_ID, INSTALL_ENV (first-install answers, base64 values).
# Exit codes: 0 live; 1 failed before the switch (nothing changed for visitors);
#   3 switched, the health check failed, and it was switched back (or nothing to switch back to).
# No `set -u`: bash 4.2 (CentOS 7 cPanel servers) treats an empty array as unset.
set -eo pipefail

ROOT="${APP_ROOT:?APP_ROOT is not set}"
PHP="${PHP_BIN:-php}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELEASES="$ROOT/releases"
SHARED="$ROOT/shared"
CURRENT="$ROOT/current"
BACKUPS="$SHARED/backups"
ONCE_FILE="$SHARED/.deploy-once"
LIVE="${LIVE_DIR:-}"
DOCROOT="${DOCROOT:-}"
DOWN_APP=""
MOVED=()      # "original|moved-aside" pairs, put back if a first switch fails

log() { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

# No time limit: some hosts' PHP command line reads the web php.ini, whose limit stops long
# installs and migrations part-way. php_memory_limit raises the memory limit for apps that need it.
artisan() { # artisan <dir> <args...>
  (cd "$1" && "$PHP" ${PHP_MEMORY_LIMIT:+-dmemory_limit=$PHP_MEMORY_LIMIT} -d max_execution_time=0 artisan "${@:2}" --no-ansi --no-interaction)
}

env_value() { # env_value KEY: from shared/.env, unquoted
  { grep -E "^$1=" "$SHARED/.env" 2>/dev/null || true; } | tail -n1 | cut -d= -f2- | tr -d '\r' | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//"
}

load_project() { # load_project <release dir>: the release's own deploy/project.json
  local f="$1/deploy/project.json" out
  [[ -f "$f" ]] || die "the release has no deploy/project.json"
  out="$("$PHP" "$HERE/manifest.php" "$f" 2>&1)" || die "$out"
  eval "$out"
}

check_php() {
  "$PHP" -r "exit(version_compare(PHP_VERSION, '$PHP_MIN', '>=') ? 0 : 1);" \
    || die "PHP $("$PHP" -r 'echo PHP_VERSION;') at $PHP: $APP_NAME needs $PHP_MIN or newer (set php_bin)"
}

# ------------------------------------------------------------------ shared files
prepare_shared() { # prepare_shared <release dir>
  local rel="$1" d f
  mkdir -p "$SHARED" "$BACKUPS"
  chmod 700 "$BACKUPS"
  for d in "${SHARED_DIRS[@]}"; do
    if [[ ! -d "$SHARED/$d" ]]; then
      mkdir -p "$(dirname "$SHARED/$d")"
      if [[ -d "$rel/$d" ]]; then cp -a "$rel/$d" "$SHARED/$d"; else mkdir -p "$SHARED/$d"; fi
      log "shared/$d created"
    fi
  done
  # Laravel's storage tree, whichever release created it
  if [[ " ${SHARED_DIRS[*]} " == *" storage "* ]]; then
    for d in app/public app/private framework/cache/data framework/sessions framework/views logs; do
      mkdir -p "$SHARED/storage/$d"
    done
    chmod -R u+rwX "$SHARED/storage"
  fi
  for f in "${SHARED_FILES[@]}"; do
    [[ -f "$SHARED/$f" ]] || die "shared/$f is missing (deploy.ps1 -Setup creates it)"
  done
  if [[ -f "$SHARED/.env" ]]; then
    chmod 600 "$SHARED/.env"
    # A .env saved on Windows has CRLF line ends: Laravel reads it, but shell tools would
    # see "name\r". Laravel reads LF the same, so convert once.
    if grep -q $'\r' "$SHARED/.env"; then sed -i 's/\r$//' "$SHARED/.env" && log "shared/.env: Windows line ends converted"; fi
  fi
  env_add
  env_required
}

env_add() { # keys the project wants, added only when absent
  local i key
  [[ -f "$SHARED/.env" ]] || return 0
  for i in "${!ENV_ADD_KEYS[@]}"; do
    key="${ENV_ADD_KEYS[$i]}"
    if ! grep -qE "^$key=" "$SHARED/.env"; then
      printf '\n%s=%s\n' "$key" "${ENV_ADD_VALUES[$i]}" >> "$SHARED/.env"
      log "shared/.env: added $key"
    fi
  done
}

env_required() {
  local key
  [[ -f "$SHARED/.env" ]] || return 0
  for key in "${ENV_REQUIRED[@]}"; do
    [[ -n "$(env_value "$key")" ]] || die "$key is empty in shared/.env"
  done
}

link_shared() { # link_shared <release dir>
  local rel="$1" p
  for p in "${SHARED_DIRS[@]}" "${SHARED_FILES[@]}"; do
    rm -rf "${rel:?}/$p"
    mkdir -p "$(dirname "$rel/$p")"
    ln -s "$SHARED/$p" "$rel/$p"
  done
  for p in "${WRITABLE_DIRS[@]}"; do
    mkdir -p "$rel/$p" && chmod -R u+rwX "$rel/$p"
  done
  php_handler "$rel"
}

remove_files() { # remove_files <release dir>: things that must never be served (old panels)
  local p
  for p in "${REMOVE_FILES[@]}"; do
    if [[ -e "$1/$p" || -L "$1/$p" ]]; then rm -rf "${1:?}/$p"; log "removed $p from the release"; fi
  done
}

fix_permissions() { # 755 folders, 644 files: suEXEC / suPHP refuse group-writable code
  find "$1" -path "$1/vendor" -prune -o -type d -exec chmod 755 {} + 2>/dev/null || true
  find "$1/vendor" -type d -exec chmod 755 {} + 2>/dev/null || true
  find "$1" -type f -not -perm 644 -exec chmod 644 {} + 2>/dev/null || true
  chmod 755 "$1/artisan" "$1"/deploy/server/*.sh 2>/dev/null || true
}

# cPanel picks a site's PHP from a handler block that MultiPHP Manager writes into the document
# root's .htaccess. The document root is now a link into the release, so the block travels with
# each release; otherwise the site falls back to the server's default (often older) PHP.
php_handler() {
  local f="$SHARED/php-handler.htaccess" ht="$1/public/.htaccess"
  if [[ "$PHP" =~ /opt/cpanel/ea-php([0-9]+)/ ]] && ! grep -q "x-httpd-ea-php${BASH_REMATCH[1]} " "$f" 2>/dev/null; then
    printf '%s\n' \
      '# php -- BEGIN cPanel-generated handler, do not edit' \
      "# Set the \"ea-php${BASH_REMATCH[1]}\" package as the default \"PHP\" programming language." \
      '<IfModule mime_module>' \
      "  AddHandler application/x-httpd-ea-php${BASH_REMATCH[1]} .php .php8 .phtml" \
      '</IfModule>' \
      '# php -- END cPanel-generated handler, do not edit' > "$f"
    log "site PHP handler: ea-php${BASH_REMATCH[1]}"
  fi
  [[ -f "$f" && -f "$ht" ]] || return 0
  sed '/BEGIN cPanel-generated handler/,/END cPanel-generated handler/d' "$ht" | sed '/./,$!d' > "$ht.rest"
  { cat "$f"; echo; cat "$ht.rest"; } > "$ht.tmp" && mv -f "$ht.tmp" "$ht"
  rm -f "$ht.rest"
}

# ------------------------------------------------------------------ database
backup() { # backup <label>: shared/backups/<app>-<utc>-<label>.sql.gz; prints its path
  local out cnf rc
  out="$BACKUPS/${APP_NAME}-$(date -u +%Y%m%d-%H%M%S)-$1.sql.gz"
  if command -v mysqldump >/dev/null 2>&1; then
    cnf="$(mktemp "$SHARED/.my.cnf.XXXXXX")"
    chmod 600 "$cnf"
    "$PHP" "$HERE/db.php" mycnf "$SHARED/.env" > "$cnf"
    set +e
    mysqldump --defaults-extra-file="$cnf" --single-transaction --quick --routines --triggers \
      --no-tablespaces --default-character-set=utf8mb4 "$(env_value DB_DATABASE)" 2>"$out.err" | gzip -6 > "$out.part"
    rc=$(( PIPESTATUS[0] + PIPESTATUS[1] ))
    set -e
    rm -f "$cnf"
    if [[ $rc -eq 0 ]] && "$PHP" "$HERE/db.php" check - "$out.part"; then
      mv -f "$out.part" "$out"; rm -f "$out.err"
      chmod 600 "$out"; echo "$out"; return 0
    fi
    log "mysqldump did not finish ($(head -c 300 "$out.err" 2>/dev/null)); trying the PHP dumper" >&2
    rm -f "$out.part" "$out.err"
  fi
  "$PHP" "$HERE/db.php" dump "$SHARED/.env" "$out" >&2 || return 1
  chmod 600 "$out"
  echo "$out"
}

restore_db() { # restore_db <file.sql.gz>: the whole database from a backup
  local cnf
  "$PHP" "$HERE/db.php" check - "$1" || { log "$(basename "$1") is not a complete backup"; return 1; }
  if command -v mysql >/dev/null 2>&1; then
    # empty first: tables the backup does not have (made by newer migrations) must not stay
    "$PHP" "$HERE/db.php" drop-all "$SHARED/.env" >/dev/null || return 1
    cnf="$(mktemp "$SHARED/.my.cnf.XXXXXX")"; chmod 600 "$cnf"
    "$PHP" "$HERE/db.php" mycnf "$SHARED/.env" > "$cnf"
    if gzip -dc "$1" | mysql --defaults-extra-file="$cnf" --default-character-set=utf8mb4 "$(env_value DB_DATABASE)"; then rm -f "$cnf"; return 0; fi
    rm -f "$cnf"
    log "the mysql client failed; trying the PHP loader"
  fi
  "$PHP" "$HERE/db.php" restore "$SHARED/.env" "$1"
}

prune_backups() {
  local listing n i
  listing="$(find "$BACKUPS" -maxdepth 1 -type f -name '*.sql.gz' -printf '%f\n' 2>/dev/null | sort)"
  [[ -n "$listing" ]] || return 0
  local -a all=()
  mapfile -t all <<< "$listing"
  n=$(( ${#all[@]} - KEEP_BACKUPS ))
  for (( i = 0; i < n; i++ )); do rm -f "$BACKUPS/${all[$i]}"; log "old backup removed: ${all[$i]}"; done
  find "$BACKUPS" -maxdepth 1 -name '*.part' -mmin +120 -delete 2>/dev/null || true
}

db_state() { # prints: empty | laravel | foreign
  local t
  t="$("$PHP" "$HERE/db.php" tables "$SHARED/.env" 2>&1)" || die "cannot reach the database: $t"
  if [[ "$t" == *migrations* ]]; then echo laravel
  elif [[ "${t%% *}" == 0 ]]; then echo empty
  else echo foreign; fi
}

has_pending() { # has_pending <release dir>: 0 when migrations are waiting
  local out
  out="$(artisan "$1" migrate:status 2>&1)" || return 0
  grep -qE '\bPending\b' <<< "$out"
}

# ------------------------------------------------------------------ hooks
# A hook is an artisan command line ("migrate --force"), or a shell command after "!".
# {NAME} in a word is filled from the first-install answers, as one argument.
declare -A ANSWERS=()
load_answers() {
  local f="${INSTALL_ENV:-}" line key val
  [[ -n "$f" && -f "$f" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=\'?([A-Za-z0-9+/=]*)\'?$ ]] || continue
    key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
    ANSWERS[$key]="$(printf '%s' "$val" | base64 -d 2>/dev/null || true)"
  done < "$f"
}

run_hook() { # run_hook <release dir> <command line>
  local dir="$1" cmd="$2" w key
  if [[ "$cmd" == '!'* ]]; then
    log "  \$ ${cmd:1}"
    (cd "$dir" && PHP_BIN="$PHP" APP_ROOT="$ROOT" bash -c "${cmd:1}")
    return
  fi
  local -a words=() args=()
  read -ra words <<< "$cmd"
  for w in "${words[@]}"; do
    while [[ "$w" =~ \{([A-Z][A-Z0-9_]*)\} ]]; do
      key="${BASH_REMATCH[1]}"
      w="${w//\{$key\}/${ANSWERS[$key]:-}}"
    done
    args+=("$w")
  done
  log "  artisan $(sed -E 's/(password|secret|token)=[^ ]*/\1=***/Ig' <<< "$cmd")"
  artisan "$dir" "${args[@]}"
}

run_stage() { # run_stage <release dir> <stage name> <commands...>
  local dir="$1" stage="$2" c
  shift 2
  [[ $# -gt 0 ]] || return 0
  log "$stage"
  for c in "$@"; do run_hook "$dir" "$c" || { log "failed: $c"; return 1; }; done
}

once_done() { grep -qxF "$1" "$ONCE_FILE" 2>/dev/null; }
mark_once() { once_done "$1" || echo "$1" >> "$ONCE_FILE"; }

run_once_hooks() { # run_once_hooks <release dir>
  local i id last=""
  for i in "${!HOOK_ONCE_IDS[@]}"; do
    id="${HOOK_ONCE_IDS[$i]}"
    once_done "$id" && continue
    [[ "$id" != "$last" ]] && log "one-time step: $id"
    last="$id"
    run_hook "$1" "${HOOK_ONCE_CMDS[$i]}" || { log "failed: ${HOOK_ONCE_CMDS[$i]}"; return 1; }
  done
  for id in "${HOOK_ONCE_IDS[@]}"; do mark_once "$id"; done
}

# ------------------------------------------------------------------ switch
switch_current() {
  ln -sfn "$1" "$ROOT/current.tmp"
  mv -Tf "$ROOT/current.tmp" "$CURRENT"
  log "current -> $(basename "$1")"
}

# The PHP CLI cannot clear the web server's OPcache. A one-off file with a random name, in the
# new release's public folder, does it when fetched once and then deletes itself.
reset_opcache() {
  local url name file
  url="$(env_value APP_URL)"
  [[ -n "$url" ]] && command -v curl >/dev/null || { log "OPcache reset skipped (no APP_URL or curl)"; return 0; }
  name=".deploy-$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n').php"
  file="$(readlink -f "$CURRENT")/public/$name"
  printf '%s\n' '<?php' 'if (function_exists("opcache_reset")) { opcache_reset(); }' \
    'clearstatcache(true);' '@unlink(__FILE__);' 'echo "ok";' > "$file"
  chmod 644 "$file"
  if [[ "$(curl -s -m 15 -o /dev/null -w '%{http_code}' "${url%/}/$name" 2>/dev/null)" == 200 ]]; then
    log "OPcache reset"
  else
    log "OPcache reset skipped (the site did not answer); PHP picks up the new files within a few minutes"
  fi
  rm -f "$file"
}

health() { # health: 0 when the site answers below 500 (or cannot be reached from the server at all)
  local url code i
  url="$(env_value APP_URL)"
  [[ -n "$url" && -n "$HEALTH_PATH" ]] && command -v curl >/dev/null || return 0
  for i in 1 2 3; do
    code="$(curl -s -m 20 -o /dev/null -w '%{http_code}' "${url%/}$HEALTH_PATH" 2>/dev/null || true)"
    [[ "$code" =~ ^[1-4][0-9][0-9]$ ]] && { log "health check ${HEALTH_PATH}: HTTP $code"; return 0; }
    sleep 3
  done
  if [[ "$code" == 000 || -z "$code" ]]; then
    log "health check skipped: the server cannot reach ${url} itself (open it in a browser)"
    return 0
  fi
  log "health check ${HEALTH_PATH}: HTTP $code"
  return 1
}

maintenance_down() { # maintenance_down <app serving visitors now>
  local app="${1:-}"
  [[ -n "$app" && -f "$app/artisan" ]] || return 0
  if artisan "$app" down --retry=30 >/dev/null 2>&1; then DOWN_APP="$app"; log "maintenance mode on"
  else log "maintenance mode could not be turned on (carrying on)"; fi
}

maintenance_up() { # brings back whichever app maintenance_down took down
  [[ -n "$DOWN_APP" ]] || return 0
  artisan "$DOWN_APP" up >/dev/null 2>&1 || rm -f "$DOWN_APP/storage/framework/down"
  DOWN_APP=""
  log "maintenance mode off"
}

# ------------------------------------------------------------------ domain folder
# The domain's document root becomes a link to current/public. Whatever was there is moved
# aside as <name>.old-<time>, never deleted. DirectAdmin also serves https from private_html,
# and an app unpacked into the domain folder may be served from its `public`: both are linked.
link_docroot() {
  [[ -n "$DOCROOT" ]] || return 0
  local doc="$HOME/$DOCROOT"
  link_one "$doc"
  if [[ "$(basename "$DOCROOT")" == public_html && "$(dirname "$doc")" == "$HOME/domains/"* ]]; then
    local dir; dir="$(dirname "$doc")"
    [[ -e "$dir/private_html" || -L "$dir/private_html" ]] && link_one "$dir/private_html"
    link_one "$dir/public"
  fi
}

link_one() { # link_one <path>
  local path="$1" moved
  if [[ -L "$path" ]]; then
    [[ "$(readlink "$path")" == "$CURRENT/public" ]] && return 0
    MOVED+=("$path|$(readlink "$path")|link")
    rm -f "$path"
  elif [[ -e "$path" ]]; then
    moved="$path.old-$(date +%s)"
    mv "$path" "$moved"
    MOVED+=("$path|$moved|dir")
    log "moved the old ${path#"$HOME"/} aside to $(basename "$moved")"
  fi
  mkdir -p "$(dirname "$path")"
  ln -s "$CURRENT/public" "$path"
  log "${path#"$HOME"/} -> current/public"
}

restore_docroot() { # put back what link_docroot moved (a first switch that failed)
  local entry path what kind
  for entry in "${MOVED[@]}"; do
    IFS='|' read -r path what kind <<< "$entry"
    rm -f "$path"
    if [[ "$kind" == link ]]; then ln -s "$what" "$path"; else mv "$what" "$path"; fi
    log "put back ${path#"$HOME"/}"
  done
  MOVED=()
}

# An in-place install being adopted kept serving while its files were copied: copy anything
# uploaded since (new files only; nothing in shared is overwritten).
sync_from_live() {
  [[ -n "$LIVE" && -d "$LIVE" ]] || return 0
  local d
  for d in "${SHARED_DIRS[@]}"; do
    [[ -d "$LIVE/$d" && ! -L "$LIVE/$d" ]] || continue
    cp -an "$LIVE/$d/." "$SHARED/$d/" 2>/dev/null || true
  done
  rm -f "$SHARED/storage/framework/down"
}

# ------------------------------------------------------------------ activate
activate() { # activate <release dir>
  local rel="$1" state live previous backup_file
  live="${LIVE:-}"
  [[ -z "$live" && -L "$CURRENT" ]] && live="$(readlink -f "$CURRENT")"
  previous="$( [[ -L "$CURRENT" ]] && readlink -f "$CURRENT" || true )"

  load_project "$rel"
  check_php
  log "$APP_NAME $(cat "$rel/REVISION" 2>/dev/null || echo '') with PHP $("$PHP" -r 'echo PHP_VERSION;')"
  remove_files "$rel"
  fix_permissions "$rel"
  prepare_shared "$rel"
  link_shared "$rel"
  load_answers

  state="$(db_state)"
  case "$state" in
    laravel)
      backup_file="$(backup pre-deploy)" || die "database backup failed; nothing was changed"
      log "backup: $(basename "$backup_file") ($(du -h "$backup_file" | cut -f1))"
      run_stage "$rel" "before" "${HOOK_BEFORE[@]}" || die "a 'before' step failed; nothing was changed"
      if [[ "$MAINTENANCE" == always ]] || { [[ "$MAINTENANCE" == pending ]] && has_pending "$rel"; }; then
        maintenance_down "$live"
      fi
      if ! run_stage "$rel" "database update" "${HOOK_MIGRATE[@]}"; then
        maintenance_up
        die "database update failed; the old version stays live. Backup: $(basename "$backup_file")"
      fi
      if ! run_stage "$rel" "after the database update" "${HOOK_AFTER_MIGRATE[@]}" || ! run_once_hooks "$rel"; then
        maintenance_up
        die "a step after the database update failed; the old version stays live. Backup: $(basename "$backup_file")"
      fi
      ;;
    empty)
      [[ -n "${INSTALL_ENV:-}" && -f "$INSTALL_ENV" ]] || die "the database is empty and there are no install answers (deploy.ps1 -Setup)"
      run_stage "$rel" "first install" "${HOOK_INSTALL[@]}" || die "first install failed"
      for id in "${HOOK_ONCE_IDS[@]}"; do mark_once "$id"; done
      ;;
    foreign)
      die "the database has tables but no Laravel migrations table: wrong database in shared/.env?"
      ;;
  esac

  run_stage "$rel" "preparing the release" "${HOOK_AFTER[@]}" || { maintenance_up; die "a release step failed; the old version stays live"; }

  sync_from_live
  switch_current "$rel"
  maintenance_up
  link_docroot
  reset_opcache
  run_stage "$CURRENT" "after the switch" "${HOOK_AFTER_SWITCH[@]}" || log "an after-switch step failed (the release is live)"

  if ! health; then
    if [[ -n "$previous" && -d "$previous" ]]; then
      log "the new release does not answer: switching back to $(basename "$previous")"
      switch_current "$previous"
      reset_opcache
    elif [[ ${#MOVED[@]} -gt 0 ]]; then
      log "the new release does not answer: putting the old site back"
      # Only the old code is left, so the database goes back to the state it expects.
      if [[ -n "${backup_file:-}" && -n "$LIVE" ]]; then
        maintenance_down "$LIVE"
        if restore_db "$backup_file"; then log "database restored from $(basename "$backup_file")"; backup_file=""
        else log "restoring the database failed: deploy.ps1 -Restore $(basename "$backup_file")"; fi
      fi
      restore_docroot
      maintenance_up
      rm -f "$CURRENT"
    else
      log "the new release does not answer and there is nothing earlier to switch back to"
    fi
    [[ -n "${backup_file:-}" ]] && log "the database was updated; to undo that too: deploy.ps1 -Restore $(basename "$backup_file")"
    exit 3
  fi
}

prune() {
  local active listing keep_from i
  active="$(readlink -f "$CURRENT" 2>/dev/null || true)"
  listing="$(find "$RELEASES" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort)"
  local -a all=()
  [[ -n "$listing" ]] && mapfile -t all <<< "$listing"
  keep_from=$(( ${#all[@]} - KEEP_RELEASES ))
  for (( i = 0; i < keep_from; i++ )); do
    [[ "$RELEASES/${all[$i]}" == "$active" ]] && continue
    rm -rf "${RELEASES:?}/${all[$i]}"
    log "old release removed: ${all[$i]}"
  done
}

rollback() {
  local active previous
  active="$(readlink -f "$CURRENT" 2>/dev/null || true)"
  [[ -n "$active" ]] || die "no current release"
  previous="$(find "$RELEASES" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort | awk -v a="$(basename "$active")" '$0 < a' | tail -n1)"
  [[ -n "$previous" ]] || die "no earlier release to go back to"
  load_project "$RELEASES/$previous"
  link_shared "$RELEASES/$previous"
  # Code only: the database keeps its newer tables. Restore a backup to go back fully.
  run_stage "$RELEASES/$previous" "preparing the release" "${HOOK_AFTER[@]}" || true
  switch_current "$RELEASES/$previous"
  reset_opcache
  run_stage "$CURRENT" "after the switch" "${HOOK_AFTER_SWITCH[@]}" || true
  artisan "$CURRENT" up >/dev/null 2>&1 || true
  # The release rolled back from is moved out of the way so the next rollback goes further back.
  mv "$active" "$RELEASES/.rolled-back-$(basename "$active")"
  log "rolled back to $previous"
}

main() {
  mkdir -p "$RELEASES" "$SHARED"
  case "${1:-}" in
    --rollback) rollback ;;
    --dir)
      [[ -d "${2:-}" ]] || die "--dir needs an extracted release directory"
      local id="${RELEASE_ID:-$(date -u +%Y%m%d%H%M%S)}"
      local target="$RELEASES/$id"
      [[ "$(readlink -f "$2")" == "$(readlink -f "$target")" ]] || { rm -rf "$target"; cp -a "$2" "$target"; }
      activate "$target"
      prune || log "removing old releases failed (the new release is live)"
      prune_backups || true
      ;;
    "" | -h | --help) sed -n '2,13p' "$0"; exit 64 ;;
    *)
      local tarball="$1" id target
      [[ -f "$tarball" ]] || die "release archive $tarball not found"
      if [[ -f "$tarball.sha256" ]]; then
        (cd "$(dirname "$tarball")" && sha256sum -c "$(basename "$tarball").sha256" >/dev/null) || die "checksum mismatch for $tarball"
        log "checksum verified"
      fi
      id="${RELEASE_ID:-$(date -u +%Y%m%d%H%M%S)}"
      target="$RELEASES/$id"
      rm -rf "$target" && mkdir -p "$target"
      tar -xzf "$tarball" -C "$target" || { rm -rf "$target"; die "the archive could not be unpacked"; }
      log "unpacked release $id ($(cat "$target/REVISION" 2>/dev/null || echo 'no revision'))"
      local rc=0
      set +e
      ( set -e; activate "$target" )
      rc=$?
      set -e
      if [[ $rc -ne 0 ]]; then
        # A release that never went live is removed so it is not mistaken for one that did.
        [[ "$(readlink -f "$CURRENT" 2>/dev/null)" == "$target" ]] || rm -rf "$target"
        exit "$rc"
      fi
      load_project "$target"
      prune || log "removing old releases failed (the new release is live)"
      prune_backups || true
      ;;
  esac
  log "done"
}

main "$@"
