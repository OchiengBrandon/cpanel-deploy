# Taking over an existing install

Many apps were put live the old way: the whole project uploaded into the domain's folder, and a
web page (`ops.php`, `setup.php`) to run migrations. cpanel-deploy takes such an install over on
its first deploy, without losing data, and can put it back exactly as it was if the new version
does not start.

## What you need to know

1. **Where the old app is.** In cPanel > File Manager, the folder that holds `artisan`, `.env`
   and `vendor`, relative to the home folder. For example `smartops.navipos.co.ke`.
   This is `legacy_path`.
2. **The domain's document root.** cPanel > Domains shows it. Usually the old app's `public`
   folder, for example `smartops.navipos.co.ke/public`. This is `docroot`.
3. **A new folder for the app**, beside the old one, not inside it: `remote_root`, for example
   `apps/smartops`.

## What happens on the first deploy

1. Server checks, which include: the old app is found, its `.env` has an `APP_KEY`, the
   database answers, how much will be copied, and which cron lines run the old app.
2. The old `.env` is copied to `shared/.env`. Its `APP_KEY` is kept: encrypted data stays
   readable and people stay signed in.
3. The `shared_dirs` (for example `storage` and `public/uploads`) are copied into `shared/`. A real
   `public/storage` folder (a host that refused the storage link) is merged into
   `shared/storage/app/public`, without overwriting.
   The old folder is not changed.
4. Missing `env_add` keys are added to `shared/.env`.
5. The database is backed up, then updated (maintenance mode on the old app while migrations run).
6. Files uploaded to the old app during the deploy are copied over.
7. The document root (`docroot`) is moved aside as `public.old-<time>` and replaced by a link to
   the new release.
8. Health check:
   - **Healthy:** the old app's cron lines are commented out ("cpanel-deploy turned off").
     Done.
   - **Not healthy:** the database is restored from the backup taken in step 5, the old
     `public` folder is put back, and the old cron lines are left as they were. The site is as
     it was before. The next deploy starts the adoption again.

## After it worked

- The old folder stays (without its `public`, which is `public.old-<time>`) as a reference.
  Once you are happy, after a few days, delete it in File Manager.
- The old `ops.php` is in `public.old-<time>` and is no longer served.
- Add the new cron line, if `-Setup` asked you to, and remove the commented old lines in
  cPanel > Cron Jobs when you like.

## Removing the old install

Once the new version has run for two days and you are happy with it:

```powershell
.\deploy\deploy.ps1 -Client <name> -Cleanup
```

It lists the old install's application files and the folders moved aside, with their size, and
removes them when you type `yes`. Only names that belong to a Laravel app are removed; anything
else in the old folder is listed and kept. After that there is no going back by hand to the old
version (the pre-deploy backup in `shared/backups` still has the old database).

## Going back by hand

If you ever need the old version back after a successful adoption:

1. `deploy.ps1 -Restore <name>-<time>-pre-deploy.sql.gz` (the backup from the first deploy;
   `-Info` lists backups).
2. In File Manager: delete the `public` link in the old folder and rename `public.old-<time>`
   to `public`.
3. In cPanel > Cron Jobs: remove the `#` and the "cpanel-deploy turned off" text from the old
   line.

## An install that already uses releases/ and shared/

Some projects were deployed with an earlier script that already had this layout:
`<remote_root>/{releases,shared/.env,shared/storage,current,bin,incoming}`. cpanel-deploy takes it
over as it is.

1. The client file has the same `remote_root` and `docroot`, and **no** `db` and no
   `legacy_path`. `-Setup` then sends no new `.env`: the server's `shared/.env` is used, with its
   `APP_KEY`.
2. `-Setup` replaces `bin/cron.sh` with the runner. If the old cron line already ran
   `<remote_root>/bin/cron.sh`, it stays as it is.
3. `-Check` reports `--- existing install` and how many old releases there are. It warns about a
   cron line that runs `schedule:run` in `<remote_root>/current`: the runner starts the scheduler
   itself, so that line would run every task twice. The first successful deploy comments it out.
4. The first deploy is a normal update: backup, migrations, switch, health check. The old releases
   stay for `-Rollback` until `keep_releases` prunes them.

If `shared/.env` is missing, `-Check` and the deploy stop with "no settings yet": give `db` (a new
install) or `legacy_path` (an in-place install) instead.
