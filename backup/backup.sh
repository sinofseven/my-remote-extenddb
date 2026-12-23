#!/bin/sh
set -eu
umask 077

reader=${1:?Missing backup reader UID}
data=/home/svc-extenddb/extenddb/data
backups=$data/backups
mkdir -p "$backups"

grant_read() {
    for file in "$1/extenddb.sqlite" "$1/extenddb.toml"; do
        if [ ! -f "$file" ] || [ -L "$file" ]; then
            echo "Invalid backup file: $file" >&2
            exit 1
        fi
    done
    setfacl -m "u:$reader:r--" "$1/extenddb.sqlite" "$1/extenddb.toml"
    setfacl -m "u:$reader:r-x" "$1"
}

if [ "${2:-}" = --grant-existing ]; then
    setfacl -m "u:$reader:r-x" "$backups"
    for generation in "$backups"/????????T??????Z-??????; do
        [ -d "$generation" ] && [ ! -L "$generation" ] || continue
        grant_read "$generation"
    done
    exit 0
fi

stage=$(mktemp -d "$backups/.backup-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")
trap 'rm -rf -- "$stage"' EXIT

/usr/bin/podman unshare /usr/bin/sqlite3 -batch -bail -readonly -cmd '.timeout 5000' \
    "$data/sqlite/extenddb.sqlite" ".backup '$stage/extenddb.sqlite'"
/usr/bin/podman unshare cp -- "$data/config/extenddb.toml" "$stage/extenddb.toml"
grant_read "$stage"
mv -T -- "$stage" "$backups/${stage##*/.backup-}"
trap - EXIT
