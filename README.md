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

Not imported: redirect pointers (OpenPanel has no command for redirects, the log names them), autoresponders and vacation messages (OpenPanel has none, autoresponder texts are saved in `directadmin-autoresponders/` in the account's files), mailing lists, Roundcube data and DirectAdmin's own settings like packages, tickets and login keys.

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

## Troubleshooting

The import log is in `/var/log/openpanel/admin/imports/`. Its last line is `SUCCESS:` or `FATAL ERROR:`, which is what OpenAdmin shows.
