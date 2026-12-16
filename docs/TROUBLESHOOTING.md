# Problems and fixes

Start with `deploy.ps1 -Log` (what the server did) and `deploy.ps1 -Check` (what it needs).

| You see | Do this |
| --- | --- |
| "No deploy result after 20 minutes" | The cron job is missing or wrong. cPanel > Cron Jobs: the line `-Setup` printed, every minute. Then `-Log` |
| FTP: wrong user or password (curl 67) | Check `ftp_user` and the password. cPanel's main account user is the cPanel username |
| FTP: TLS problem (curl 35, 60, 64) | Set `ftp_host` to the name on the server's certificate (the server hostname from the hosting email), or `"ftp_tls": "insecure"` |
| FTP: cannot reach (curl 7, 28) | Check `host`, `ftp_port`, and that your network allows FTP |
| FTP: folder refused (curl 9) | The FTP account does not start in the home folder: set `ftp_path_prefix`, or use the main cPanel account |
| [FAIL] PHP ... needs 8.x | cPanel > MultiPHP Manager: choose a newer PHP for the domain. If several are installed, set `php_bin` (the check lists them) |
| [FAIL] PHP extensions missing | cPanel > Select PHP Version > Extensions; or the check names another PHP that has them |
| [FAIL] disabled PHP functions | Ask the host to enable them for the command line (`proc_open` is needed by the scheduler) |
| [FAIL] database | The `.env` login is wrong, or the user lacks rights on the database (cPanel > MySQL Databases > Add user to database, All Privileges) |
| "database backup failed; nothing was changed" | Disk quota, or the database user cannot lock tables. `-Log` shows mysqldump's message |
| "database update failed; the old version stays live" | The migration's error is in the log above it. Fix the code, deploy again |
| "the new release did not answer" | It was switched back. Open the site's log: `shared/storage/logs/` in File Manager |
| Error 500 after a deploy | `-Check`; then `shared/storage/logs/laravel-*.log`. Often the web PHP differs from the command-line PHP: check MultiPHP Manager |
| Old site still shows | `docroot` is not the folder the domain is served from. Compare with cPanel > Domains |
| 403 Forbidden | Home folder mode: `-Check` says which folder blocks the web server |
| New code only shows after a few minutes | The host's PHP keeps paths cached; the OPcache reset could not reach the site (`-Log`). It catches up by itself |
| Uploaded files missing | They must be in a `shared_dirs` folder. Files saved elsewhere in the release are lost on the next deploy |
| Site stuck on "back soon" | `-Maintenance off` |
| A deploy seems stuck | A lock older than 45 minutes clears itself. `-Log` shows the last step |
| `deploy/server/*.sh has Windows line endings` | `git add --renormalize deploy` and commit |
