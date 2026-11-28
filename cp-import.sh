#!/bin/bash
pid=$$
# absolute, the import cds into the user's home before it runs mysql/da_grants.py
script_dir=$(dirname "$(readlink -f "$0")")
timestamp="$(date +'%Y-%m-%d_%H-%M-%S')"
start_time=$(date +%s)
DEBUG=true



# ======================================================================
# START HELPER FUNCTIONS

usage() {
    echo "Usage: $0 --backup-location='<path>' --plan-name='<plan_name>' [--username=<new_username>] [--php-versions=<8.3,7.4,...>] [--sql=<mariadb|mysql>] [--dry-run] [--reseller=<reseller>]"
    echo
    echo "Example: $0 --backup-location='/home/user.admin.bob.tar.zst' --plan-name='Standard plan' --php-versions=8.3,7.4"
    echo
    echo "  --username=      import under another username, needed when the DirectAdmin one isn't allowed in OpenPanel (like admin)"
    echo "  --php-versions=  the old server's PHP versions in DirectAdmin's order (php1_release,php2_release,...), the backup only says which one a domain used"
    echo "  --sql=           the account's database server, passed to opencli user-add (OpenPanel's default when left out)"
    exit 1
}

log() {
    if [[ -z "${1// /}" ]]; then
        return
    fi
    local timestamp=$(date +'%Y-%m-%d %H:%M:%S')
    echo "[$timestamp] $1" | tee -a "$LOG_FILE"
}

debug_log() {
    if [ "$DEBUG" = true ]; then
        log "DEBUG: $1"
    fi
}

dry_run() {
    local msg="$1"
    if [ "$DRY_RUN" = true ]; then
        log "DRY RUN: $msg"
        return 0
    fi
    return 1
}

handle_error() {
    log "FATAL ERROR: An error occurred in function '$1' on line $2"
    cleanup
    exit 1
}

trap 'handle_error "${FUNCNAME[0]}" "$LINENO"' ERR

cleanup() {
    log "Cleaning up temporary files and directories"
    rm -rf "$backup_dir"
}

# DirectAdmin URL-encodes the values in its key=value&key=value files
urldecode() {
    python3 -I -c 'import sys, urllib.parse; print(urllib.parse.unquote(sys.argv[1]))' "$1"
}

# prints one field of a DirectAdmin key=value&key=value string, decoded
da_field() {
    python3 -I -c 'import sys, urllib.parse; print(dict(urllib.parse.parse_qsl(sys.argv[1], keep_blank_values=True)).get(sys.argv[2], ""))' "$1" "$2"
}

define_data_and_log(){
    local backup_location=""
    plan_name=""
    DRY_RUN=false

	strip_quotes() {
	    local str="$1"
	    str="${str%\"}"  # remove trailing double quote
	    str="${str#\"}"  # remove leading double quote
	    str="${str%\'}"  # remove trailing single quote
	    str="${str#\'}"  # remove leading single quote
	    echo "$str"
	}

	for arg in "$@"; do
	    case $arg in
	        --backup-location=*) backup_location=$(strip_quotes "${arg#*=}") ;;
	        --plan-name=*)       plan_name=$(strip_quotes "${arg#*=}") ;;
	        --post-hook=*)       post_hook=$(strip_quotes "${arg#*=}") ;;
			--reseller=*)        reseller=$(strip_quotes "${arg#*=}") ;;
	        --username=*)        new_username=$(strip_quotes "${arg#*=}") ;;
	        --php-versions=*)    php_versions=$(strip_quotes "${arg#*=}") ;;
	        --sql=mysql|--sql=mariadb) sql_type="${arg#*=}" ;;
	        --dry-run)           DRY_RUN=true ;;
	        *)                   usage ;;
	    esac
	done

	[[ -z "$backup_location" || -z "$plan_name" ]] && usage

    base_name="$(basename "$backup_location")"
    base_name_no_ext="${base_name%.*}"
    local log_dir="/var/log/openpanel/admin/imports"
    mkdir -p $log_dir
    LOG_FILE="$log_dir/${base_name_no_ext}_${timestamp}.log"
    echo "Import started, log file: $LOG_FILE"
    main
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

install_dependencies() {
    log "Checking and installing dependencies..."
    install_needed=false
    commands=(jq curl rsync tar python3 openssl)

	[[ "$backup_filename" == *.gz ]] && commands+=(pigz)
	[[ "$backup_filename" == *.zst ]] && commands+=(zstd)

    for cmd in "${commands[@]}"; do
        command_exists "$cmd" || { install_needed=true; break; }
    done

    if [ "$install_needed" = true ]; then
        if command_exists apt-get; then
            log "Detected APT package manager. Updating..."
            apt-mark hold linux-image-generic linux-headers-generic >/dev/null 2>&1
            for cmd in "${commands[@]}"; do
                if ! command_exists "$cmd"; then
                    log "Installing $cmd (APT)"
                    apt-get install -y --no-upgrade --no-install-recommends "$cmd" >/dev/null 2>&1
                fi
            done
            apt-mark unhold linux-image-generic linux-headers-generic >/dev/null 2>&1
        elif command_exists dnf; then
            log "Detected DNF package manager. Updating..."
            dnf -y makecache >/dev/null 2>&1
            for cmd in "${commands[@]}"; do
                if ! command_exists "$cmd"; then
                    log "Installing $cmd (DNF)"
                    dnf install -y "$cmd" >/dev/null 2>&1
                fi
            done
        else
            log "Error: Unsupported package manager. Please install dependencies manually."
            exit 1
        fi
        log "Dependencies installed successfully."
    else
        log "All required dependencies are already installed."
    fi
}

get_server_ipv4(){
    new_ip=$(curl --silent --max-time 2 -4 https://ip.openpanel.com || curl --silent --max-time 2 -4 https://ifconfig.me)
    if [ -z "$new_ip" ]; then
        new_ip=$(ip addr|grep 'inet '|grep global|head -n1|awk '{print $2}'|cut -f1 -d/)
    fi
}

validate_plan_exists(){
	opencli plan-list --json | grep -qw "$plan_name" || { log "FATAL ERROR: Plan name '$plan_name' does not exist."; exit 1; }
}

# runs a query on OpenPanel's own database
panel_db() {
	mariadb --defaults-extra-file=/etc/my.cnf -D panel -sN -e "$1"
}

# END HELPER FUNCTIONS
# ======================================================================



# ======================================================================
# CHECK BACKUP FILE NAME AND DETERMINE SIZE NEEDED FOR RESTORE
# Admin and reseller backups are named <usertype>.<creator>.<username>.tar[.gz|.zst], the user's own
# Create Backup page names them backup-<Mon>-<day>-<year>-<n>.tar[.gz|.zst] and the username is only in backup/user.conf
check_if_valid_da_backup() {
    local backup_location="$1"
    backup_filename=$(basename "$backup_location")

    ARCHIVE_SIZE=$(stat -c%s "$backup_location")
    multiplier=3

    local extension
    if [[ "$backup_filename" =~ ^(user|reseller|admin)\.([^.]+)\.([a-z0-9_-]+)\.tar(\.gz|\.zst)?$ ]]; then
        da_usertype="${BASH_REMATCH[1]}"
        da_username="${BASH_REMATCH[3]}"
        extension="${BASH_REMATCH[4]}"
    elif [[ "$backup_filename" =~ ^backup-.+\.tar(\.gz|\.zst)?$ ]]; then
        log "Identified a backup from DirectAdmin's user-level Create Backup page, the username is read from the backup"
        da_usertype=""
        da_username=""
        extension="${BASH_REMATCH[1]}"
    else
        log "FATAL ERROR: Unrecognized backup file name: $backup_filename (expected <user|reseller|admin>.<creator>.<username>.tar.zst or backup-<date>.tar.zst, also .tar.gz or .tar)"
        exit 1
    fi

    case "$extension" in
        .zst) log "Identified zstd-compressed DirectAdmin backup"; compression=zstd ;;
        .gz)  log "Identified gzipped DirectAdmin backup"; compression=gzip ;;
        *)    log "Identified uncompressed DirectAdmin backup"; compression=none; multiplier=2 ;;
    esac
    [ "$da_usertype" = "reseller" ] && log "WARNING: this is a reseller's own account, the users it owns are separate backup files and are imported one by one"

    EXTRACTED_SIZE=$((ARCHIVE_SIZE * multiplier))
}

