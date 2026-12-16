# cpanel-deploy

Deploy PHP and Laravel apps from your PC to cPanel or DirectAdmin hosting over FTP.
No SSH. One cron job on the server does the work.

- **Zero-downtime releases.** Each deploy is a new folder; the site switches with one symlink.
- **Backup first, every time.** The database is backed up before anything changes; a failed
  backup stops the deploy.
- **Safe failure.** If a migration fails, the old version stays live. If the new version does not
  answer after the switch, it is switched back by itself.
- **Takes over old installs.** An app uploaded the old way (files over FTP, `ops.php` to migrate)
  is adopted in place: its `.env` and `APP_KEY`, `storage` and uploads are kept, and its old cron
  lines are turned off.
- **One tool for every project and every client.** Each project describes itself in
  `deploy/project.json`; each server is one file in `deploy/clients/`. `-All` deploys to every client.
- **No web panel.** Nothing that runs commands is ever reachable from a browser.

Licensed, not sold: see [LICENSE](LICENSE).

## Quick start

On your PC you need Git, PHP and Composer, Node (if the app builds assets), and Windows 10 or
newer (it includes `curl.exe` and `tar`). PowerShell 7 on macOS or Linux works too.

**1. Put the tool into a project** (once; again to update it).

The repository is private, so each project tells Composer where it is, once:

```powershell
composer config repositories.cpanel-deploy vcs https://github.com/OchiengBrandon/cpanel-deploy
composer require --dev ochiengbrandon/cpanel-deploy
vendor\bin\cpanel-deploy install
```

Composer asks for a GitHub token the first time (a fine-grained token with read access to this
repository). To update a project later: `composer update ochiengbrandon/cpanel-deploy`, then
`vendor\bin\cpanel-deploy install` again, and commit the `deploy/` changes.

or, without Composer, from a copy of this repository:

```powershell
.\install.ps1 -Project C:\code\my-app
```

This creates `deploy/` in the project. Fill in `deploy/project.json` ([reference](docs/CONFIGURATION.md#projectjson))
and commit it.

**2. Describe the server.** Run the deploy once: it creates `deploy/clients/<name>.json` from the
example. Fill it in ([reference](docs/CONFIGURATION.md#clientsnamejson)). Git ignores it.

**3. Set up, check, deploy:**

```powershell
.\deploy\deploy.ps1 -Client acme -Setup     # uploads the runner, prints the cron line to add in cPanel
.\deploy\deploy.ps1 -Client acme -Check     # server checks; changes nothing
.\deploy\deploy.ps1 -Client acme            # build, upload, go live
```

## Commands

| Command | What it does |
| --- | --- |
| `deploy.ps1 -Client X` | Build, pack, upload and go live. Prints the server's log |
| `-Setup` | Upload the runner and settings. A new install also gets a `.env` and first-install answers |
| `-Check` | Server checks: PHP version and extensions, folders, database, disk, old install, old cron lines |
| `-Info` | Live release, releases kept, backups, PHP, disk use |
| `-Log`, `-Status` | The server's deploy log, or the last result |
| `-Backup` | Back up the database now and download it to `backups/<client>/` |
| `-Restore <file>` | Replace the database with a backup kept on the server (asks you to type the client name) |
| `-Rollback` | Back to the previous release. The database stays as it is |
| `-Maintenance on\|off` | Put the site in maintenance mode, or take it out |
| `-Artisan "cmd"` | Run one artisan command from the project's allowed list |
| `-All` | Run the command for every client in `deploy/clients/` |
| `-SkipBuild`, `-SkipPull`, `-DryRun`, `-AllowDirty`, `-Yes` | See [docs/COMMANDS.md](docs/COMMANDS.md) |

## Documentation

- [How a deploy works, step by step](docs/FLOW.md)
- [Features](docs/FEATURES.md)
- [Settings: project.json and clients/*.json](docs/CONFIGURATION.md)
- [Commands in detail](docs/COMMANDS.md)
- [Taking over an existing install](docs/ADOPTING.md)
- [Problems and fixes](docs/TROUBLESHOOTING.md)
- [Security](docs/SECURITY.md)
- [Adding features to the tool](docs/EXTENDING.md)
- [Changelog](CHANGELOG.md)

## Layout

```
client/deploy.ps1        the command you run on your PC
server/cron.sh           the runner: the one cron job on the server
server/activate.sh       puts a release live (backup, migrate, switch, health check)
server/preflight.sh      server checks
server/db.php            backup, restore and database checks without mysqldump
server/manifest.php      reads project.json for the server scripts
templates/               project.json, client file, env.example for new projects
bin/cpanel-deploy        the Composer installer
install.ps1, install.sh  the installer without Composer
tests/run.sh             self-tests; tests/e2e/ has the end-to-end scenario
```

## Tests

```bash
tests/run.sh                                   # syntax, project file, .env, backup files
MYSQL_TEST_ENV=/path/test.env tests/run.sh     # plus a database dump and restore round trip
```

[tests/e2e/README.md](tests/e2e/README.md) describes the full scenario used before each release:
an old install with data, taken over and upgraded through FTP, with every row compared.
