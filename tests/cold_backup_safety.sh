#!/bin/bash
set -euo pipefail

repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d)
clear_backup() {
    local directory
    for directory in "$tmp/b/_deleted/"*; do
        [ -d "$directory" ] || continue
        rm -f -- "$directory/immich-database.sql.gz"
        rmdir "$directory"
    done
    rm -f -- "$tmp/b/immich-database.sql.gz"
    rmdir "$tmp/b/files" "$tmp/b/_deleted" 2>/dev/null || true
}
cleanup() {
    clear_backup
    rm -f -- "$tmp/common" "$tmp/cold_backup" "$tmp/unmount_backup" "$tmp/lock" "$tmp/output" \
        "$tmp/events" "$tmp/expected" "$tmp/state_immich" "$tmp/state_smbd" \
        "$tmp/bin/id" "$tmp/bin/flock" "$tmp/bin/findmnt" "$tmp/bin/systemctl" \
        "$tmp/bin/docker" "$tmp/bin/rsync" "$tmp/bin/sync" "$tmp/bin/umount" \
        "$tmp/bin/smbcontrol" "$tmp/bin/sleep"
    rmdir "$tmp/a/immich" "$tmp/a/external" "$tmp/a" "$tmp/b" "$tmp/bin" "$tmp" 2>/dev/null || true
}
trap cleanup EXIT

mkdir -p "$tmp/bin" "$tmp/a/immich" "$tmp/a/external" "$tmp/b"
export TEST_A="$tmp/a" TEST_B="$tmp/b" TEST_TMP="$tmp"
export PATH="$tmp/bin:$PATH"
export A_STATE=mounted B_STATE=mounted DUMP_FAIL=0 RSYNC_FAIL=0 FAIL_IMMICH_START=0 FAIL_IMMICH_STOP=0

cat >"$tmp/bin/id" <<'EOF'
#!/bin/sh
echo 0
EOF
cat >"$tmp/bin/flock" <<'EOF'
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
    [ "$A_STATE" = mounted ] || exit 1
    echo "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa ext4"
elif [ "$point" = "$TEST_B" ]; then
    case "$B_STATE" in
        mounted) echo "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb ext4" ;;
        wrong_uuid) echo "cccccccc-cccc-cccc-cccc-cccccccccccc ext4" ;;
        wrong_type) echo "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb xfs" ;;
        error) exit 2 ;;
        *) exit 1 ;;
    esac
else
    exit 1
fi
EOF
cat >"$tmp/bin/systemctl" <<'EOF'
#!/bin/sh
case "$1" in
    is-active)
        [ "$(cat "$TEST_TMP/state_immich")" = active ]
        ;;
    show)
        cat "$TEST_TMP/state_$4"
        ;;
    stop|start)
        echo "$1 $2" >>"$TEST_TMP/events"
        if [ "$1" = start ] && [ "$2" = immich ] && [ "$FAIL_IMMICH_START" = 1 ]; then
            exit 1
        fi
        if [ "$1" = stop ]; then
            echo inactive >"$TEST_TMP/state_$2"
            if [ "$2" = immich ] && [ "$FAIL_IMMICH_STOP" = 1 ]; then
                exit 1
            fi
        else
            echo active >"$TEST_TMP/state_$2"
        fi
        ;;
    *) exit 1 ;;
esac
EOF
cat >"$tmp/bin/docker" <<'EOF'
#!/bin/sh
case "$1" in
    ps) exit 0 ;;
    start) echo "start database" >>"$TEST_TMP/events" ;;
    exec)
        case "$*" in
            *pg_isready*) echo "database ready" >>"$TEST_TMP/events" ;;
            *pg_dump*)
                echo "dump database" >>"$TEST_TMP/events"
                [ "$DUMP_FAIL" = 0 ] || exit 1
                echo "mock database dump"
                ;;
            *) exit 1 ;;
        esac
        ;;
    *) exit 1 ;;
esac
EOF
cat >"$tmp/bin/rsync" <<'EOF'
#!/bin/sh
echo rsync >>"$TEST_TMP/events"
[ "$RSYNC_FAIL" = 0 ]
EOF
cat >"$tmp/bin/sync" <<'EOF'
#!/bin/sh
echo sync >>"$TEST_TMP/events"
EOF
cat >"$tmp/bin/umount" <<'EOF'
#!/bin/sh
echo umount >>"$TEST_TMP/events"
EOF
cat >"$tmp/bin/smbcontrol" <<'EOF'
#!/bin/sh
echo "smbcontrol $*" >>"$TEST_TMP/events"
EOF
cat >"$tmp/bin/sleep" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$tmp/bin/id" "$tmp/bin/flock" "$tmp/bin/findmnt" "$tmp/bin/systemctl" \
    "$tmp/bin/docker" "$tmp/bin/rsync" "$tmp/bin/sync" "$tmp/bin/umount" \
    "$tmp/bin/smbcontrol" "$tmp/bin/sleep"

sed \
    -e "s@disk_a={{ disk_a_mount_point | quote }}@disk_a='$tmp/a'@" \
    -e "s@disk_b={{ disk_b_mount_point | quote }}@disk_b='$tmp/b'@" \
    -e "s@disk_a_uuid={{ disk_a_uuid | quote }}@disk_a_uuid=aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa@" \
    -e "s@disk_b_uuid={{ disk_b_uuid | quote }}@disk_b_uuid=bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb@" \
    -e "s@/run/lock/home-photo-backup.lock@$tmp/lock@" \
    "$repo/templates/cold-backup-common.sh.j2" >"$tmp/common"
