# Settings

Two files per project: `deploy/project.json` describes the app and is committed;
`deploy/clients/<name>.json` describes one server and is never committed.

## project.json

| Key | Default | Meaning |
| --- | --- | --- |
| `app` | required | Short name: lower-case letters, digits, `.`, `_`, `-`. Used in backup file names |
| `php_min` | `8.3.0` | Lowest PHP the app runs on. The server uses the newest PHP that meets it |
| `php_extensions` | Laravel's list | Required extensions. A missing one fails the checks |
| `php_extensions_optional` | `gd intl zip` | Reported as warnings |
| `php_functions` | `proc_open` ... | Functions that must not be disabled |
| `build` | none | Commands run on the PC before packing, in the project folder |
| `require_files` | none | Files that must exist after the build (`vendor/autoload.php`, `public/build/manifest.json`) |
| `exclude` | none | Paths left out of the release, from the project root. `*` works |
| `shared_dirs` | `storage` | Folders kept between releases in `shared/` (for example `public/uploads`) |
| `shared_files` | `.env` | Files kept between releases in `shared/` |
| `writable_dirs` | `bootstrap/cache` | Folders made writable in each release |
| `remove_files` | none | Deleted from each release before it goes live (old web panels) |
| `env_example` | `deploy/env.example` | The `.env` a new install starts from |
| `env_required` | `APP_KEY APP_URL DB_DATABASE DB_USERNAME` | Must not be empty in `shared/.env` |
| `env_add` | none | `{"KEY": "value"}` added to `shared/.env` only when the key is missing |
| `hooks.install` | `migrate --force` | First install on an empty database. `{NAME}` is filled from the client's `install` answers |
| `hooks.before` | none | Before the database update |
| `hooks.migrate` | `migrate --force` | The database update |
| `hooks.after_migrate` | none | After it (for example `permissions:sync`) |
| `hooks.once` | none | `{"name": [commands]}`: each name runs once per server, after `after_migrate`. A first install marks them done |
| `hooks.after` | `storage:link --force`, `optimize` | In the new release, before the switch |
| `hooks.after_switch` | `queue:restart` | After the switch; a failure here is logged, not fatal |
| `maintenance` | `pending` | `pending`: only while migrations are waiting; `always`; `never` |
| `health_path` | `/up` | Checked after the switch; empty to skip |
| `keep_releases` | `5` | Releases kept for rollback (at least 2) |
| `keep_backups` | `14` | Backups kept in `shared/backups` |
| `backup_hour` | `2` | Hour (server time) of the nightly backup |
| `scheduler` | `schedule:run` | Artisan command run every minute; empty for none |
| `queue` | none | Artisan command run every minute for up to 58 seconds, for example `queue:work --stop-when-empty --max-time=50` |
| `php_memory_limit` | `""` | Optional, for example `512M`. Every PHP the cron job starts uses this memory limit, and so do the PHP processes those start (the scheduler's jobs, an app's own `php artisan` calls). Hosts often give the command line 128M, less than a large app needs to start |
| `artisan_allowed` | `about migrate:status ...` | Commands `-Artisan` may run |

A hook is an artisan command line, split on spaces. A leading `!` runs a shell command in the
release folder instead (with `PHP_BIN` and `APP_ROOT` set).

## clients/<name>.json

| Key | Meaning |
| --- | --- |
| `host` | The server: its name or IP address |
| `ftp_host` | FTP server name when it differs from `host` (use the name on the server's certificate) |
| `ftp_port` | Default 21 |
| `ftp_tls` | `require` (default), `insecure` (encrypted, certificate not checked) or `none` |
| `ftp_user` | Default: `cpanel_user` |
| `ftp_password` | Optional. Otherwise the `CPANEL_DEPLOY_FTP_PASSWORD` environment variable, or asked for |
| `ftp_path_prefix` | When the FTP account does not start in the home folder |
| `cpanel_user` | The account name |
| `home_dir` | Optional. The home folder when it is not `/home/<cpanel_user>`, for example `/home2/acme` (cPanel > General Information > Home Directory). Used in the cron line `-Setup` prints |
| `remote_root` | The app's folder under home, for example `apps/smartops`. Must not be inside an old install |
| `docroot` | The domain's document root under home, as cPanel > Domains shows it |
| `app_url` | The site's address, with `https://` |
| `php_bin` | Optional full path of the PHP to use, for example `/opt/cpanel/ea-php84/root/usr/bin/php` |
| `legacy_path` | Optional. Folder of an app uploaded the old way, to adopt on the first deploy |
| `db` | New installs: `{"name", "user", "password", "host", "port"}`. Leave out, with no `legacy_path`, for a server that already has `shared/.env` (docs/ADOPTING.md) |
| `env` | New installs: extra `.env` values, `{"MAIL_HOST": "..."}` |
| `install` | New installs: first-install answers, `{"ADMIN_EMAIL": "..."}`, used as `{ADMIN_EMAIL}` in `hooks.install` |
