#!/bin/bash
set -euo pipefail

repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
# Resolve symbolic links such as /var -> /private/var on macOS.
tmp=$(cd -- "$(mktemp -d)" && pwd -P)
trap 'rm -rf -- "$tmp"' EXIT

mkdir -p "$tmp/bin"
export TEST_A="$tmp/a" TEST_B="$tmp/b" TEST_TMP="$tmp" TEST_DB="$tmp/var/postgres"
export PATH="$tmp/bin:$PATH"

cat >"$tmp/bin/id" <<'EOF'
#!/bin/sh
echo 0
EOF
cat >"$tmp/bin/flock" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$tmp/bin/sync" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$tmp/bin/findmnt" <<'EOF'
#!/bin/sh
while [ "$#" -gt 0 ]; do
    if [ "$1" = "--mountpoint" ]; then
        point=$2
        break
    fi
    shift
done
if [ "$point" = "$TEST_A" ]; then
    echo "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa ext4"
elif [ "$point" = "$TEST_B" ]; then
    echo "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb ext4"
else
    exit 1
fi
EOF
cat >"$tmp/bin/systemctl" <<'EOF'
#!/bin/sh
[ "$1" = show ] || exit 1
cat "$TEST_TMP/state_$4"
EOF
cat >"$tmp/bin/realpath" <<'EOF'
#!/bin/sh
while [ "$#" -gt 0 ]; do
    case "$1" in
        -e|--) shift ;;
        *) break ;;
    esac
done
[ -e "$1" ] || exit 1
printf '%s/%s\n' "$(cd "$(dirname "$1")" && pwd -P)" "$(basename "$1")"
EOF
cat >"$tmp/bin/rsync" <<'EOF'
#!/bin/sh
echo rsync >>"$TEST_TMP/events"
[ "$RSYNC_FAIL" = 0 ] || exit 1
mkdir -p "$TEST_A/immich" "$TEST_A/external"
EOF
cat >"$tmp/bin/docker" <<'EOF'
#!/bin/sh
case "$1" in
    ps) exit 0 ;;
    container) exit 0 ;;
    start)
        echo "start database" >>"$TEST_TMP/events"
        echo initialized >"$TEST_DB/initialized"
        ;;
    stop) echo "stop database" >>"$TEST_TMP/events" ;;
    exec)
        case "$*" in
            *pg_isready*) exit 0 ;;
            *tuples-only*)
                cat >/dev/null
                echo "$TABLES"
                ;;
            *single-transaction*)
                cat >"$TEST_TMP/restored.sql"
                echo "restore database" >>"$TEST_TMP/events"
                [ "$RESTORE_FAIL" = 0 ]
                ;;
            *) exit 1 ;;
        esac
        ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/"*

sed \
    -e "s@disk_a={{ disk_a_mount_point | quote }}@disk_a='$tmp/a'@" \
    -e "s@disk_b={{ disk_b_mount_point | quote }}@disk_b='$tmp/b'@" \
    -e "s@disk_a_uuid={{ disk_a_uuid | quote }}@disk_a_uuid=aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa@" \
    -e "s@disk_b_uuid={{ disk_b_uuid | quote }}@disk_b_uuid=bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb@" \
    -e "s@/run/lock/home-photo-backup.lock@$tmp/lock@" \
    "$repo/templates/cold-backup-common.sh.j2" >"$tmp/common"
for script in restore_files restore_database; do
    # The confirmation normally requires a terminal; tests provide it on stdin.
    sed \
        -e "s@/usr/local/lib/home-photo-backup-common@$tmp/common@" \
        -e "s@db_dir=/var/lib/immich/postgres@db_dir='$tmp/var/postgres'@" \
        -e "s@if \[ ! -t 0 \]; then@if false; then@" \
        "$repo/templates/$script.sh.j2" >"$tmp/$script"
done

mkdir -p "$tmp/b/files/immich" "$tmp/b/files/external"
printf '%s\n' "SELECT pg_catalog.set_config('search_path', '', false);" "CREATE TABLE example ();" |
    gzip >"$tmp/b/immich-database.sql.gz"
marker="$tmp/a/.home-photo-restore-incomplete"

