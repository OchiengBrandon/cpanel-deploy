# Adding features to the tool

The tool is built in layers, so most new features touch one layer only.

| Layer | File | Add here |
| --- | --- | --- |
| Command on the PC | `client/deploy.ps1` | a new switch, and a `Do-*` function |
| Transport | `client/deploy.ps1` (`FtpPut`, `FtpGet`, `FtpDelete`) | SFTP or SSH: same four functions |
| Request queue | `server/cron.sh` | a `<name>.request` handler, writing `<name>.log` |
| Release activation | `server/activate.sh` | a new stage, or a hook stage |
| Project settings | `server/manifest.php` | a new key with a default; the scripts read it as a variable |
| Checks | `server/preflight.sh` | an `ok` / `warn` / `bad` line |
| Database | `server/db.php` | a new action |

## Adding a server job (example: clear caches)

1. `server/cron.sh`: a function that returns unless `$IN/clear.request` exists, takes the lock,
   calls `need_live`, does the work, writes `$IN/clear.log`, drops the lock. Add it to the list
   of jobs at the bottom.
2. `client/deploy.ps1`: a `-Clear` switch that calls `AskFor 'clear.request' 'clear.log' '' 'result' 5`.
3. `docs/COMMANDS.md`, `docs/FLOW.md`, `CHANGELOG.md`, and a test in `tests/run.sh`.

## Adding a project setting

1. `server/manifest.php`: add the key to `$defaults`, and print it with `$scalar` or `$list`.
2. Use the variable in the server scripts.
3. `templates/project.json` and `docs/CONFIGURATION.md`.

## Rules

- Server scripts run under bash 4.2 and newer: no `set -u`, no `${var@Q}`, no `mapfile -d`.
- Nothing on the server may be reachable from the web.
- Every change that touches data takes a backup first and can be undone.
- A step that fails leaves the live site as it was.
- Run `tests/run.sh`, and the end-to-end scenario in `tests/e2e/` for changes to deploy steps.
- Bump `VERSION` and add a line to `CHANGELOG.md`. Projects update with `composer update` and
  `vendor/bin/cpanel-deploy install`.

## Ideas not built yet

- SFTP transport where the host offers SSH.
- Notifications (email or WhatsApp) when a deploy or nightly backup fails.
- Backups of `shared/` files (uploads) next to the database backups, and off-site copies.
- Deploying to a staging folder first, with a promote command.
- Checking the release's PHP syntax on the server before the switch.
- A status page in the PC tool listing every client's live revision (`-Status -All` is the start).
