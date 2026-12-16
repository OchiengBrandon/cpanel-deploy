# How a deploy works

## The pieces

```
 Your PC                               The server (cPanel account)
 ─────────────────────────             ───────────────────────────────────────────────
 deploy/deploy.ps1                     ~/<remote_root>/
   reads project.json                    bin/        cron.sh, activate.sh, preflight.sh,
   reads clients/<name>.json                         db.php, manifest.php, deploy.conf,
   builds, packs, uploads  ── FTP ──▶                project.json
   waits, prints the log   ◀── FTP ──    incoming/   what the PC drops, and the results
                                         releases/   one folder per release
                                         current  -> releases/<id>
                                         shared/     .env, storage/, uploads, backups/
                                       ~/<docroot>  -> <remote_root>/current/public

 cPanel > Cron Jobs, every minute:  /bin/bash ~/<remote_root>/bin/cron.sh
```

The PC never runs anything on the server. It drops files into `incoming/` over FTP and reads
the results back. The cron job does the work with the server's own PHP, so the host needs no
SSH and no shell functions enabled for the web.

## Setup (`-Setup`), once per server

1. Uploads the runner scripts and `project.json` to `bin/`.
2. Writes `bin/deploy.conf`: the domain folder (`docroot`), the PHP to use (`php_bin`, empty
   means "find one"), and the old install to adopt (`legacy_path`), if any.
3. For a **new** install: writes a `.env` from the project's `env.example` with a new random
   `APP_KEY`, `APP_URL` and the database login, and uploads it as `incoming/env.new`. The
   first-install answers (`install` in the client file) go up base64-encoded as
   `incoming/install.env`. An existing `shared/.env` is never replaced.
4. For an **existing** install (`legacy_path`): uploads nothing else. Its own `.env` is used.
5. Prints the cron line to add in cPanel.

## Check (`-Check`)

Uploads the runner again (so the checks are this version's), drops `check.request`, and prints
`check.log`. Changes nothing. [FAIL] items stop a deploy; [WARN] items are advice.

It checks the PHP version and extensions the project needs, disabled functions, tools (`tar`,
`mysqldump`, `curl`, `crontab`), write access, folder modes the web server needs, the domain
folder, the database connection, `APP_KEY`, `APP_DEBUG`, disk space, and for an old install:
its `.env`, the size of what will be copied, and cron lines that run it.

## Deploy

### On the PC

1. Refuses to go on with uncommitted changes (unless `-AllowDirty`); with `-SkipPull` it does not
   `git pull`.
2. Runs the project's `build` commands (Composer without dev packages, npm build...).
3. Checks the `require_files` exist (vendor, the built assets).
4. Packs `dist/release.tar.gz` from a file list built on the PC. Excluded: `.git` folders at any
   depth, `node_modules`, `.env`, `deploy/clients`, `storage`, and the project's `exclude` list.
   Writes `REVISION` (commit, branch, time) into the release, and a SHA-256 checksum file.
5. Uploads the archive (resumes if cut off, retries three times), then the checksum file last:
   the checksum file is the signal that the upload is complete.
6. Waits for `incoming/STATUS` to change, then prints the server's log for this deploy.

### On the server (cron.sh, then activate.sh)

1. **Waits for a whole upload.** Nothing happens until the archive matches its checksum.
2. **Lock.** One job at a time (a lock older than 45 minutes is treated as stale).
3. **Takes the release's own scripts** from the archive, so each release deploys itself with the
   scripts it was tested with. `cron.sh` replaces itself only after a successful deploy.
4. **Finds PHP:** `php_bin` if set, else the newest command-line PHP that meets `php_min`
   (cPanel `ea-php*`, CloudLinux `alt-php*`, DirectAdmin `/usr/local/php*`). `php-cgi` is ignored.
5. **Server checks** (preflight, deploy mode). A [FAIL] stops here; nothing has changed.
6. **Settings:** `shared/.env` from `-Setup`, or **adoption** of the old install (see
   [ADOPTING.md](ADOPTING.md)), or stop if there is neither.
7. **Unpacks** to `releases/<time>/`, removes `remove_files` (old panels such as `ops.php`),
   sets 755/644 permissions, links `shared_dirs` and `shared_files` into the release, adds
   missing `env_add` keys to `shared/.env`, checks `env_required`, and puts cPanel's PHP handler
   block into `public/.htaccess` so the site runs on the same PHP as the deploy.
8. **Looks at the database:**
   - Laravel tables there → an **update**: go to 9.
   - Empty → a **first install**: runs the `install` hooks with the `-Setup` answers, marks the
     `once` hooks as done, deletes the answers. Go to 13.
   - Tables but no `migrations` table → stops: wrong database in `.env`.
9. **Backup.** `mysqldump` (single transaction), or the PHP dumper if that fails. The file must
   end with the dump's end marker. If the backup fails, the deploy stops; nothing has changed.
10. **`before` hooks.**
11. **Maintenance mode** on the live version, only if migrations are waiting (`maintenance`:
    `pending`, the default; or `always` / `never`).
12. **`migrate` hooks**, then **`after_migrate`** hooks, then any **`once`** hooks not run on this
    server before. If any fails: maintenance off, the old version stays live, the new release
    folder is deleted, and the log names the backup to restore if needed.
13. **`after` hooks** in the new release (`storage:link`, `optimize`...).
14. **Switch.** Files uploaded to an adopted install since its copy are copied over, then
    `current` is pointed at the new release in one atomic rename. Maintenance off.
15. **Domain folder.** If `docroot` is not yet a link to `current/public`, whatever is there is
    moved aside as `<name>.old-<time>` (never deleted) and the link is made. On DirectAdmin,
    `private_html` and `public` beside `public_html` are linked too.
16. **OPcache.** A one-off PHP file with a random name in the new release clears the web
    server's OPcache when fetched once, and deletes itself.
17. **`after_switch` hooks** (`queue:restart`).
18. **Health check.** Fetches `APP_URL` + `health_path` (three tries). Below 500 is healthy. If the
    server cannot reach its own site at all, the check is skipped and logged.
    - Unhealthy with an earlier release → switched back to it.
    - Unhealthy on a first adoption → the database is restored from step 9's backup and the old
      folder is put back: the old site is exactly as it was.
19. **Cleanup.** Keeps `keep_releases` releases and `keep_backups` backups. On a first adoption,
    the old install's cron lines are commented out.
20. **Result** in `incoming/STATUS` (`OK <revision>` or `FAILED`) and `incoming/deploy.log`. A
    failed archive is kept as `incoming/release.failed.tar.gz`.

## Every minute, after any job

- The app's scheduler (`scheduler`, default `schedule:run`) and queue (`queue`, if set) run from
  the live release.
- Once a day at `backup_hour` (server time), a database backup.

## Other jobs

Each is a file the PC drops into `incoming/`, handled at the next minute:

| Request | Result file | Notes |
| --- | --- | --- |
| `check.request` | `check.log` | |
| `info.request` | `info.txt` | |
| `backup.request` | `backup.log`, `backup-latest.sql.gz` | the PC downloads, then deletes the copy |
| `restore.request` (file name) | `restore.log` | checks the file is complete, backs up the database as it is, empties it, loads the file |
| `rollback.request` | `STATUS` | code only; the rolled-back release is set aside so a second rollback goes further back |
| `maintenance.request` (`on`/`off`) | `STATUS` | |
| `artisan.request` (command line) | `artisan.log` | first word must be in `artisan_allowed`; no shell characters |
