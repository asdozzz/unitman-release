#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
compose="$root/compose.backend.yaml"
gitignore="$root/.gitignore"

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

for mount in \
    './data/postgres:/var/lib/postgresql/data' \
    './data/temporal-postgres:/var/lib/postgresql/data' \
    './data/redis:/data' \
    './data/beanstalkd:/var/cache/beanstalkd' \
    './data/minio:/data' \
    './data/registry:/var/lib/registry' \
    './data/registry-cache:/var/lib/registry'
do
    grep -Fq -- "$mount" "$compose" || fail "в compose.backend.yaml нет локального монтирования: $mount"
done

for legacy in pgdata temporal-pgdata redisdata beanstalkdata miniodata registrydata cacheregistrydata; do
    if grep -Eq "^[[:space:]]+- ${legacy}:/" "$compose"; then
        fail "в compose.backend.yaml остался именованный том: $legacy"
    fi
done

if grep -Eq '^volumes:' "$compose"; then
    fail "в compose.backend.yaml остался верхнеуровневый блок volumes:"
fi

grep -Eq '(^|/)data/?$' "$gitignore" || fail "в .gitignore нет каталога data/"

printf '%s\n' "unitman local data tests: PASS"