sed "s@/usr/local/lib/home-photo-backup-common@$tmp/common@" \
    "$repo/templates/cold_backup.sh.j2" >"$tmp/cold_backup"
sed "s@/usr/local/lib/home-photo-backup-common@$tmp/common@" \
    "$repo/templates/unmount_backup.sh.j2" >"$tmp/unmount_backup"

reset_case() {
    clear_backup
    : >"$tmp/events"
    echo active >"$tmp/state_immich"
    echo active >"$tmp/state_smbd"
    export A_STATE=mounted B_STATE=mounted DUMP_FAIL=0 RSYNC_FAIL=0 FAIL_IMMICH_START=0 FAIL_IMMICH_STOP=0
}
expect_mount_failure() {
    reset_case
    export A_STATE=$1 B_STATE=$2
    if bash "$tmp/cold_backup" >"$tmp/output" 2>&1; then
        echo "Expected backup to fail with A=$A_STATE B=$B_STATE." >&2
        exit 1
    fi
    if [ -s "$tmp/events" ] || [ -n "$(find "$tmp/b" -mindepth 1 -print -quit)" ]; then
        echo "Backup changed services or wrote to Disk B with A=$A_STATE B=$B_STATE." >&2
        exit 1
    fi
}
expect_events() {
    if ! cmp -s "$tmp/expected" "$tmp/events"; then
        echo "Unexpected backup or service-recovery sequence:" >&2
        cat "$tmp/events" >&2
        exit 1
    fi
}
expect_failure() {
    if bash "$tmp/cold_backup" >"$tmp/output" 2>&1; then
        echo "Expected the backup to fail." >&2
        exit 1
    fi
}

expect_mount_failure missing mounted
expect_mount_failure mounted missing
expect_mount_failure mounted wrong_uuid
expect_mount_failure mounted wrong_type

reset_case
touch "$tmp/a/.home-photo-restore-incomplete"
expect_failure
rm -f -- "$tmp/a/.home-photo-restore-incomplete"
if [ -s "$tmp/events" ] || [ -n "$(find "$tmp/b" -mindepth 1 -print -quit)" ]; then
    echo "Backup ran while a file restore was incomplete." >&2
    exit 1
fi

reset_case
export FAIL_IMMICH_STOP=1
expect_failure
cat >"$tmp/expected" <<'EOF'
stop smbd
stop immich
start immich
start smbd
EOF
expect_events

reset_case
export DUMP_FAIL=1
expect_failure
cat >"$tmp/expected" <<'EOF'
stop smbd
stop immich
start database
database ready
dump database
start immich
start smbd
EOF
expect_events
if [ -n "$(find "$tmp/b" -maxdepth 1 -type f -print -quit)" ]; then
    echo "A failed database dump left a temporary file." >&2
    exit 1
fi

reset_case
export RSYNC_FAIL=1
echo "previous dump" >"$tmp/b/immich-database.sql.gz"
expect_failure
cat >"$tmp/expected" <<'EOF'
stop smbd
stop immich
start database
database ready
dump database
rsync
start immich
start smbd
EOF
expect_events
if [ "$(cat "$tmp/b/immich-database.sql.gz")" != "previous dump" ]; then
    echo "A failed rsync replaced the previous database dump." >&2
    exit 1
fi

reset_case
echo inactive >"$tmp/state_smbd"
echo "previous dump" >"$tmp/b/immich-database.sql.gz"
bash "$tmp/cold_backup" >"$tmp/output" 2>&1
if ! tail -n 1 "$tmp/output" | grep -Fq "sudo unmount_backup"; then
    echo "The backup did not end with an unmount reminder." >&2
    exit 1
fi
cat >"$tmp/expected" <<'EOF'
stop immich
start database
database ready
dump database
rsync
sync
start immich
EOF
expect_events
history=$(find "$tmp/b/_deleted" -mindepth 1 -maxdepth 1 -type d -print -quit)
if [ "$(cat "$history/immich-database.sql.gz")" != "previous dump" ] ||
    [ "$(gzip -dc "$tmp/b/immich-database.sql.gz")" != "mock database dump" ]; then
    echo "Database dump history was not preserved correctly." >&2
    exit 1
fi
if [ -z "$(find "$history" -maxdepth 0 -perm 755)" ]; then
    echo "The history directory is not browsable." >&2
    exit 1
fi

reset_case
export FAIL_IMMICH_START=1
expect_failure
if ! grep -Fxq "start smbd" "$tmp/events" || ! grep -Fq "Could not restart Immich" "$tmp/output"; then
    echo "A failed Immich restart did not report the error and restore Samba." >&2
    exit 1
fi

reset_case
bash "$tmp/unmount_backup" >"$tmp/output" 2>&1
cat >"$tmp/expected" <<'EOF'
smbcontrol smbd close-share backup
sync
umount
EOF
expect_events

reset_case
echo inactive >"$tmp/state_smbd"
bash "$tmp/unmount_backup" >"$tmp/output" 2>&1
cat >"$tmp/expected" <<'EOF'
sync
umount
EOF
expect_events

reset_case
export B_STATE=missing
bash "$tmp/unmount_backup" >"$tmp/output" 2>&1
if [ -s "$tmp/events" ]; then
    echo "Unmounting an absent disk performed an unexpected operation." >&2
    exit 1
fi

for state in wrong_uuid wrong_type error; do
    reset_case
    export B_STATE=$state
    if bash "$tmp/unmount_backup" >"$tmp/output" 2>&1 || [ -s "$tmp/events" ]; then
        echo "Unmount did not reject Disk B state: $state." >&2
        exit 1
    fi
done

echo "Cold backup safety checks passed."
