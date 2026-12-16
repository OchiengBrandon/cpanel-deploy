# Security

- **No web panel.** Nothing the tool installs can be run from a browser. The only web-reachable
  file it ever writes is the OPcache reset: a random 32-character name, created after the
  switch, deleted by itself on first use and again by the script.
- **Old panels removed.** `remove_files` deletes old panels (`ops.php`, `setup.php`) from every
  release. After adopting an old install, its `public` folder is moved aside and no longer served.
- **FTPS by default.** `ftp_tls` is `require` unless you choose otherwise. The FTP password is
  passed to curl in a temporary file, not on the command line, and the file is deleted afterwards.
- **Secrets stay out of Git.** `deploy/clients/*.json`, `dist/` and `backups/` are ignored. The
  server's `incoming/` and `shared/backups/` are mode 700, `.env` and backups 600.
- **Database password** reaches `mysqldump` and `mysql` through a temporary option file (mode 600),
  never on the command line where other accounts could see it.
- **First-install answers** (administrator password and similar) travel base64-encoded in
  `incoming/install.env`, are filled into the install commands, kept out of the log (`password=`,
  `secret=`, `token=` are masked), and deleted after the install.
- **Remote commands are limited.** `-Artisan` runs only commands in `artisan_allowed`, and
  refuses shell characters.
- **project.json cannot run code** on the server: every value is quoted before the scripts read it.
- **Backups contain personal data.** Store downloaded backups encrypted, and delete them when no
  longer needed.

Report a problem to the Licensor (see LICENSE).
