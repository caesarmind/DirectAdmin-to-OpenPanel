# DirectAdmin 2 OpenPanel account import
Import a DirectAdmin account backup to OpenPanel

## Features

Currently supported for import:
```
├─ DOMAINS:
│  ├─ Main domain, other domains, subdomains and alias pointers
│  ├─ DNS zones
│  └─ SSL certificates
├─ WEBSITES:
│  └─ WordPress installations
├─ DATABASES:
│    └─ MySQL databases, users with their passwords, and grants
├─ EMAILS:
│    ├─ Mailboxes with the same passwords and their messages
│    ├─ Quotas
│    └─ Forwarders and catch-all addresses
├─ PHP:
│    └─ Per-domain PHP versions, with --php-versions
├─ FTP:
│    └─ FTP accounts with their passwords and paths
├─ FILES
├─ CRONS
└─ ACCOUNT
    ├─ Account Password
    ├─ Creation date
    └─ Locale (Language)
```

Not imported: redirect pointers (OpenPanel has no command for redirects, the log names them), autoresponders and vacation messages (OpenPanel has none, autoresponder texts are saved in `directadmin-autoresponders/`, or `directadmin-mail/` without the mail server, in the account's files), mailing lists, Roundcube data and DirectAdmin's own settings like packages, tickets and login keys.

## Usage

Make a backup in DirectAdmin (Admin Backup/Transfer, Reseller Backup, or the user's own Create Backup page), copy the file to the OpenPanel server and run, as root:

```
git clone --branch podman https://github.com/caesarmind/DirectAdmin-to-OpenPanel
```

```
bash DirectAdmin-to-OpenPanel/cp-import.sh --backup-location=/path/to/user.admin.bob.tar.zst --plan-name='Standard plan'
```

DirectAdmin names admin and reseller backups `<user|reseller|admin>.<creator>.<username>.tar.zst`, and the username comes from that name, so keep it as DirectAdmin wrote it. The user's own Create Backup page names them `backup-<Mon>-<day>-<year>-<n>.tar.zst`, and the username is read from the backup. With other `backup_gzip` settings the files end in `.tar.gz` or `.tar`; all three are imported. A reseller's backup holds only the reseller's own account; each of its users is a separate file.

## Parameters

- `--backup-location=` Path to the DirectAdmin backup file
- `--plan-name=`       Name of the hosting plan in OpenPanel
- `--username=`        Import under another username. Needed when the DirectAdmin one isn't allowed in OpenPanel, `admin` for example.
- `--php-versions=`    The old server's PHP versions in DirectAdmin's order, like `--php-versions=8.3,7.4` for `php1_release=8.3` and `php2_release=7.4` in its `custombuild/options.conf`. The backup only says which of those a domain used. Without it, the first one is taken from the cron `PATH` when it's there, and the rest use OpenPanel's default PHP.
- `--sql=`             `mariadb` or `mysql`, the account's database server (passed to `opencli user-add`, OpenPanel's default when left out)
- `--reseller=`        Create the account for this OpenPanel reseller
- `--post-hook=`       Script to run after the import, with the username as its argument
- `--dry-run`          Extract the archive and show what would be imported, without importing

## Where things go

- `/home/<user>/domains/<domain>/public_html` becomes `/var/www/html/domains/<domain>/public_html`, and the domain's docroot points there. The rest of the old home folder (`backup/home.tar.zst`) is restored next to it, without its `Maildir/`, `.trash/` and `.php/`.
- Cron commands and FTP folders that used `/home/<user>/` are rewritten to `/var/www/html/`, and DirectAdmin's PHP binaries (`/usr/local/bin/php`, `/usr/local/phpXY/bin/php`) to the container's `php`. Jobs that aren't PHP or MySQL come in disabled so they can be checked first.
- Databases and their users keep their names, so the sites' own configs keep working. `localhost` grants become `%`, since the sites reach the database container over the network.
- Database users keep their DirectAdmin passwords. On MySQL that needs the `mysql_native_password` plugin, which MySQL removed in 9.0, so a MySQL account gets MySQL 8.4 with the plugin turned on in its `custom.cnf` instead of `latest`. If the account's MySQL was already running a newer version, the users get random passwords and the log says so.
- A catch-all is saved the same way OpenPanel's Catch-all page saves it, so mailboxes and forwarders still get their own mail.
- Without OpenPanel's mail server (it's part of Enterprise), mailboxes aren't created, but their messages are kept in `directadmin-mail/<domain>/<user>/Maildir/` in the account's files, with autoresponder texts in `directadmin-mail/<domain>/autoresponders/`.
- Paths inside the sites' own files (`wp-config.php`, `.htaccess`) aren't changed. Check them when a site uses absolute `/home/<user>/` paths, and especially after `--username`.

## To do

Tested so far on OpenPanel 2.0.31 (Enterprise, with the mail server), with backups from DirectAdmin 1.714: an admin backup as `.tar.zst`, `.tar.gz` and `.tar`, and a user-level backup, on MariaDB and MySQL accounts, with real logins for MySQL, IMAP and FTP.

OpenAdmin:
- [ ] Repo at `stefanpejcic/DirectAdmin-to-OpenPanel`, the address OpenAdmin clones
- [ ] OpenAdmin: DirectAdmin on the Import page (panel lists, form option) and its backup names in the file picker (`<user|reseller|admin>.<creator>.<user>.tar.zst|.tar.gz|.tar` and `backup-*.tar.zst|.tar.gz|.tar`)

Not tested yet:
- [ ] A reseller backup, and a user's backup made by a reseller (`user.<reseller>.<user>`); the test server's licence allows only one account
- [ ] A real OpenPanel Community server without the mail server (only simulated so far) and without the DNS server
- [ ] Older OpenPanel versions with the shell-script opencli (2.0.18 and earlier)
- [ ] A real customer account: large sites, many mailboxes, WordPress with custom `wp-config.php`
- [ ] Sending mail through SMTP with an imported mailbox, IMAP over TLS (993), Roundcube

Not imported yet:
- [ ] Redirect pointers: opencli has no command for redirects (they're listed in the log)
- [ ] Autoresponders and vacation messages: OpenPanel has none (the texts are kept in the account's files)
- [ ] Per-mailbox send limits (`email/data/limit/<user>`), mapped to OpenPanel's hourly limits
- [ ] SpamAssassin settings (`.spamassassin/user_prefs` is restored as a file only)
- [ ] Mailing lists and Roundcube data (contacts, identities)
- [ ] The old server's IPv6 address in SPF records; only the IPv4 address is replaced
- [ ] PHP versions without `--php-versions`: the backup doesn't record them, so only the first one can be guessed

OpenPanel issues the import runs into:
- [ ] `opencli domains-add` writes a subdomain's records into the parent zone without a trailing dot and with a second SPF record
- [ ] `opencli user-delete` leaves the account's FTP logins in `/etc/openpanel/ftp/all.users`

## Troubleshooting

The import log is in `/var/log/openpanel/admin/imports/`. Its last line is `SUCCESS:` or `FATAL ERROR:`, which is what OpenAdmin shows.
