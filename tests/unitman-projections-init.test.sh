#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM

fakebin="$tmp/bin"
mkdir -p "$fakebin"

cat > "$fakebin/docker" <<'EOF'
#!/bin/sh
set -eu

log=${DOCKER_LOG:?}
printf 'docker %s\n' "$*" >> "$log"

if [ "${1:-}" = "compose" ]; then
    shift
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --env-file|-f) shift 2 ;;
            *) break ;;
        esac
    done

    subcommand=${1:-}
    shift || true
    case "$subcommand" in
        version)
            printf 'Docker Compose version v2.0.0-test\n'
            ;;
        ps)
            printf 'web\nweb-worker\nweb-temporal\nfront\n'
            ;;
        config)
            printf 'ghcr.io/test/unitman-backend:%s\n' "${UNITMAN_VERSION:-unknown}"
            printf 'ghcr.io/test/unitman-front:%s\n' "${UNITMAN_VERSION:-unknown}"
            ;;
        run)
            for arg in "$@"; do
                if [ "$arg" = "-r" ]; then
                    printf '%s %s\n' \
                        "$(printf '%087d' 0 | tr '0' 'A')" \
                        "$(printf '%043d' 0 | tr '0' 'B')"
                    exit 0
                fi
            done
            ;;
    esac
    exit 0
fi

case "${1:-}" in
    network)
        exit 0
        ;;
    volume)
        if [ "${LEGACY_VOLUME:-}" = "${3:-}" ]; then
            exit 0
        fi
        exit 1
        ;;
    ps)
        exit 0
        ;;
    create)
        if [ "${2:-}" = "-v" ]; then
            printf 'abcdef123456\n'
        else
            printf 'fake-release-container\n'
        fi
        ;;
    cp)
        case "${2:-}" in
            *:/from/.)
                mkdir -p "$3"
                printf 'migrated\n' > "$3/migrated.txt"
                ;;
            *)
                cp -R "${RELEASE_BUNDLE:?}"/. "$3"
                ;;
        esac
        ;;
    pull|tag|push|rm)
        exit 0
        ;;
esac
EOF
chmod +x "$fakebin/docker"

cat > "$fakebin/curl" <<'EOF'
#!/bin/sh
case " $* " in
    *"/api/version"*)
        printf '{"version":"v0.0.2"}\n'
        ;;
    *"/api/runner/list"*)
        case " $* " in
            *" -w "*) printf '200' ;;
        esac
        ;;
esac
exit 0
EOF
chmod +x "$fakebin/curl"

cat > "$fakebin/openssl" <<'EOF'
#!/bin/sh
set -eu
case "${1:-}" in
    rand)
        if [ "${2:-}" = "-base64" ]; then
            printf 'MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=\n'
        else
            printf '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\n'
        fi
        ;;
    genpkey|pkey)
        out=
        previous=
        for arg in "$@"; do
            if [ "$previous" = "-out" ]; then
                out=$arg
            fi
            previous=$arg
        done
        [ -n "$out" ] || exit 1
        printf 'fake-key\n' > "$out"
        ;;
esac
EOF
chmod +x "$fakebin/openssl"

cat > "$fakebin/ss" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$fakebin/ss"

make_install_dir() {
    dir=$1
    mkdir -p "$dir/lib"
    cp "$root/unitman.sh" "$dir/unitman.sh"
    cp "$root/lib/release.sh" "$dir/lib/release.sh"
    chmod +x "$dir/unitman.sh"
}

assert_projection_init_order() {
    log=$1
    migrate_line=$(grep -n 'run --rm migrate$' "$log" | head -n1 | cut -d: -f1 || true)
    init_line=$(grep -n 'app:projections:init --no-interaction' "$log" | head -n1 | cut -d: -f1 || true)
    up_line=$(grep -n 'up -d --remove-orphans' "$log" | head -n1 | cut -d: -f1 || true)

    [ -n "$migrate_line" ] || {
        printf '%s\n' "в логе нет запуска миграций:" >&2
        cat "$log" >&2
        exit 1
    }
    [ -n "$init_line" ] || {
        printf '%s\n' "в логе нет app:projections:init после миграций" >&2
        cat "$log" >&2
        exit 1
    }
    [ -n "$up_line" ] || {
        printf '%s\n' "в логе нет поднятия сервисов" >&2
        cat "$log" >&2
        exit 1
    }
    [ "$migrate_line" -lt "$init_line" ] && [ "$init_line" -lt "$up_line" ] || {
        printf '%s\n' "app:projections:init должен идти после migrate и до up" >&2
        cat "$log" >&2
        exit 1
    }
}