# ======================================================================
# DECOMPRESS ONCE, REUSED FOR BOTH VALIDATION AND EXTRACTION
prepare_extraction_source() {
    local backup_location="$1"

    if [ "$compression" = "none" ]; then
        raw_tar_file=""
        extraction_source="$backup_location"
        return
    fi

    raw_tar_file="${backup_dir}/.raw_extract.tar"
    log "Decompressing archive once to reuse for validation and extraction"
    if [ "$compression" = "zstd" ]; then
        zstd -dc -- "$backup_location" > "$raw_tar_file" 2>>"$LOG_FILE" || { log "FATAL ERROR: Failed to decompress backup archive."; cleanup; exit 1; }
    else
        pigz -dc -- "$backup_location" > "$raw_tar_file" 2>>"$LOG_FILE" || { log "FATAL ERROR: Failed to decompress backup archive."; cleanup; exit 1; }
    fi
    extraction_source="$raw_tar_file"
}

# ======================================================================
# VALIDATE ARCHIVE ENTRIES DO NOT ESCAPE THE EXTRACTION DIRECTORY (ZIP SLIP)
validate_archive_paths() {
    local entries
    local entry

    entries=$(tar -tf "$extraction_source" 2>>"$LOG_FILE")

    if [ -z "$entries" ]; then
        log "FATAL ERROR: Unable to list archive contents for validation."
        cleanup
        exit 1
    fi

    while IFS= read -r entry; do
        [ -z "$entry" ] && continue
        if [[ "$entry" == /* ]]; then
            log "FATAL ERROR: Unsafe absolute path in archive entry: $entry"
            log "Aborting import - this backup may be malicious (Zip Slip)."
            cleanup
            exit 1
        fi
        IFS='/' read -ra path_parts <<< "$entry"
        for part in "${path_parts[@]}"; do
            if [ "$part" = ".." ]; then
                log "FATAL ERROR: Unsafe path traversal detected in archive entry: $entry"
                log "Aborting import - this backup may be malicious (Zip Slip)."
                cleanup
                exit 1
            fi
        done
    done <<< "$entries"
}

# ======================================================================
# CHECK AVAILABLE DISK SPACE ON THE OPENPANEL SERVER
check_if_disk_available(){
    TMP_DIR="/tmp"
    HOME_DIR="/home"
    AVAILABLE_TMP=$(df -B1 --output=avail "$TMP_DIR" | tail -n 1)
    AVAILABLE_HOME=$(df -B1 --output=avail "$HOME_DIR" | tail -n 1)

    if [[ $AVAILABLE_TMP -ge $EXTRACTED_SIZE && $AVAILABLE_HOME -ge $EXTRACTED_SIZE ]]; then
        log "There is enough disk space to extract the archive and copy it to the home directory."
    else
        log "FATAL ERROR: Not enough disk space."
        if [[ $AVAILABLE_TMP -lt $EXTRACTED_SIZE ]]; then
            log "Insufficient space in the '/tmp' partition."
            log "Available: $AVAILABLE_TMP - Needed: $EXTRACTED_SIZE"
        fi
        if [[ $AVAILABLE_HOME -lt $EXTRACTED_SIZE ]]; then
            log "Insufficient space in the '/home' directory."
            log "Available: $AVAILABLE_HOME - Needed: $EXTRACTED_SIZE"
        fi
        exit 1
    fi
}

# ======================================================================
# EXTRACT BACKUP TO TMP LOCATION
extract_da_backup() {
    log "Extracting backup from $backup_location to $backup_dir"

    backup_size=$(stat -c %s "${extraction_source}")
	zero_one_percent=$((backup_size / 1000000))
	[ "$zero_one_percent" -le 0 ] && zero_one_percent=1
	tar --checkpoint="$zero_one_percent" --checkpoint-action=dot -xf "$extraction_source" -C "$backup_dir" 2>>"$LOG_FILE"

    if [ $? -eq 0 ]; then
        log "Backup extracted successfully."
        [ -n "$raw_tar_file" ] && rm -f "$raw_tar_file"
    else
        log "FATAL ERROR: Backup extraction failed."
        cleanup
        exit 1
    fi

    # DirectAdmin backups have no top folder: backup/, domains/ and imap/ sit at the root
    real_backup_files_path="$backup_dir"
    da_conf_dir="$real_backup_files_path/backup"
    [ -f "$da_conf_dir/user.conf" ] || { log "FATAL ERROR: backup/user.conf is missing, this doesn't look like a DirectAdmin backup"; cleanup; exit 1; }

    # the user's own backups don't have the username in the file name
    local conf_username
    conf_username=$(grep -m1 '^username=' "$da_conf_dir/user.conf" | cut -d= -f2)
    [ -z "$da_usertype" ] && da_usertype=$(grep -m1 '^usertype=' "$da_conf_dir/user.conf" | cut -d= -f2)
    if [ -z "$da_username" ]; then
        [[ "$conf_username" =~ ^[a-z0-9_-]+$ ]] || { log "FATAL ERROR: backup/user.conf has no usable username"; cleanup; exit 1; }
        da_username="$conf_username"
        # with --username the new name was already checked before extracting
        [ -z "$new_username" ] && check_if_user_exists
    elif [ -n "$conf_username" ] && [ "$conf_username" != "$da_username" ]; then
        log "WARNING: the file name says user $da_username but backup/user.conf says $conf_username, using $da_username"
    fi
}

get_mysql_type_cnf_and_socket() {
    mysql_type=$(grep '^MYSQL_TYPE=' /home/$username/.env | cut -d '=' -f2 | tr -d '"')
	mysql_socket="/home/$username/sockets/mysqld/mysqld.sock"
	mysql_cnf="/home/$username/my.cnf"
}

reload_user_quotas() {
	dry_run "Would reload quotas for all users" && return
	nohup bash -c 'opencli user-quota' >/dev/null 2>&1 &
	disown
}

collect_stats() {
	dry_run "Would collect resource usage stats for user $username" && return
    nohup bash -c "opencli docker-collect_stats '$username'" >/dev/null 2>&1 &
	disown
}

# ======================================================================
# PARSE DIRECTADMIN ACCOUNT SETTINGS
parse_da_metadata() {
    log "Starting to parse DirectAdmin metadata..."

    user_conf="$da_conf_dir/user.conf"
    get_user_value() {
        grep -m1 "^$1=" "$user_conf" | cut -d'=' -f2-
    }

    main_domain=$(get_user_value domain)
    da_email=$(get_user_value email)
    old_ip=$(get_user_value ip)
    da_language=$(get_user_value language)
    da_created=$(get_user_value date_created)

    [ -n "$main_domain" ] || { log "FATAL ERROR: user.conf has no main domain"; cleanup; exit 1; }
    da_email="${da_email:-admin@$main_domain}"

    # php1_select=N picks the old server's Nth PHP, and only that server's custombuild/options.conf knows the versions
    IFS=',' read -ra php_release <<< "$php_versions"
    if [ "${#php_release[@]}" -eq 0 ]; then
        local path_php
        path_php=$(grep -m1 '^PATH=' "$da_conf_dir/crontab.conf" 2>/dev/null | grep -oE '/usr/local/php[0-9]{2}/' | head -1 | grep -oE '[0-9]{2}')
        if [ -n "$path_php" ]; then
            php_release=("${path_php:0:1}.${path_php:1:1}")
            log "PHP versions not given, using PHP ${php_release[0]} from the cron PATH as the first one; pass --php-versions to map the others"
        else
            log "PHP versions not given and not found in the backup, domains will use OpenPanel's default PHP; pass --php-versions to keep them"
        fi
    fi

    log "DirectAdmin username:  $da_username ($da_usertype)"
    log "Main domain:           $main_domain"
    log "Email:                 $da_email"
    log "Old server IP:         ${old_ip:-not found}"
    log "PHP versions:          ${php_versions:-${php_release[*]:-unknown}}"
    log "Finished parsing DirectAdmin metadata."
}

# prints the PHP version for a php1_select value, or nothing when it isn't known
php_for_select() {
    local select="${1:-1}"
    [[ "$select" =~ ^[0-9]+$ ]] || return 0
    echo "${php_release[$((select - 1))]:-}"
}

# ======================================================================
# CHECK USERNAME AVAILABILITY BEFORE STARTING THE IMPORT
check_if_user_exists(){
    username="${new_username:-$da_username}"
    log "Username: $username${new_username:+${da_username:+ (DirectAdmin username: $da_username)}}"
    if [[ ! "$username" =~ ^[a-z0-9_-]+$ ]]; then
        [ -n "$backup_dir" ] && rm -rf "$backup_dir"
        log "FATAL ERROR: '$username' isn't a valid username"
        exit 1
    fi

    local forbidden="/etc/openpanel/openadmin/config/forbidden_usernames.txt"
    if [ -f "$forbidden" ] && grep -qxF "$username" "$forbidden"; then
        # user-level backups are checked after extracting, so remove the extracted files too
        [ -n "$backup_dir" ] && rm -rf "$backup_dir"
        log "FATAL ERROR: '$username' isn't allowed as an OpenPanel username, run the import again with --username=<new_username>"
        exit 1
    fi

    local existing_user=""
	existing_user=$(opencli user-list --json | jq -r '.data[] | select(.username == "'"$username"'") | .id')

	if [ -n "$existing_user" ]; then
        [ -n "$backup_dir" ] && rm -rf "$backup_dir"
        log "FATAL ERROR: $username already exists."
        exit 1
	fi

    log "Username $username is available"
	log "Starting import process.."
}

# ======================================================================
# CREATE OPENPANEL USER
create_new_user() {
	local reseller_arg=""

	dry_run "Would create user $username${reseller:+ for reseller $reseller} with email $da_email and plan $plan_name" && return

	if [ -n "$reseller" ]; then
	    log "Creating openpanel user for reseller $reseller and configuring services.."
	    reseller_arg="--reseller=$reseller"
	else
	    log "Creating openpanel user and configuring services.."
	fi

	create_user_command=$(opencli user-add "$username" generate "$da_email" "$plan_name" $reseller_arg ${sql_type:+--sql=$sql_type} --no-sentinel 2>&1)
	local user_add_status=$?

    # user-add prints the generated password, which shouldn't end up in the import log
    while IFS= read -r line; do
        log "$(sed -E 's/(with password:? *)[^ ]+/\1<hidden>/I' <<< "$line")"
    done <<< "$create_user_command"

	# user-add can fail after it already wrote docker-compose.yml, so check its exit code and the account
	if [ "$user_add_status" -ne 0 ] || ! id -u "$username" >/dev/null 2>&1; then
        cleanup
        # last line of the log, so OpenAdmin shows the import as failed
        log "FATAL ERROR: User addition failed."
        exit 1
    fi

    # the panel accepts SHA-512 crypt hashes and upgrades them on the first login, so the DirectAdmin password keeps working
    local hash
    hash=$(head -1 "$da_conf_dir/.shadow" 2>/dev/null)
    if [[ "$hash" =~ ^\$6\$[./A-Za-z0-9\$=]+$ ]]; then
        if panel_db "UPDATE users SET password='$hash' WHERE username='$username';"; then
            log "Imported the account password from DirectAdmin"
        else
            log "WARNING: couldn't import the account password, the user needs a new one"
        fi
    else
        log "WARNING: the DirectAdmin password hash isn't SHA-512 crypt, the user needs a new password"
    fi
}

# ======================================================================
# FILES
# /home/<user> on DirectAdmin becomes the account's files, so domains/<domain>/public_html keeps its path under /var/www/html/
restore_files() {
    dry_run "Would restore domains/ and the home folder to the html_data volume" && return

    local data_dir="/home/$username/docker-data/volumes/${username}_html_data/_data"
    mkdir -p "$data_dir/domains"
    log "Restoring website files ($(du -sh "$real_backup_files_path/domains" 2>/dev/null | cut -f1)) to html_data volume"

    # default, sharedip and suspended are DirectAdmin's own pages
    rm -rf "$real_backup_files_path"/domains/{default,sharedip,suspended}
    (shopt -s dotglob nullglob; mv -- "$real_backup_files_path"/domains/* "$data_dir/domains/") || rsync -a "$real_backup_files_path/domains/" "$data_dir/domains/"

    # everything else in the old /home/<user>; its Maildir, trash and PHP mail log have no place here
    if [ -f "$da_conf_dir/home.tar.zst" ] || [ -f "$da_conf_dir/home.tar.gz" ] || [ -f "$da_conf_dir/home.tar" ]; then
        local home_tar
        home_tar=$(ls "$da_conf_dir"/home.tar* | head -1)
        log "Restoring the rest of the home folder from $(basename "$home_tar")"
        tar -xaf "$home_tar" -C "$data_dir" --exclude='./Maildir' --exclude='Maildir' --exclude='./.trash' --exclude='.trash' --exclude='./.php' --exclude='.php' 2>>"$LOG_FILE" || log "WARNING: some files from $(basename "$home_tar") couldn't be restored"
    fi

    # same permissions and owner user-add gives the volume
    chmod -R g+w "$data_dir"
    chown -R "$username:$username" "$data_dir"
}

create_home_mountpoint() {
    dry_run "Would mount the html_data volume at /home/$username/ in the PHP containers" && return

sed -i '/^[[:space:]]*volumes:[[:space:]]*$/{
  N
  /- html_data:\/var\/www\/html\// s|$|\n      - html_data:/home/${CONTEXT}/|
}' /home/$username/docker-compose.yml

}

# rewrites the old /home/<user>/ paths in cron commands and FTP folders to the account's files
rewrite_home_path() {
    sed -E "s#/home/${da_username}/#/var/www/html/#g; s#/home/${da_username}([[:space:]\"']|$)#/var/www/html\1#g" <<< "$1"
}

# ======================================================================
# PHP VERSION
restore_php_version() {
    local main_select php_version
    main_select=$(grep -m1 '^php1_select=' "$da_conf_dir/$main_domain/domain.conf" 2>/dev/null | cut -d= -f2)
    php_version=$(php_for_select "${main_select:-1}")

    if [ -z "$php_version" ]; then
        log "PHP version of the main domain isn't known, the account keeps OpenPanel's default PHP"
        return
    fi
    dry_run "Would set default PHP version $php_version for user $username" && return

    output=$(opencli php-default "$username" --update "$php_version" 2>&1)
    while IFS= read -r line; do
        log "$line"
    done <<< "$output"
}

# ======================================================================
# DOMAINS
restore_domains() {
    local data_dir="/home/$username/docker-data/volumes/${username}_html_data/_data"
    added_domains=()
    alias_domains=()

    # adds one domain with its docroot (relative to /var/www/html/) and PHP version
    create_domain() {
        local domain="$1" type="$2" docroot="$3" php_version="$4"
        local args=()

        log "Restoring $type $domain (docroot /var/www/html/$docroot${php_version:+, PHP $php_version})"
        dry_run "Would add $type $domain" && return

        if ! opencli domains-whoowns "$domain" | grep -q "not found in the database."; then
            log "WARNING: $type $domain already exists and will not be added to this user."
            return
        fi
        [ -d "$data_dir/$docroot" ] && args+=(--docroot "/var/www/html/$docroot")
        [ -n "$php_version" ] && args+=(--php_version "$php_version")

        output=$(opencli domains-add "$domain" "$username" "${args[@]}" 2>&1)
        while IFS= read -r line; do
            log "$line"
        done <<< "$output"
        # domains-add prints its errors but doesn't always fail, so check the domain really is this account's now
        if [ "$(opencli domains-whoowns "$domain" 2>/dev/null | awk -F': ' '{print $2}')" = "$username" ]; then
            added_domains+=("$domain")
        else
            log "WARNING: $type $domain couldn't be added, its DNS zone, certificate and mail are skipped"
        fi
    }

    # main domain first, then the other domains, each followed by its subdomains and pointers
    local domains=("$main_domain")
    local conf
    for conf in "$da_conf_dir"/*/domain.conf; do
        [ -f "$conf" ] || continue
        local d
        d=$(basename "$(dirname "$conf")")
        [ "$d" = "$main_domain" ] || domains+=("$d")
    done
    log "Detected ${#domains[@]} domain(s): ${domains[*]}"

    local domain dir select sub override docroot pointer pointer_type
    for domain in "${domains[@]}"; do
        dir="$da_conf_dir/$domain"
        if [ ! -f "$dir/domain.conf" ]; then
            log "WARNING: backup/$domain/domain.conf is missing, skipping $domain"
            continue
        fi
        select=$(grep -m1 '^php1_select=' "$dir/domain.conf" | cut -d= -f2)
        local type="addon domain"
        [ "$domain" = "$main_domain" ] && type="main domain"
        create_domain "$domain" "$type" "domains/$domain/public_html" "$(php_for_select "${select:-1}")"

        # subdomains, with the docroot and PHP DirectAdmin stores for each in domain.subdomains.docroot.override
        if [ -s "$dir/subdomain.list" ]; then
            while IFS= read -r sub; do
                [ -z "$sub" ] && continue
                override=$(grep -m1 "^$sub=" "$dir/domain.subdomains.docroot.override" 2>/dev/null | cut -d= -f2-)
                docroot=$(da_field "$override" public_html)
                docroot="${docroot#/}"
                if [ -z "$docroot" ]; then
                    docroot="domains/$sub.$domain/public_html"
                    [ -d "$data_dir/$docroot" ] || docroot="domains/$domain/public_html/$sub"
                fi
                local sub_select
                sub_select=$(da_field "$override" php1_select)
                create_domain "$sub.$domain" "subdomain" "$docroot" "$(php_for_select "${sub_select:-${select:-1}}")"
            done < "$dir/subdomain.list"
        fi

        # alias pointers serve this domain's site; plain pointers are redirects, which opencli can't create
        if [ -s "$dir/domain.pointers" ]; then
            while IFS='=' read -r pointer _ pointer_type; do
                [ -z "$pointer" ] && continue
                if [ "$pointer_type" = "alias" ]; then
                    create_domain "$pointer" "alias domain" "domains/$domain/public_html" "$(php_for_select "${select:-1}")"
                    alias_domains+=("$pointer:$domain")
                else
                    log "WARNING: $pointer redirected to $domain on DirectAdmin; OpenPanel has no command for redirects, add $pointer and set its redirect in OpenPanel"
                fi
            done < "$dir/domain.pointers"
        fi
    done

    log "Finished importing ${#added_domains[@]} domain(s)"
}

# ======================================================================
# DNS ZONES
# prints OpenPanel's SOA and apex NS, every other record from the DirectAdmin zone, then OpenPanel's defaults only for names DirectAdmin has nothing for
merge_dns_zone() {
    local zone="${1%.}." da_zone="$2" openpanel_zone="$3"
    awk -v zone="$zone" '
        function fqdn(name) {
            name = tolower(name)
            if (name == "@") return origin
            if (name ~ /\.$/) return name
            return name "." origin
        }
        function rrtype(text,    tokens, n, i, t) {
            n = split(text, tokens, /[ \t\n()]+/)
            for (i = 1; i <= n; i++) {
                t = toupper(tokens[i])
                if (t ~ /^(A|AAAA|CAA|CNAME|DNAME|DS|HINFO|MX|NAPTR|NS|PTR|SOA|SPF|SRV|SSHFP|TLSA|TXT)$/) return t
            }
            return ""
        }
        FNR == 1 { file++; origin = tolower(zone); owner = origin; depth = 0 }
        {
            # zones opencli writes can have Windows line endings
            sub(/\r$/, "")
            line = $0
            # parens and ; only count outside quoted strings
            bare = line
            gsub(/"([^"\\]|\\.)*"/, "\"\"", bare)
            sub(/;.*/, "", bare)
            if (depth == 0) {
                if (bare ~ /^[ \t]*$/) next
                if (bare ~ /^\$/) {
                    split(bare, d, /[ \t]+/)
                    if (toupper(d[1]) == "$TTL") ttl[file] = "$TTL " d[2]
                    if (toupper(d[1]) == "$ORIGIN") origin = fqdn(d[2])
                    next
                }
                rec = line; rest = bare
                if (line ~ /^[ \t]/) {
                    blank_owner = 1
                } else {
                    blank_owner = 0
                    match(bare, /^[^ \t]+/)
                    owner = fqdn(substr(bare, 1, RLENGTH))
                    rest = substr(bare, RLENGTH + 1)
                }
            } else {
                rec = rec "\n" line; rest = rest "\n" bare
            }
            depth += gsub(/\(/, "(", bare) - gsub(/\)/, ")", bare)
            if (depth > 0) next
            depth = 0
            # every record gets its full owner name, so dropping one never hands its owner to the next
            if (blank_owner) rec = owner rec
            else { match(rec, /^[^ \t]+/); rec = owner substr(rec, RLENGTH + 1) }
            i = ++count[file]
            text[file, i] = rec; own[file, i] = owner; type[file, i] = rrtype(rest)
        }
        END {
            apex = tolower(zone)
            print (ttl[2] != "" ? ttl[2] : "$TTL 14400")
            for (i = 1; i <= count[2]; i++)
                if (type[2, i] == "SOA" || (type[2, i] == "NS" && own[2, i] == apex)) print text[2, i]
            print ""
            print "$ORIGIN " apex
            if (ttl[1] != "") print ttl[1]
            for (i = 1; i <= count[1]; i++) {
                if (type[1, i] == "SOA" || (type[1, i] == "NS" && own[1, i] == apex)) continue
                print text[1, i]
                has[own[1, i]] = 1
            }
            print ""
            if (ttl[2] != "") print ttl[2]
            for (i = 1; i <= count[2]; i++) {
                if (type[2, i] == "SOA" || (type[2, i] == "NS" && own[2, i] == apex)) continue
                if (own[2, i] in has) continue
                print text[2, i]
            }
        }
    ' "$da_zone" "$openpanel_zone"
}

