#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

ENV_FILE="$tmp/.env"
cat > "$ENV_FILE" <<'EOF'
UNITMAN_PUBLIC_ADDRESS=
UNITMAN_API_PORT=8082
UNITMAN_CENTRIFUGO_PORT=8000
MINIO_PORT=9000
UNITMAN_REGISTRY_PUBLIC_ADDRESS=
UNITMAN_REGISTRY_PUBLIC_PORT=5000
UNITMAN_CACHE_REGISTRY_PUBLIC_ADDRESS=
UNITMAN_CACHE_REGISTRY_PUBLIC_PORT=5001
EOF

. "$root/lib/release.sh"
log() { :; }

# Loopback-адрес: UI/API/MinIO остаются на localhost, но контейнеры юнитов и
# workspace получают имена compose-сервисов реестров и их внутренний порт 5000.
apply_public_address localhost
grep -Fxq 'UNITMAN_PUBLIC_ADDRESS=localhost' "$ENV_FILE" \
    || fail "UNITMAN_PUBLIC_ADDRESS должен остаться localhost"
grep -Fxq 'VITE_API_HOST=http://localhost:8082/api' "$ENV_FILE" \
    || fail "VITE_API_HOST должен строиться от localhost"
grep -Fxq 'UNITMAN_REGISTRY_PUBLIC_ADDRESS=unitman-registry:5000' "$ENV_FILE" \
    || fail "для localhost реестр должен адресоваться как unitman-registry:5000"
grep -Fxq 'UNITMAN_CACHE_REGISTRY_PUBLIC_ADDRESS=unitman-cache-registry:5000' "$ENV_FILE" \
    || fail "для localhost кэш-реестр должен адресоваться как unitman-cache-registry:5000"

apply_public_address 127.0.0.1
grep -Fxq 'UNITMAN_REGISTRY_PUBLIC_ADDRESS=unitman-registry:5000' "$ENV_FILE" \
    || fail "для 127.0.0.1 реестр должен адресоваться как unitman-registry:5000"
grep -Fxq 'UNITMAN_CACHE_REGISTRY_PUBLIC_ADDRESS=unitman-cache-registry:5000' "$ENV_FILE" \
    || fail "для 127.0.0.1 кэш-реестр должен адресоваться как unitman-cache-registry:5000"

# Внешний адрес не подменяется: раннер на другом хосте ходит по нему.
apply_public_address 203.0.113.10
grep -Fxq 'UNITMAN_REGISTRY_PUBLIC_ADDRESS=203.0.113.10' "$ENV_FILE" \
    || fail "внешний адрес реестра должен остаться публичным"
grep -Fxq 'UNITMAN_CACHE_REGISTRY_PUBLIC_ADDRESS=203.0.113.10' "$ENV_FILE" \
    || fail "внешний адрес кэш-реестра должен остаться публичным"
grep -Fxq 'UNITMAN_PUBLIC_ADDRESS=203.0.113.10' "$ENV_FILE" \
    || fail "UNITMAN_PUBLIC_ADDRESS должен обновиться"

printf '%s\n' "unitman public address tests: PASS"
