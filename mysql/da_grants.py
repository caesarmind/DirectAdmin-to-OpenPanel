#!/usr/bin/env python3
"""Turn DirectAdmin's backup/<db>.conf files into SQL that recreates the database users and their grants.

DirectAdmin writes one <db>.conf per database next to <db>.sql:
    accesshosts=0=localhost&1=%25
    <dbuser>=accesshosts=localhost&alter_priv=Y&...&passwd=%2A<40 hex>&plugin=mysql_native_password&select_priv=Y&...
    db_collation=DEFAULT_CHARACTER_SET_NAME=latin1&...

Usage: da_grants.py <backup dir> <output .sql> [mariadb|mysql|mysql-nohash]

mysql-nohash is for a MySQL server without mysql_native_password: every user gets a random password instead.

Database and user names are kept as they are, so the sites' own configs keep working.
"""
import os
import re
import secrets
import sys
from urllib.parse import parse_qsl

PRIVILEGES = {
    "select_priv": "SELECT", "insert_priv": "INSERT", "update_priv": "UPDATE", "delete_priv": "DELETE",
    "create_priv": "CREATE", "drop_priv": "DROP", "references_priv": "REFERENCES", "index_priv": "INDEX",
    "alter_priv": "ALTER", "create_tmp_table_priv": "CREATE TEMPORARY TABLES", "lock_tables_priv": "LOCK TABLES",
    "create_view_priv": "CREATE VIEW", "show_view_priv": "SHOW VIEW", "create_routine_priv": "CREATE ROUTINE",
    "alter_routine_priv": "ALTER ROUTINE", "execute_priv": "EXECUTE", "event_priv": "EVENT", "trigger_priv": "TRIGGER",
}
NATIVE_HASH = re.compile(r"^\*[0-9A-Fa-f]{40}$")


def quote(value):
    return "'" + value.replace("\\", "\\\\").replace("'", "\\'") + "'"


def ident(value):
    return "`" + value.replace("`", "``") + "`"


def main():
    backup_dir, out_file = sys.argv[1:3]
    db_type = sys.argv[3] if len(sys.argv) > 3 else "mariadb"
    lines = []
    users_done = set()
    for conf in sorted(f for f in os.listdir(backup_dir) if f.endswith(".conf")):
        db = conf[:-5]
        if not os.path.isfile(os.path.join(backup_dir, db + ".sql")):
            continue
        with open(os.path.join(backup_dir, conf), encoding="utf-8", errors="replace") as handle:
            for raw in handle:
                raw = raw.rstrip("\n")
                if "=" not in raw:
                    continue
                key, value = raw.split("=", 1)
                if key in ("accesshosts", "db_collation") or "_priv=" not in value:
                    continue
                fields = dict(parse_qsl(value, keep_blank_values=True))
                user = key
                privileges = [name for field, name in PRIVILEGES.items() if fields.get(field) == "Y"]
                if not privileges:
                    continue
                grant = "ALL PRIVILEGES" if len(privileges) == len(PRIVILEGES) else ", ".join(privileges)
                # the sites now reach the database container over the network, so DirectAdmin's localhost grants become %
                account = quote(user) + "@'%'"
                if user not in users_done:
                    password_hash = fields.get("passwd", "")
                    if NATIVE_HASH.match(password_hash) and db_type != "mysql-nohash":
                        # MySQL dropped IDENTIFIED BY PASSWORD; it takes the same hash through the mysql_native_password plugin
                        if db_type == "mysql":
                            lines.append("CREATE USER IF NOT EXISTS %s IDENTIFIED WITH mysql_native_password AS %s;" % (account, quote(password_hash)))
                        else:
                            lines.append("CREATE USER IF NOT EXISTS %s IDENTIFIED BY PASSWORD %s;" % (account, quote(password_hash)))
                    else:
                        # never a user without a password, it would be reachable from the network
                        lines.append("-- %s: the old password can't be used on this database server, it got a random one; set a new password in OpenPanel and in the site's config" % user)
                        lines.append("CREATE USER IF NOT EXISTS %s IDENTIFIED BY %s;" % (account, quote(secrets.token_urlsafe(24))))
                    users_done.add(user)
                lines.append("GRANT %s ON %s.* TO %s;" % (grant, ident(db), account))
    lines.append("FLUSH PRIVILEGES;")
    with open(out_file, "w", encoding="utf-8") as handle:
        handle.write("\n".join(lines) + "\n")
    print("%d database user(s)" % len(users_done))


if __name__ == "__main__":
    main()