restore_dns_zones() {
    log "Restoring DNS zones"

    dry_run "Would restore DNS zones for user $username" && return

    # each domain's zone is backup/<domain>/<domain>.db, a pointer's is backup/<target>/<pointer>.db
    local zone_file zone_name live_zone merged_zone check_output check_status imported=0
    for zone_file in "$da_conf_dir"/*/*.db; do
        [ -f "$zone_file" ] || continue
        zone_name=$(basename "$zone_file" .db)
        live_zone="/etc/bind/zones/${zone_name}.zone"

        if [ ! -f "$live_zone" ]; then
            log "No OpenPanel DNS zone for $zone_name, skipping its DirectAdmin zone"
            continue
        fi

        if [ -n "$old_ip" ]; then
            # whole addresses only, so an old IP like 1.2.3.4 doesn't also rewrite 1.2.3.45
            sed -i -E "s/(^|[^0-9.])${old_ip//./\\.}([^0-9.]|$)/\1${new_ip}\2/g" "$zone_file"
        else
            log "WARNING: old server IP not found in user.conf, records for $zone_name keep the old addresses"
        fi

        merged_zone="${live_zone}.import"
        merge_dns_zone "$zone_name" "$zone_file" "$live_zone" > "$merged_zone"

        # bind refuses a whole zone over one bad record, so only install what it accepts and keep OpenPanel's zone otherwise
        check_output=$(podman exec -i openpanel_dns named-checkzone "$zone_name" /dev/stdin < "$merged_zone" 2>&1)
        check_status=$?
        if [ "$check_status" -eq 1 ]; then
            log "WARNING: imported DNS zone for $zone_name doesn't load in BIND ($(echo "$check_output" | grep -m1 -vE '^zone .*loaded' | head -c 200)), keeping OpenPanel's default zone"
            rm -f "$merged_zone"
            continue
        elif [ "$check_status" -ne 0 ]; then
            log "WARNING: couldn't check the imported DNS zone for $zone_name, the DNS service isn't running"
        fi
        # write into the existing file so it keeps the owner and mode BIND reads it with
        cat "$merged_zone" > "$live_zone"
        rm -f "$merged_zone"

        opencli domains-update_ns "$zone_name" >/dev/null 2>&1
        log "DNS zone file for $zone_name has been imported."
        imported=$((imported + 1))
    done
    [ "$imported" -eq 0 ] && log "No DNS zones imported"
    return 0
}

# ======================================================================
# MYSQL
restore_mysql() {
    log "Restoring MySQL databases"
    dry_run "Would restore MySQL databases for user $username" && return

    local sql_files=()
    local f
    for f in "$da_conf_dir"/*.sql; do
        [ -f "$f" ] && sql_files+=("$f")
    done
	if [ "${#sql_files[@]}" -eq 0 ]; then
		log "No MySQL databases found to restore"
		return
	fi

	# DirectAdmin's database password hashes need mysql_native_password, which MySQL removed in 9.0 and 8.4 only loads when asked,
	# so a MySQL account that hasn't started its database yet gets 8.4 with the plugin on
	local grants_type="$mysql_type"
	if [ "$mysql_type" = "mysql" ]; then
		local mysql_version
		mysql_version=$(grep -m1 '^MYSQL_VERSION=' "/home/$username/.env" | cut -d= -f2 | tr -d '"')
		if [[ ! "$mysql_version" =~ ^8\.(0|4)(\.|$) ]]; then
			if CONTAINER_HOST=unix:///hostfs/run/user/$(id -u $username)/podman/podman.sock podman container exists mysql 2>/dev/null; then
				log "WARNING: this account already runs MySQL $mysql_version, which can't use the DirectAdmin password hashes; the database users get random passwords"
				grants_type="mysql-nohash"
			else
				log "Using MySQL 8.4 instead of $mysql_version for this account, so the DirectAdmin database passwords keep working (MySQL 9.0 and newer can't read their hashes)"
				sed -i 's/^MYSQL_VERSION=.*/MYSQL_VERSION="8.4"/' "/home/$username/.env"
				mysql_version="8.4"
			fi
		fi
		if [[ "$mysql_version" =~ ^8\.4 ]] && ! grep -q '^mysql-native-password' "/home/$username/custom.cnf" 2>/dev/null; then
			if grep -q '^\[mysqld\]' "/home/$username/custom.cnf" 2>/dev/null; then
				sed -i '/^\[mysqld\]/a mysql-native-password=ON' "/home/$username/custom.cnf"
			else
				printf '[mysqld]\nmysql-native-password=ON\n' >> "/home/$username/custom.cnf"
			fi
		fi
	fi

	log "Initializing $mysql_type service for user"
	cd "/home/$username/" && CONTAINER_HOST=unix:///hostfs/run/user/$(id -u $username)/podman/podman.sock podman-compose up -d "$mysql_type" >/dev/null 2>&1

	local max_wait=300
	log "Waiting for MySQL service to start... (max ${max_wait}s)"
	waited=0
	# on first start the image's entrypoint runs a temporary init server with skip_networking and stops it again, so wait for the real one
	while [ "$(mysql --defaults-file="$mysql_cnf" --socket="$mysql_socket" -N -B --execute="SELECT @@skip_networking;" 2>/dev/null)" != "0" ]; do
		sleep 2
		waited=$((waited + 2))
		if [ "$waited" -ge "$max_wait" ]; then
			log "ERROR: $mysql_type did not finish starting after $max_wait seconds - no database or users are imported"
			return 1
		fi
	done
	log "$mysql_type is ready after $waited seconds"

	local current_db=1 db_name
	log "Starting import for ${#sql_files[@]} MySQL databases"
	for f in "${sql_files[@]}"; do
		db_name=$(basename "$f" .sql)
		log "Creating database: $db_name (${current_db}/${#sql_files[@]})"
		mysql --defaults-file="$mysql_cnf" --socket="$mysql_socket" -e "CREATE DATABASE IF NOT EXISTS \`${db_name//\`/}\`;" || log "WARNING: couldn't create database $db_name"

		# MariaDB 10.6+ dumps start with a sandbox-mode line that MySQL can't read
		if [ "$mysql_type" = "mysql" ] && head -1 "$f" | grep -q 'enable the sandbox mode'; then
			sed -i '1d' "$f"
		fi
		log "Importing tables for database: $db_name"
		if ! mysql --defaults-file="$mysql_cnf" --socket="$mysql_socket" "$db_name" < "$f" 2>>"$LOG_FILE"; then
			log "WARNING: importing the tables of $db_name failed, see the errors above"
		fi
		current_db=$((current_db + 1))
	done
	log "Finished processing $((current_db - 1)) databases"

	# users and grants from backup/<db>.conf, with their DirectAdmin password hashes
	log "Importing database users and grants"
	local grants_sql="$real_backup_files_path/da_grants.TEMPORARY.sql"
	local grants_output
	if grants_output=$(python3 -I "$script_dir/mysql/da_grants.py" "$da_conf_dir" "$grants_sql" "$grants_type" 2>&1); then
		log "Found $grants_output"
		grep '^-- ' "$grants_sql" | sed 's/^-- /WARNING: /' | while IFS= read -r line; do log "$line"; done
		if mysql --defaults-file="$mysql_cnf" --socket="$mysql_socket" < "$grants_sql" 2>>"$LOG_FILE"; then
			log "Database users and grants imported"
		else
			log "WARNING: importing database users and grants failed, see the errors above"
		fi
	else
		log "WARNING: couldn't read the database users from the backup: $grants_output"
	fi
}

