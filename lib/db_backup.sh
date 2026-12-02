#!/usr/bin/env bash
# Backs up each site's own database as a compressed mysqldump, uploaded
# to object storage — same BACKUP_CREDENTIALS/BACKUP_BUCKET as uploads
# backup (lib/backup.sh), different prefix. Unlike uploads, a running
# database's data files aren't safe to sync directly (a copy taken
# mid-write is a corrupted, unrestorable backup) — a logical dump is the
# consistent, restorable unit here instead, so this produces a dated
# series of dumps rather than a live mirror, and prunes old ones after
# DB_BACKUP_RETENTION_DAYS.

# Dumps $1 (db name) to $2 (output path, gzipped; "-" = this process's
# own stdout — never /dev/stdout, which can't be reopened when fd 1 is a
# socket, as it is under the web UI's spawn), using the same
# local-vs-remote connection logic as db_admin_mysql (lib/db.sh) — works
# whether the database is co-located or on a dedicated init-db server.
# Relies on provision.sh's global `set -o pipefail` for the `| gzip` here
# to still surface a failing mysqldump's exit status, not gzip's.
dump_database() {
    local db_name="$1" out="$2"
    validate_db_identifier "$db_name" "database name"
    if [[ "$out" == - ]]; then
        _dump_database "$db_name"
    else
        _dump_database "$db_name" > "$out"
    fi
}

# Writes $1's gzipped dump to stdout.
_dump_database() {
    local db_name="$1"
    if [[ ( "$DB_HOST" == "127.0.0.1" || "$DB_HOST" == "localhost" ) && -z "$DB_ADMIN_CREDENTIALS" ]]; then
        mysqldump --single-transaction --routines --triggers --events "$db_name" | gzip
    else
        [[ -n "$DB_ADMIN_CREDENTIALS" ]] || die "DB_HOST ($DB_HOST) is remote but DB_ADMIN_CREDENTIALS is not set"
        [[ -f "$DB_ADMIN_CREDENTIALS" ]] || die "DB_ADMIN_CREDENTIALS file not found: $DB_ADMIN_CREDENTIALS"
        mysqldump --defaults-extra-file="$DB_ADMIN_CREDENTIALS" -h "$DB_HOST" \
            --single-transaction --routines --triggers --events "$db_name" | gzip
    fi
}

# $1 site name, $2 db name
backup_site_database() {
    local name="$1" db_name="$2"
    require_rclone
    require_backup_credentials
    local remote; remote="$(backup_remote_spec)"

    local tmp_dir ts dump
    tmp_dir="$(mktemp -d)"
    ts="$(date -u +%Y%m%d-%H%M%S)"
    dump="$tmp_dir/${db_name}-${ts}.sql.gz"

    log_info "backup: $name: dumping database '$db_name'"
    if ! dump_database "$db_name" "$dump"; then
        BACKUP_LAST_ERROR="mysqldump of '$db_name' failed"
        log_error "backup: $name: $BACKUP_LAST_ERROR, skipping upload"
        rm -rf "$tmp_dir"
        return 1
    fi

    BACKUP_LAST_DUMP="$(basename "$dump")"
    BACKUP_LAST_DUMP_BYTES="$(stat -c %s "$dump" 2>/dev/null || echo 0)"
    log_info "backup: $name: uploading $(basename "$dump") -> $BACKUP_BUCKET/$name/db/"
    local uploaded=1 rerr
    rerr="$(mktemp)"
    rclone copy "$dump" "${remote}/$name/db/" 2>"$rerr" || uploaded=0
    cat "$rerr" >&2
    rm -rf "$tmp_dir"
    if [[ "$uploaded" -eq 0 ]]; then
        # rclone's reason, not just "failed": it's what the run's error and its notification say.
        BACKUP_LAST_ERROR="upload to $BACKUP_BUCKET failed: $(rclone_reason "$rerr")"
        rm -f "$rerr"
        log_error "backup: $name: $BACKUP_LAST_ERROR"
        return 1
    fi
    rm -f "$rerr"

    # DB_BACKUP_RETENTION_DAYS_CONFIG is set by parse_config from
    # .ddeploy/config.yaml's db_backup_retention_days: — a per-site
    # override of the server-wide DB_BACKUP_RETENTION_DAYS default.
    prune_database_backups "$name" "$remote" "${DB_BACKUP_RETENTION_DAYS_CONFIG:-$DB_BACKUP_RETENTION_DAYS}"
}

# Deletes dumps older than $3 (days, defaults to the server-wide
# DB_BACKUP_RETENTION_DAYS) from object storage.
# Dumps moved to <site>/db-kept/ ("keep" in the web UI, or by hand) are
# outside this prefix and never pruned.
prune_database_backups() {
    local name="$1" remote="$2"
    local days="${3:-${DB_BACKUP_RETENTION_DAYS:-7}}"
    rclone delete "${remote}/$name/db/" --min-age "${days}d" 2>/dev/null || true
}

# Lists $1's available dump filenames, newest first — filenames encode a
# zero-padded timestamp (<db>-YYYYMMDD-HHMMSS.sql.gz), so a plain
# lexicographic sort is also a chronological one.
list_database_backups() {
    local name="$1" remote="$2"
    rclone lsf "${remote}/$name/db/" 2>/dev/null | sort -r
}

# Downloads $3 (a filename from list_database_backups, or empty for the
# newest available) and restores it into $2, OVERWRITING that database.
# $1 name (the bucket prefix backups are filed under — not necessarily
# $2's own name, see restore_target in lib/cmd_restore.sh for why a
# shared-mode preview's restore targets its parent's prefix). $4/$5: the
# target database's own user/pass — see load_sql_dump_into_db (lib/db.sh)
# for why this imports as that scoped user, never admin.
restore_site_database() {
    local name="$1" db_name="$2" filename="$3" db_user="$4" db_pass="$5"
    require_rclone
    require_backup_credentials
    local remote; remote="$(backup_remote_spec)"

    if [[ -z "$filename" ]]; then
        filename="$(list_database_backups "$name" "$remote" | head -n1)"
        [[ -n "$filename" ]] || { log_error "restore: no backups found for '$name'"; return 1; }
    fi

    local tmp_dir; tmp_dir="$(mktemp -d)"
    log_info "restore: $name: downloading $filename"
    if ! rclone copy "${remote}/$name/db/$filename" "$tmp_dir/"; then
        log_error "restore: $name: failed to download $filename"
        rm -rf "$tmp_dir"
        return 1
    fi

    log_info "restore: $name: restoring '$filename' into database '$db_name' (OVERWRITING it)"
    local ok=1
    load_sql_dump_into_db "$tmp_dir/$filename" "$db_name" "$db_user" "$db_pass" || ok=0
    rm -rf "$tmp_dir"
    [[ "$ok" -eq 1 ]]
}
