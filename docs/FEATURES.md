# Features

## Deploying

- Build on the PC (any commands: Composer, npm, Vite), pack one archive, upload over FTP or FTPS.
- Upload resumes when cut off and retries; the server acts only once the checksum matches.
- One folder per release; the site switches in one atomic symlink rename.
- The release deploys itself with the server scripts it was packed with.
- `REVISION` in every release: commit, branch and time, shown by `-Info` and in `STATUS`.
- Refuses to deploy uncommitted changes unless asked (`-AllowDirty`); `-DryRun` builds and packs only.
- Packs without nested `.git` folders, `node_modules`, `.env`, client files or local storage.
- `-All` deploys the same build to every client, one after another, and reports which failed.

## Keeping data safe

- Database backup before every update; no backup, no deploy.
- `mysqldump` with a single consistent transaction, or a PHP dumper where `mysqldump` is missing
  or fails. Every backup must end with an end marker; a cut-off file is never used.
- Nightly backup at a set hour; old backups pruned (`keep_backups`).
- `-Backup` downloads a backup to the PC.
- `-Restore` takes a backup of the database as it is first, then replaces it completely.
- `.env`, `storage` and upload folders live in `shared/` and are linked into every release.
- An existing `.env` is never overwritten by `-Setup`.
- `APP_KEY` is kept when an old install is adopted, so encrypted data stays readable and
  sign-ins stay valid.

## Failing safely

- Server checks before every deploy; a failed check changes nothing.
- A failed backup, `before` hook, migration or later hook leaves the old version live and takes
  maintenance mode off.
- Health check after the switch; an unhealthy release is switched back by itself.
- A first adoption that fails puts the old database and the old folder back.
- Maintenance mode only while migrations run (configurable).
- One job at a time, with a stale-lock timeout.
- Works with bash 4.2 (CentOS 7 cPanel) and newer; keeps Unix line endings even when Git on
  Windows converts them.

## Taking over old installs

- Adopts an app that was uploaded in place: copies its `.env`, `storage` and upload folders,
  keeps the old folder untouched for fallback.
- Takes over an install that an earlier script already deployed into `releases/` and
  `shared/`, as it is, and turns off a second scheduler cron line.
- Copies files uploaded to the old install while the deploy was running.
- Comments out the old install's cron lines once the new version is live.
- Removes old web panels (`ops.php`, `setup.php`) from every release.

## Hosting quirks handled

- Finds the right PHP among cPanel `ea-php`, CloudLinux `alt-php` and DirectAdmin builds; skips
  `php-cgi`.
- Writes cPanel's MultiPHP handler into each release's `.htaccess` so the web uses the same PHP.
- Clears the web server's OPcache after a switch with a one-off self-deleting file.
- Links DirectAdmin's `private_html` and `public` beside `public_html`.
- Sets 755/644 permissions (suEXEC and suPHP refuse group-writable files).
- Explains FTP failures: wrong password, TLS name mismatch, unreachable host.

## Running the app

- Runs the scheduler and the queue every minute from the same cron job.
- `-Maintenance on|off`, `-Artisan` for an allowed list of commands, `-Log`, `-Status`, `-Info`.

## Per project

- `project.json`: PHP version and extensions, build, shared folders, files to remove, `.env`
  keys to add, hooks for each stage, one-time hooks, health path, retention, allowed commands.
- Hooks are artisan commands, or shell commands with a leading `!`.
- One-time hooks run once per server (for example, resetting roles in a major upgrade).

## Not done (see EXTENDING.md)

SFTP or SSH transport, notifications, several databases per app, file (storage) backups.
