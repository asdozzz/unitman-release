#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT HUP INT TERM

fakebin="$work/bin"
mkdir -p "$fakebin"

cat > "$fakebin/docker" <<'EOF'
#!/bin/sh
set -eu
printf '%s\n' "$*" >> "${DOCKER_LOG:?}"
case "${1:-}" in
    volume)
        [ "${VOLUME_EXISTS:-0}" = "1" ] || exit 1
        exit 0
        ;;
    create)
        printf 'abcdef123456\n'
        ;;
    cp)
        target=${3:?}
        printf 'copied\n' > "$target/migrated.txt"
        ;;
    rm)
        ;;
esac
EOF
chmod +x "$fakebin/docker"

# shellcheck disable=SC1091
. "$root/lib/release.sh"

log="$work/docker.log"
target="$work/data/postgres"
mkdir -p "$target"

PATH="$fakebin:$PATH" \
DOCKER_LOG="$log" \
VOLUME_EXISTS=1 \
migrate_legacy_volume_to_local "$work" "unitman_pgdata" "$target" "ghcr.io/test/unitman-backend:v1"

[ -f "$target/migrated.txt" ] || {
    printf '%s\n' "миграция не скопировала данные тома" >&2
    cat "$log" >&2
    exit 1
}

for expected in \
    'volume inspect unitman_pgdata' \
    'create -v unitman_pgdata:/from ghcr.io/test/unitman-backend:v1' \
    "cp abcdef123456:/from/. $target" \
    'rm -f abcdef123456'
do
    grep -Fq -- "$expected" "$log" || {
        printf '%s\n' "в логе docker нет команды: $expected" >&2
        cat "$log" >&2
        exit 1
    }
done

# Непустой локальный каталог не перезаписывается и Docker не вызывается.
log2="$work/docker2.log"
PATH="$fakebin:$PATH" \
DOCKER_LOG="$log2" \
VOLUME_EXISTS=1 \
migrate_legacy_volume_to_local "$work" "unitman_pgdata" "$target" "ghcr.io/test/unitman-backend:v1"

if [ -f "$log2" ]; then
    printf '%s\n' "для непустого каталога docker не должен вызываться" >&2
    cat "$log2" >&2
    exit 1
fi

# Отсутствующий старый том не считается ошибкой.
log3="$work/docker3.log"
empty_target="$work/data/empty"
PATH="$fakebin:$PATH" \
DOCKER_LOG="$log3" \
VOLUME_EXISTS=0 \
migrate_legacy_volume_to_local "$work" "unitman_old" "$empty_target" "ghcr.io/test/unitman-backend:v1"

grep -Fq 'volume inspect unitman_old' "$log3" || {
    printf '%s\n' "не проверено наличие старого тома" >&2
    exit 1
}
if grep -Fq 'create ' "$log3"; then
    printf '%s\n' "отсутствующий том не должен мигрироваться" >&2
    exit 1
fi

printf '%s\n' "unitman volume migration tests: PASS"