fail() {
    echo "$1" >&2
    cat "$tmp/output" >&2
    exit 1
}
reset_case() {
    rm -rf -- "$tmp/a" "$tmp/var" "$tmp/restored.sql"
    mkdir -p "$tmp/a/lost+found" "$tmp/var/postgres"
    echo original >"$tmp/var/postgres/original"
    : >"$tmp/events"
    echo inactive >"$tmp/state_immich"
    echo inactive >"$tmp/state_smbd"
    export RSYNC_FAIL=0 RESTORE_FAIL=0 TABLES=0
}
run() {
    local script=$1 answer=$2
    shift 2
    echo "$answer" | bash "$tmp/$script" "$@" >"$tmp/output" 2>&1
}
before_restore_dirs() {
    find "$tmp/var" -mindepth 1 -maxdepth 1 -name 'postgres.before-restore-*' | wc -l | tr -d ' '
}

# restore_files
reset_case
echo activating >"$tmp/state_immich"
if run restore_files "" || [ -s "$tmp/events" ]; then
    fail "restore_files ran while Immich was starting."
fi

reset_case
echo data >"$tmp/a/existing"
if run restore_files "" || [ -s "$tmp/events" ]; then
    fail "restore_files wrote to a non-empty Disk A."
fi

reset_case
run restore_files "" || fail "restore_files failed on an empty Disk A."
if [ ! -s "$tmp/events" ] || [ -e "$marker" ]; then
    fail "restore_files did not copy the files and remove its marker."
fi

reset_case
export RSYNC_FAIL=1
if run restore_files "" || [ ! -f "$marker" ]; then
    fail "A failed file restore did not keep its marker."
fi
export RSYNC_FAIL=0
run restore_files "" || fail "restore_files did not resume an incomplete restore."
[ ! -e "$marker" ] || fail "The resumed restore did not remove its marker."

# restore_database
reset_case
mkdir -p "$tmp/a/immich"
touch "$marker"
if run restore_database RESTORE || [ -s "$tmp/events" ]; then
    fail "restore_database ran during an incomplete file restore."
fi

reset_case
mkdir -p "$tmp/a/immich"
echo data | gzip >"$tmp/a/outside.sql.gz"
if run restore_database RESTORE "$tmp/a/outside.sql.gz" || [ -s "$tmp/events" ]; then
    fail "restore_database accepted a dump outside Disk B."
fi

reset_case
mkdir -p "$tmp/a/immich"
if run restore_database no || [ -s "$tmp/events" ] || [ "$(before_restore_dirs)" != 0 ]; then
    fail "restore_database changed the database without confirmation."
fi

for failure in restore not_empty; do
    reset_case
    mkdir -p "$tmp/a/immich"
    if [ "$failure" = restore ]; then
        export RESTORE_FAIL=1
    else
        export TABLES=5
    fi
    if run restore_database RESTORE; then
        fail "restore_database succeeded despite a $failure failure."
    fi
    if [ "$(cat "$tmp/var/postgres/original" 2>/dev/null)" != original ] ||
        [ "$(before_restore_dirs)" != 0 ] ||
        [ -z "$(find "$tmp/var" -maxdepth 1 -name 'postgres.failed-restore-*' -print -quit)" ]; then
        fail "restore_database did not roll back after a $failure failure."
    fi
done

reset_case
mkdir -p "$tmp/a/immich"
run restore_database RESTORE || fail "restore_database failed."
previous=$(find "$tmp/var" -mindepth 1 -maxdepth 1 -name 'postgres.before-restore-*' -print -quit)
if [ -z "$previous" ] || [ "$(cat "$previous/original")" != original ] ||
    [ ! -f "$tmp/var/postgres/initialized" ] || [ -e "$tmp/var/postgres/original" ]; then
    fail "restore_database did not keep the previous database and use a new one."
fi
if ! grep -Fq "set_config('search_path', 'public, pg_catalog', true)" "$tmp/restored.sql" ||
    [ "$(tail -n 1 "$tmp/events")" != "stop database" ]; then
    fail "restore_database did not restore the adjusted dump and stop PostgreSQL."
fi

echo "Restore safety checks passed."
