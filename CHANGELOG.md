# Changelog

## 1.3.0 — 2026-12-16

- `php_memory_limit` in project.json: every PHP the cron job starts uses it, and so does every PHP
  those start (the scheduler's jobs, an app's own `php artisan` calls), through an extra settings
  folder (`bin/php.d`, via `PHP_INI_SCAN_DIR`) after the server's own. Hosts often give the PHP
  command line 128M: a large app could not even start, and an install's child processes failed
  without stopping it. `-Check` reports the limit, and fails if it does not apply.

## 1.2.2 — 2026-12-16

- `home_dir` in a client file: for hosts whose accounts live in `/home2`, `/home3` and so on. The
  cron line `-Setup` printed always said `/home/<user>`, which does not exist there.

## 1.2.1 — 2026-12-16

- Hooks and `-Artisan` run PHP with no time limit. Some hosts' PHP command line reads the web
  `php.ini`, whose 30 to 300 second limit stopped long installs and migrations part-way.

## 1.2.0 — 2026-12-16

- Taking over an in-place install whose `public/storage` is a real folder (a host that refused the
  storage link) copies its files into `shared/storage/app/public`, without overwriting any.

## 1.1.1 — 2026-12-16

- `-Setup` printed "PHP 8.3 or newer" instead of the project's `php_min` when the client file had
  `env` values: a loop variable in `-Setup` hid the project settings (PowerShell names ignore case).

## 1.1.0 — 2026-12-16

- `-Cleanup`: lists, then removes, what is left once the new layout runs: the adopted old
  install's application files (only names a Laravel app has; anything else is kept and listed),
  folders the first deploy moved aside, rolled-back releases and failed uploads. It waits two days
  after a takeover, refuses while a cron line still runs the old install or the live release is
  not OK, and never touches the docroot link. See docs/COMMANDS.md.
- Takes over an install that already uses `releases/`, `shared/` and `current` (an earlier deploy
  script): a client file with no `db` and no `legacy_path` uses the server's `shared/.env` as it is.
  `-Check` reports it. See docs/ADOPTING.md.
- A cron line that runs `schedule:run` in `current/` beside the runner is reported by `-Check` and
  commented out by the next successful deploy: the runner starts the scheduler itself.
- The server scripts pass ShellCheck, which the self-tests run when it is installed. Fixes checks
  that read the crontab or `mv --help` through `grep -q` under `pipefail`, which could report
  "not found" at random.

## 1.0.2 — 2026-12-16

- A first deploy onto an old install that fails now also removes its copies of the old
  folders (`storage`, uploads). Before, the next attempt reused the stale copy, so files the
  old site wrote in between were left out. Found on the second live adoption.

## 1.0.1 — 2026-12-16

- A `.env` saved on Windows (CRLF line ends) no longer breaks `mysqldump` or the health
  check: the shell helpers drop the CR, and `shared/.env` is converted to LF once. Found on
  the first live adoption, where the backup fell back to the PHP dumper.

## 1.0.0 — 2026-12-16

First release. Grew out of ShopCore One's FTP deploy scripts, made general for every project.

- Windows client (`deploy.ps1`, also PowerShell 7 on macOS and Linux): setup, check, deploy,
  info, log, status, backup with download, restore, rollback, maintenance, allowed artisan
  commands, `-All` clients.
- Server runner for one cron job: releases with an atomic switch, backup before every update,
  migrations with maintenance only when needed, one-time hooks, health check with automatic
  switch-back, adoption of in-place installs with full restore if the first deploy fails,
  nightly backups, scheduler and queue.
- PHP dumper and loader for hosts without `mysqldump`; every backup checked for completeness.
- Composer package (`vendor/bin/cpanel-deploy install`) and installers without Composer.

Tested end to end with Smart Ops: an install of the November 2026 version with data in every
table, taken over through FTP and upgraded to the booking release; every original row and
column compared after the upgrade, and after a failed first deploy that was rolled back.
