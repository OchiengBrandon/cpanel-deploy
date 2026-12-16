# Commands

Run from the project folder: `.\deploy\deploy.ps1 [options]`. If execution policy blocks it:
`powershell -ExecutionPolicy Bypass -File deploy\deploy.ps1 ...`.

## Choosing the server

| Option | Meaning |
| --- | --- |
| `-Client <name>` | Uses `deploy/clients/<name>.json`. With one client file it can be left out |
| `-All` | Every client file, one after another. Stops nothing on a failure; lists failures at the end |

## Actions (one per run)

| Option | Waits up to | Result |
| --- | --- | --- |
| *(none)* | `-WaitMinutes`, default 20 | Build, upload, go live |
| `-Setup` | | Uploads the runner; prints the cron line |
| `-Check` | 3 min | Server checks. Throws if any [FAIL] |
| `-Info` | 3 min | Live release, releases, backups, PHP, disk |
| `-Log` | | The last 100 lines of the server log, and `STATUS` |
| `-Status` | | `STATUS` only. With `-All`, one line per client |
| `-Backup` | 20 min | Downloads to `backups/<client>/` |
| `-Restore <file>` | 30 min | Type the client name to confirm, or add `-Yes` |
| `-Rollback` | 5 min | Previous release |
| `-Maintenance on` / `off` | 5 min | |
| `-Artisan "<command>"` | 10 min | Only commands in `artisan_allowed` |

## Deploy options

| Option | Meaning |
| --- | --- |
| `-SkipBuild` | Pack what is already built |
| `-SkipPull` | Do not `git pull` first |
| `-AllowDirty` | Deploy with uncommitted changes (`REVISION` says so) |
| `-DryRun` | Build and pack only; `dist/release.tar.gz` is left for inspection |
| `-Yes` | No confirmation for `-Restore` (for scripts) |

## Examples

```powershell
# Every client gets the new version
.\deploy\deploy.ps1 -All

# What would go up
.\deploy\deploy.ps1 -DryRun

# Pending migrations on one client
.\deploy\deploy.ps1 -Client acme -Artisan "migrate:status"

# Undo a bad data change: list backups, then restore one
.\deploy\deploy.ps1 -Client acme -Info
.\deploy\deploy.ps1 -Client acme -Restore smartops-20261216-020100-nightly.sql.gz
```