# ======================================================================
# CRONJOB
restore_cron() {
    log "Restoring cron jobs"

    dry_run "Would restore cron jobs for user $username" && return

    local crontab="$da_conf_dir/crontab.conf"
    if ! grep -qE '^[0-9]+=' "$crontab" 2>/dev/null; then
        log "No cron jobs found to restore"
        return
    fi

    ofelia_cron_path="/home/${username}/crons.ini"
    : > "$ofelia_cron_path"

    # PHP jobs run in the account's own PHP container
    local default_php php_container
    default_php=$(grep -E '^DEFAULT_PHP_VERSION=' "/home/$username/.env" | cut -d= -f2 | tr -d '"[:space:]')
    php_container="php-fpm-${default_php#php}"

    local job_index=1 job_found=false active_found=false cron_line schedule command container_name comment_prefix
    # DirectAdmin stores each job as NNN=<schedule> <command>, next to MAILTO= and PATH= lines
    while IFS= read -r cron_line; do
        [[ "$cron_line" =~ ^[0-9]+= ]] || continue
        cron_line="${cron_line#*=}"
        [[ -z "${cron_line//[[:space:]]/}" ]] && continue

        # ofelia reads a seconds field first, so a plain "*" there would run the job every second of its minute
        if [[ "$cron_line" =~ ^[[:space:]]*@ ]]; then
            schedule=$(awk '{print $1}' <<< "$cron_line")
            command=$(sed -E 's/^[[:space:]]*[^[:space:]]+[[:space:]]+//' <<< "$cron_line")
            if [ "$schedule" = "@reboot" ]; then
                log "Skipping @reboot cron job, the cron service can't run it: $command"
                continue
            fi
        else
            schedule="0 $(awk '{print $1, $2, $3, $4, $5}' <<< "$cron_line")"
            command=$(sed -E 's/^[[:space:]]*([^[:space:]]+[[:space:]]+){5}//' <<< "$cron_line")
        fi
        job_found=true

        # DirectAdmin's PHP binaries and /home/<user>/ paths don't exist in the containers
        command=$(rewrite_home_path "$command")
        command=$(sed -E 's#(^|[[:space:];&|])/usr/local/(php[0-9]+/)?bin/php([[:space:]]|$)#\1php\3#g' <<< "$command")

        if [[ "$command" == *mysql* || "$command" == *mariadb* ]]; then
            container_name="$mysql_type"
            comment_prefix=""
        elif [[ "$command" =~ (^|[[:space:]/])php([[:space:]]|$) ]]; then
            container_name="$php_container"
            comment_prefix=""
        else
            # anything else comes in disabled, the same way OpenPanel saves a disabled job, so it can be checked and turned on there
            container_name="$php_container"
            comment_prefix="#"
            log "Imported cron job as disabled, check it and enable it in OpenPanel: $command"
        fi
        [ -z "$comment_prefix" ] && active_found=true

        {
            echo "${comment_prefix}[job-exec \"${username}_job_$job_index\"]"
            echo "${comment_prefix}schedule = $schedule"
            echo "${comment_prefix}container = $container_name"
            echo "${comment_prefix}command = $command"
            echo
        } >> "$ofelia_cron_path"

        ((job_index++))
    done < "$crontab"

    if [ "$job_found" = true ] && [ "$active_found" = false ]; then
        log "Converted crontab to Ofelia config at: $ofelia_cron_path, all jobs disabled so the cron service isn't started"
    elif [ "$job_found" = true ]; then
        log "Converted crontab to Ofelia config at: $ofelia_cron_path"
        log "Starting Cron service"
        (cd /home/$username && CONTAINER_HOST=unix:///hostfs/run/user/$(id -u $username)/podman/podman.sock podman-compose up -d cron >/dev/null 2>&1)
    else
        log "No cron jobs found in file, not starting cron service"
        rm -f "$ofelia_cron_path"
    fi
}

# ======================================================================
# SSL CERTIFICATES
# DirectAdmin keeps each domain's certificate, key and CA bundle as backup/<domain>/domain.cert, .key and .cacert
restore_ssl() {
    dry_run "Would restore SSL certificates for user $username" && return

    log "Restoring SSL certificates"
    local data_dir="/home/$username/docker-data/volumes/${username}_html_data/_data"
    local dir domain cert_file key_file issuer subject name output installed=0
    for dir in "$da_conf_dir"/*/; do
        domain=$(basename "$dir")
        [ -f "$dir/domain.cert" ] && [ -f "$dir/domain.key" ] || continue
        if [ "$(opencli domains-whoowns "$domain" 2>/dev/null | awk -F': ' '{print $2}')" != "$username" ]; then
            log "Skipping SSL for $domain: the domain wasn't added to this account"
            continue
        fi

        cert_file=$(mktemp)
        key_file=$(mktemp)
        cat "$dir/domain.cert" > "$cert_file"
        [ -f "$dir/domain.cacert" ] && { echo; cat "$dir/domain.cacert"; } >> "$cert_file"
        cat "$dir/domain.key" > "$key_file"
        issuer=$(openssl x509 -in "$dir/domain.cert" -noout -issuer 2>/dev/null)
        subject=$(openssl x509 -in "$dir/domain.cert" -noout -subject 2>/dev/null)

        # Caddy issues its own certificates, so only bring over ones it can't replace: valid, not self-signed, not from an automatic CA
        if [ -z "$issuer" ] || ! grep -q "PRIVATE KEY" "$key_file"; then
            log "Skipping SSL for $domain: no certificate and key found"
        elif ! openssl x509 -in "$dir/domain.cert" -noout -checkend 0 >/dev/null 2>&1; then
            log "Skipping SSL for $domain: the certificate has expired, a new one will be issued automatically"
        elif [ "${issuer#issuer=}" = "${subject#subject=}" ]; then
            log "Skipping SSL for $domain: self-signed certificate, a new one will be issued automatically"
        elif echo "$issuer" | grep -qiE "Let'?s Encrypt|ZeroSSL"; then
            log "Skipping SSL for $domain: automatic certificate (${issuer#issuer=}), a new one will be issued automatically"
        else
            # domains-ssl only reads the files from the account's /var/www/html/
            name=".da-import-ssl-$domain"
            install -m 600 -o "$username" -g "$username" "$cert_file" "$data_dir/$name.crt"
            install -m 600 -o "$username" -g "$username" "$key_file" "$data_dir/$name.key"
            log "Installing custom SSL certificate for $domain (${issuer#issuer=})"
            output=$(opencli domains-ssl "$domain" custom "/var/www/html/$name.crt" "/var/www/html/$name.key" 2>&1)
            while IFS= read -r line; do
                log "$line"
            done <<< "$output"
            rm -f "$data_dir/$name.crt" "$data_dir/$name.key"
            installed=$((installed + 1))
        fi
        rm -f "$cert_file" "$key_file"
    done

    log "Installed $installed custom SSL certificate(s)"
}

# ======================================================================
# WORDPRESS SITES
restore_wordpress() {
    dry_run "Would scan for WordPress sites for user $username" && return

    log "Checking user files for WordPress installations to add to Site Manager interface.."
    output=$(opencli websites-scan "$username")
    while IFS= read -r line; do
        log "$line"
    done <<< "$output"
}

# ======================================================================
# LOCALE
restore_locale() {
    local locale_code="${da_language:0:2}"
    [ -z "$locale_code" ] && return

    if [ "$locale_code" = "en" ] || [ -d "/etc/openpanel/openpanel/translations/$locale_code" ]; then
        dry_run "Would set locale:$locale_code for OpenPanel UI" && return
        log "Setting locale:$locale_code for OpenPanel UI"
        echo "$locale_code" > /home/$username/locale
    else
        log "Skipping user locale: '$locale_code' isn't installed on this server (an admin can add it with 'opencli locale'), the account will use the server's default language"
    fi
}

# ======================================================================
# CREATED DATE
restore_startdate() {
    [ -n "$da_created" ] || return 0
    local created
    if ! created=$(date -d "$da_created" +"%Y-%m-%d %H:%M:%S" 2>/dev/null); then
        log "WARNING: couldn't read the account creation date '$da_created'"
        return 0
    fi
    dry_run "Would set account creation date to $created" && return
    log "Updating account creation date to reflect DirectAdmin date: $created"
    panel_db "UPDATE users SET registered_date = '$created' WHERE username = '$username';" || log "WARNING: couldn't update the account creation date"
}

# ======================================================================
# EMAILS
# Dovecot's password schemes for the crypt hashes DirectAdmin can store
mail_hash_scheme() {
    case "$1" in
        \$6\$*) echo "SHA512-CRYPT" ;;
        \$5\$*) echo "SHA256-CRYPT" ;;
        \$1\$*) echo "MD5-CRYPT" ;;
        \$2[aby]\$*) echo "BLF-CRYPT" ;;
        *) echo "" ;;
    esac
}

import_email_accounts_and_data() {
    log "Restoring email accounts and mailboxes"

	dry_run "Would restore email accounts and mailboxes" && return

	postfix_file="/usr/local/mail/openmail/docker-data/dms/config/postfix-accounts.cf"
	mailserver_dir="/usr/local/mail/openmail/docker-data/dms/config/"
	if [ ! -d "$mailserver_dir" ]; then
		# keep the messages with the account, so they aren't lost with the extracted backup
		local kept="/home/$username/docker-data/volumes/${username}_html_data/_data/directadmin-mail"
		if [ -n "$(find "$real_backup_files_path/imap" -type f \( -path '*/cur/*' -o -path '*/new/*' \) 2>/dev/null | head -1)" ]; then
			rsync -a --exclude='dovecot*' "$real_backup_files_path/imap/" "$kept/" >>"$LOG_FILE" 2>&1
			local reply_dir
			for reply_dir in "$da_conf_dir"/*/email/reply; do
				[ -d "$reply_dir" ] || continue
				mkdir -p "$kept/$(basename "$(dirname "$(dirname "$reply_dir")")")"
				cp -a "$reply_dir" "$kept/$(basename "$(dirname "$(dirname "$reply_dir")")")/autoresponders"
			done
			chown -R "$username:$username" "$kept"
			log "WARNING: the mail server isn't installed, so mailboxes aren't imported; their $(find "$kept" -type f \( -path '*/cur/*' -o -path '*/new/*' \) | wc -l) message(s) are kept in directadmin-mail/<domain>/<user>/Maildir/ in the account's files"
		else
			log "WARNING: Skipping email imports due to mailserver not configured."
		fi
		return 0
	fi

	# where openadmin is configured to store mail data
	STORE_EMAILS_IN=$(grep -E '^email_storage_location=' /etc/openpanel/openadmin/config/admin.ini | cut -d'=' -f2- | xargs)
	[[ "$STORE_EMAILS_IN" == /* ]] || STORE_EMAILS_IN=""

	local temp_email_password
	temp_email_password=$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | cut -c1-16)
	local openpanel_uid
	openpanel_uid=$(id -u "$username")
	local data_dir="/home/$username/docker-data/volumes/${username}_html_data/_data"

	local dir domain mail_dir store_dir user hash scheme email maildir quota line name targets target catchall boxes catchall_added=false
    for dir in "$da_conf_dir"/*/; do
	    domain=$(basename "$dir")
	    mail_dir="$dir/email"
	    [ -d "$mail_dir" ] || continue
	    if [ "$(opencli domains-whoowns "$domain" | awk -F': ' '{print $2}')" != "$username" ]; then
	        [ -s "$mail_dir/passwd" ] && log "Skipping mail for $domain: not owned by user $username."
	        continue
	    fi
		# without a storage location, each domain's mail is mounted from /home/<user>/mail/<domain>/
		store_dir="${STORE_EMAILS_IN:-/home/$username/mail/}"
		store_dir="${store_dir%/}/$domain"
		boxes=0

		# mailboxes: backup/<domain>/email/passwd is user:<crypt hash>, the messages are in imap/<domain>/<user>/Maildir/
		while IFS=: read -r user hash _; do
		    [[ -z "$user" || -z "$hash" ]] && continue
		    email="${user}@${domain}"
		    log "Importing mailbox: $email"
		    opencli email-setup email add "$email" "$temp_email_password" >/dev/null 2>&1
		    scheme=$(mail_hash_scheme "$hash")
		    if [ -n "$scheme" ]; then
				# openpanel format: <user>@<domain>|{SCHEME}<hash>|<uid>
				sed -i "/^${email}|/c\\${email}|{${scheme}}${hash}|${openpanel_uid}" "$postfix_file"
		    else
				log "WARNING: $email has a password hash OpenPanel's mail server can't read, set a new password for it in OpenPanel"
		    fi

		    maildir="$real_backup_files_path/imap/$domain/$user/Maildir"
		    if [ -d "$maildir" ]; then
				mkdir -p "$store_dir/$user"
				if rsync -a --exclude='dovecot*' "$maildir/" "$store_dir/$user/" >>"$LOG_FILE" 2>&1; then
					chown -R "$openpanel_uid:$openpanel_uid" "$store_dir/$user"
					log "Restored $(find "$store_dir/$user" -type f \( -path '*/cur/*' -o -path '*/new/*' \) | wc -l) message(s) to $store_dir/$user"
				else
					log "WARNING: Failed copying some messages of $email to $store_dir/$user"
				fi
		    else
				log "No messages in the backup for $email"
		    fi

		    # DirectAdmin's quota is in bytes, 0 is unlimited
		    quota=$(grep -m1 "^$user:" "$mail_dir/quota" 2>/dev/null | cut -d: -f2)
		    if [[ "$quota" =~ ^[0-9]+$ ]] && [ "$quota" -gt 0 ]; then
				opencli email-setup quota set "$email" "$(( (quota + 1048575) / 1048576 ))M" >/dev/null 2>&1 && log "Set a $(( (quota + 1048575) / 1048576 )) MB quota for $email" || log "WARNING: couldn't set the quota for $email"
		    fi
		    boxes=$((boxes + 1))
		done < "$mail_dir/passwd"

		# catch-all: an address, or :fail: / :blackhole: which need nothing here; DirectAdmin keeps it in email.conf,
		# or as a "*: <address>" alias on a live server
		catchall=$(grep -m1 '^catchall=' "$mail_dir/email.conf" 2>/dev/null | cut -d= -f2-)
		[ -z "$catchall" ] && catchall=$(grep -m1 '^\*:' "$mail_dir/aliases" 2>/dev/null | cut -d: -f2- | tr -d ' ')
		# an @domain alias would also take the mail of every mailbox, so use OpenPanel's own catch-all (postfix-regex.cf),
		# which email-default_sync turns into rules that leave the mailboxes and aliases out
		if [[ "$catchall" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$ ]]; then
			local regex_file="$mailserver_dir/postfix-regex.cf"
			if grep -q "^/\*@${domain//./\\.}/[[:space:]]" "$regex_file" 2>/dev/null; then
				log "WARNING: $domain already has a catch-all address in OpenPanel, keeping it"
			else
				[ -s "$regex_file" ] && [ -n "$(tail -c 1 "$regex_file")" ] && echo >> "$regex_file"
				echo "/*@$domain/ $(tr '[:upper:]' '[:lower:]' <<< "$catchall")" >> "$regex_file"
				catchall_added=true
				log "Imported catch-all for $domain -> $catchall"
			fi
		fi

		# forwarders: name:target[,target...], the account's own "<user>: <user>" line is DirectAdmin's system alias
		if [ -s "$mail_dir/aliases" ]; then
			while IFS= read -r line; do
				name="${line%%:*}"
				targets="${line#*:}"
				targets="${targets// /}"
				[ -z "$name" ] || [ "$name" = "$da_username" ] || [ "$name" = "*" ] && continue
				IFS=',' read -ra target <<< "$targets"
				local t
				for t in "${target[@]}"; do
					[[ "$t" == *@* ]] || { log "Skipping forwarder $name@$domain to '$t': only addresses can be imported"; continue; }
					opencli email-setup alias add "$name@$domain" "$t" >/dev/null 2>&1 && log "Imported forwarder $name@$domain -> $t" || log "WARNING: couldn't import forwarder $name@$domain -> $t"
				done
			done < "$mail_dir/aliases"
		fi

		# OpenPanel has no autoresponders or vacation messages, so keep their text for the user
		local reply
		for reply in "$mail_dir"/reply/*.msg; do
			[ -f "$reply" ] || continue
			mkdir -p "$data_dir/directadmin-autoresponders"
			cp "$reply" "$data_dir/directadmin-autoresponders/$(basename "$reply" .msg)@$domain.txt"
			log "WARNING: autoresponder for $(basename "$reply" .msg)@$domain isn't imported, OpenPanel has none; its message is saved in directadmin-autoresponders/ in the account's files"
		done
		if [ -s "$mail_dir/vacation.conf" ]; then
			log "WARNING: vacation messages for $domain aren't imported, OpenPanel has none"
		fi
		[ "$boxes" -gt 0 ] && log "Imported $boxes mailbox(es) for $domain"
    done
	[ -d "$data_dir/directadmin-autoresponders" ] && chown -R "$username:$username" "$data_dir/directadmin-autoresponders"
	# after the mailboxes and forwarders, so the catch-all rules leave all of them out
	if [ "$catchall_added" = true ]; then
		opencli email-default_sync >/dev/null 2>&1 || log "WARNING: couldn't apply the imported catch-all addresses, save them once on OpenPanel's Catch-all page"
	fi
	return 0
}

# ======================================================================
# FTP
# backup/<domain>/ftp.passwd: <user>=passwd=<crypt hash>&path=<host path>&type=domain|system
ftp_accounts_import() {
	local files=()
	local f
	for f in "$da_conf_dir"/*/ftp.passwd; do
		[ -f "$f" ] && files+=("$f")
	done
	[ "${#files[@]}" -gt 0 ] || { log "No FTP accounts found"; return 0; }

	dry_run "Would restore FTP accounts from ${#files[@]} domain(s)" && return

	: '
	openpanel format: <USERNAME>|<HASHED_PASS>|<PATH>|<UID>|<GID>
	'
	users_list="/etc/openpanel/ftp/users/${username}/users.list"
    mkdir -p "$(dirname "$users_list")"
    touch "$users_list"
	local account_uid
	account_uid=$(stat -c '%u' "/home/$username")

	local line ftp_user fields pass folder type
	for f in "${files[@]}"; do
		while IFS= read -r line; do
			ftp_user="${line%%=*}"
			fields="${line#*=}"
			[ -z "$ftp_user" ] && continue
			type=$(da_field "$fields" type)
			# every domain's file repeats the account's own login
			[ "$type" = "system" ] && continue
			pass=$(da_field "$fields" passwd)
			folder=$(rewrite_home_path "$(da_field "$fields" path)")
			folder="${folder%/}"
			grep -q "^${ftp_user}|" "$users_list" && continue

			log "Importing: $ftp_user -> $folder"
			echo "${ftp_user}|${pass}|${folder}|${account_uid}|${account_uid}" >> "$users_list"
		done < "$f"
	done

	actually_imported=$(grep -c . "$users_list")
	log "Finished importing FTP accounts: $actually_imported"

	# nothing to load, so don't turn on an FTP server the admin may never have enabled
	[ "$actually_imported" -gt 0 ] || return 0

	# openadmin_ftp is a system container, ask root's podman like opencli ftp-add does, not the user's
	if podman ps --format '{{.Names}}' | grep -qx openadmin_ftp; then
		log "FTP service is running, reloading.."
		podman restart openadmin_ftp >/dev/null 2>&1
	else
		log "FTP service is not running, starting.."
		(cd /root && podman-compose up -d openadmin_ftp >/dev/null 2>&1)
	fi
}

# ======================================================================
# POST-IMPORT HOOK
run_custom_post_hook() {
    if [ -n "$post_hook" ]; then
        if [ -x "$post_hook" ]; then
            dry_run "Would run post-hook script $post_hook" && return
            log "Executing post-hook script.."
            "$post_hook" "$username"
        else
            log "WARNING: Post-hook file '$post_hook' is not executable or not found."
            exit 1
        fi
    fi
}

create_tmp_dir_and_path() {
    backup_dir=$(mktemp -d /tmp/directadmin_import_XXXXXX)
    log "Created temporary directory: $backup_dir"
}

write_import_activity() {
    dry_run "Would write the import to /etc/openpanel/openpanel/core/users/$username/activity.log" && return
    echo "$(date '+%Y-%m-%d %H:%M:%S')  $new_ip  Administrator ROOT user imported DirectAdmin backup file" > /etc/openpanel/openpanel/core/users/$username/activity.log
}

success_message() {
    end_time=$(date +%s)
    elapsed=$(( end_time - start_time ))
    hours=$(( elapsed / 3600 ))
    minutes=$(( (elapsed % 3600) / 60 ))
    seconds=$(( elapsed % 60 ))

    log "Elapsed time: ${hours}h ${minutes}m ${seconds}s"

    dry_run "import process for user $username completed" && return

    log "SUCCESS: Import for user $username completed successfully."

    nohup opencli sentinel --action=user_create --title="User account '$username' imported from DirectAdmin backup" --message="User account '$username' has been successfully imported from backup file '$backup_filename'" >/dev/null 2>&1 &
	disown
}

log_paths_are() {
    log "Log file: $LOG_FILE"
    log "PID: $pid"
}

start_message() {
    echo -e "
--------------- STARTING DIRECTADMIN ACCOUNT IMPORT ----------------
--------------------------------------------------------------------

Currently supported features:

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

***redirect pointers, autoresponders and vacation messages are not imported***

--------------------------------------------------------------------
  if you experience any errors with this script, please report to
    https://github.com/stefanpejcic/DirectAdmin-to-OpenPanel/issues
--------------------------------------------------------------------
"
}


# MAIN
main() {
    start_message                                                              # what will be imported
    log_paths_are                                                              # where will we store the progress

    # STEP 1. PRE-RUN CHECKS
    check_if_valid_da_backup "$backup_location"                                # is it?
    check_if_disk_available                                                    # calculate du needed for extraction
    if [ -n "$da_username" ] || [ -n "$new_username" ]; then
        check_if_user_exists                                                   # make sure we dont overwrite user! (user-level backups without --username check after extracting)
    fi
    validate_plan_exists                                                       # check if provided plan exists
    install_dependencies                                                       # install commands we will use for this script
    get_server_ipv4                                                            # used in dns zones

    # STEP 2. EXTRACT
    create_tmp_dir_and_path                                                    # create /tmp/.. dir
    prepare_extraction_source "$backup_location"                               # decompress once, reused below
    validate_archive_paths                                                     # reject archives with path traversal entries (Zip Slip)
    extract_da_backup                                                          # extract the archive

    # STEP 3. IMPORT
    parse_da_metadata                                                          # get data and configurations
    create_new_user                                                            # create user data and container
    dry_run "Would set unlimited quota during the import" || setquota -u $username 0 0 0 0 /  # set unlimited quota while we do import!
    restore_files                                                              # domains/ and the home folder, after user-add so /home/$username belongs to the new user
    create_home_mountpoint                                                     # mount /var/www/html/ to /home/USERNAME
    get_mysql_type_cnf_and_socket                                              # mysql or mariadb, path to socket and my.cnf logins
    restore_php_version                                                        # php v needs to run before domains
    restore_domains                                                            # add domains
    restore_dns_zones                                                          # add dns
    restore_mysql                                                              # mysql databases, users and grants
    restore_cron                                                               # cronjob
    restore_ssl                                                                # ssl certs
    restore_wordpress                                                          # import wp sites to sitemanager
    restore_startdate                                                          # account creation date
    dry_run "Would restore quota" || opencli user-quota --update $username     # restore quota

    # STEP 4. IMPORT ENTERPRISE FEATURES
    import_email_accounts_and_data                                             # mailboxes, forwarders, catch-all
    ftp_accounts_import                                                        # ftp accounts

	restore_locale                                                             # language
    reload_user_quotas                                                         # refresh du and inodes
    collect_stats                                                              # get cpu and ram usage
    write_import_activity

    # STEP 5. DELETE TMP FILES
    cleanup                                                                    # delete extracted files after import

    # STEP 6. NOTIFY USER
    success_message

    # STEP 7. RUN ANY CUSTOM SCRIPTS
    run_custom_post_hook                                                       # any script to run after the import
}

# ======================================================================
# ENTRYPOINT
# only when executed, so the functions can also be sourced without starting an import
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    define_data_and_log "$@"
fi
