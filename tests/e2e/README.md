# End-to-end scenario

Run before each release of the tool, on a Linux machine with PHP 8.4, MariaDB, vsftpd,
PowerShell 7 and cron (`apt install mariadb-server vsftpd cron powershell`).

## Set-up

1. A user `navipos` with home `/home/navipos` (mode 711) and an FTP login (vsftpd with TLS,
   port 2121, chroot to home).
2. A PHP 8.4 at `/opt/cpanel/ea-php84/root/usr/bin/php` (a link is enough) and an older PHP
   on the path, as on cPanel.
3. The old app at `/home/navipos/<domain>`, with its own `.env`, its database filled:
   its seeders, then `fill.php <db> students:40 orders:60 ...` for rows in every table.
   A file in `public/uploads` and in `storage/app/public`. Its old `ops.php`.
4. An old cron line for it in `navipos`'s crontab.
5. `fingerprint.php <db> save fp.json`: a hash of every original column of every table.
6. A web server as `navipos`: `php -S 127.0.0.1:8099 router.php` (serves the domain folder,
   following links per request, like Apache).
7. A loop that runs `bin/cron.sh` as `navipos` every 10 seconds (stands in for cPanel's cron).

## Steps and what must hold

| Step | Expect |
| --- | --- |
| `-Setup`, `-Check` | All checks pass; the old app, its `ops.php` and its cron line are reported |
| Deploy | Adopted, backup, migrations, `once` hooks, switch, health 200, old cron commented |
| `fingerprint.php compare` | Every original table unchanged, except migrations, roles, permissions, cache, sessions |
| Web | `/up`, `/login` 200; `/ops.php`, `/setup.php` 404; uploads 200; `APP_KEY` unchanged; staff pages open for an old user |
| Second deploy | No maintenance (nothing to migrate); two releases |
| `-Info`, `-Artisan "migrate:status"`, `-Artisan "db:wipe"` | Shown; shown; refused |
| `-Backup` | File downloaded; contains the data |
| `-Restore` after deleting rows | Rows back; a before-restore backup exists |
| `-Rollback` | Previous release live |
| `-Maintenance on/off` | 503, then 200 |
| Deploy with a failing migration | Old release live, maintenance off, failed release removed |
| Deploy where `/up` answers 500 | Switched back to the previous release |
| First deploy (reset to the old app) where `/up` answers 500 | Database restored: same tables, same migrations, every row; old `public` back; old cron untouched |
| Same deploy again, healthy | Adopted as above |

The scenario as run for 1.0.0 is in the CHANGELOG.