assert_background_jobs_started_after_up() {
    log=$1
    up_line=$(grep -n 'up -d --remove-orphans' "$log" | tail -n1 | cut -d: -f1 || true)
    jobs_line=$(grep -n 'exec -T web-worker php bin/console app:jobs start' "$log" | head -n1 | cut -d: -f1 || true)

    [ -n "$up_line" ] || {
        printf '%s\n' "в логе нет поднятия сервисов:" >&2
        cat "$log" >&2
        exit 1
    }
    [ -n "$jobs_line" ] || {
        printf '%s\n' "в логе нет запуска планировщика фоновых задач (app:jobs start):" >&2
        cat "$log" >&2
        exit 1
    }
    [ "$up_line" -lt "$jobs_line" ] || {
        printf '%s\n' "app:jobs start должен идти после up -d --remove-orphans" >&2
        cat "$log" >&2
        exit 1
    }
}

# --- install ---------------------------------------------------------------
install_bundle="$tmp/install-bundle"
install_dir="$tmp/install-dir"
install_log="$tmp/install.log"
mkdir -p "$install_bundle"
cp "$root/.env.example" "$install_bundle/.env.example"
cat > "$install_bundle/release.json" <<'EOF'
{"version":"v0.0.1","migrations":{"present":true}}
EOF
make_install_dir "$install_dir"

PATH="$fakebin:$PATH" \
DOCKER_LOG="$install_log" \
RELEASE_BUNDLE="$install_bundle" \
sh "$install_dir/unitman.sh" install v0.0.1 \
    --offline "$install_bundle" \
    --address example.test \
    --registry ghcr.io/test \
    --yes >/dev/null

assert_projection_init_order "$install_log"
assert_background_jobs_started_after_up "$install_log"

# --- start -----------------------------------------------------------------
start_log="$tmp/start.log"
PATH="$fakebin:$PATH" \
DOCKER_LOG="$start_log" \
sh "$install_dir/unitman.sh" start >/dev/null

assert_background_jobs_started_after_up "$start_log"

# --- update ----------------------------------------------------------------
update_dir="$tmp/update-dir"
update_log="$tmp/update.log"
update_bundle="$tmp/update-bundle"
make_install_dir "$update_dir"
mkdir -p "$update_bundle"
cat > "$update_bundle/release.json" <<'EOF'
{"version":"v0.0.2","migrations":{"present":true}}
EOF
(
    cd "$update_bundle"
    sha256sum release.json > checksums.txt
)
cat > "$update_dir/.env" <<'EOF'
UNITMAN_VERSION=v0.0.1
UNITMAN_IMAGE_PREFIX=ghcr.io/test
UNITMAN_RELEASE_REPO=ghcr.io/test/unitman-release
UNITMAN_PUBLIC_ADDRESS=example.test
UNITMAN_API_PORT=8082
DB_NAME=unitman
DB_USER=unitman
DB_PASS=test-password
TEMPORAL_DB_PASSWORD=test-temporal-password
BACKUP_DIR=./backups
BACKUP_KEEP=5
VAPID_PUBLIC_KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
VAPID_PRIVATE_KEY=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
VAPID_SUBJECT=mailto:admin@example.com
EOF

PATH="$fakebin:$PATH" \
DOCKER_LOG="$update_log" \
RELEASE_BUNDLE="$update_bundle" \
sh "$update_dir/unitman.sh" update v0.0.2 --backup never --yes >/dev/null

assert_projection_init_order "$update_log"
assert_background_jobs_started_after_up "$update_log"

# --- install с переносом старого именованного тома --------------------------
legacy_dir="$tmp/legacy-install-dir"
legacy_bundle="$tmp/legacy-install-bundle"
legacy_log="$tmp/legacy-install.log"
make_install_dir "$legacy_dir"
mkdir -p "$legacy_bundle"
cp "$root/.env.example" "$legacy_bundle/.env.example"
cat > "$legacy_bundle/release.json" <<'EOF'
{"version":"v0.0.3","migrations":{"present":true}}
EOF

PATH="$fakebin:$PATH" \
DOCKER_LOG="$legacy_log" \
RELEASE_BUNDLE="$legacy_bundle" \
LEGACY_VOLUME=unitman_pgdata \
sh "$legacy_dir/unitman.sh" install v0.0.3 \
    --offline "$legacy_bundle" \
    --address example.test \
    --registry ghcr.io/test \
    --yes >/dev/null

[ -f "$legacy_dir/data/postgres/migrated.txt" ] || {
    printf '%s\n' "старый том не перенесён в data/postgres" >&2
    cat "$legacy_log" >&2
    exit 1
}
grep -Fq 'down --remove-orphans' "$legacy_log" || {
    printf '%s\n' "перед миграцией не остановлены старые контейнеры" >&2
    cat "$legacy_log" >&2
    exit 1
}
grep -Fq 'create -v unitman_pgdata:/from' "$legacy_log" || {
    printf '%s\n' "не создан временный контейнер для копирования тома" >&2
    cat "$legacy_log" >&2
    exit 1
}
grep -Fq 'rm -f abcdef123456' "$legacy_log" || {
    printf '%s\n' "временный контейнер миграции не удалён" >&2
    cat "$legacy_log" >&2
    exit 1
}

printf '%s\n' "unitman projections init tests: PASS"
