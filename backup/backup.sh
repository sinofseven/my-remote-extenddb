#!/bin/sh
set -eu
umask 077

data=/home/svc-extenddb/extenddb/data
backups=$data/backups
mkdir -p "$backups"
stage=$(mktemp -d "$backups/.backup-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")
trap 'rm -rf -- "$stage"' EXIT

/usr/bin/sqlite3 -batch -bail -readonly -cmd '.timeout 5000' \
    "$data/sqlite/extenddb.sqlite" ".backup '$stage/extenddb.sqlite'"
cp -- "$data/config/extenddb.toml" "$stage/extenddb.toml"
mv -T -- "$stage" "$backups/${stage##*/.backup-}"
trap - EXIT
