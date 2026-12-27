#!/bin/sh
# Жизненный цикл сервера 1 (backend + front): install, update, start, stop.
#
#   ./unitman.sh install [VERSION] [--address HOST] [--registry PREFIX] [--offline PATH] [--yes]
#   ./unitman.sh update  [VERSION|--channel stable] [--rollback] [--manifests-only] ...
#   ./unitman.sh start
#   ./unitman.sh stop
#
# install/update никогда не перегенерируют существующие секреты .env,
# secrets/jwt и VAPID-пару. start/stop меняют только состояние контейнеров:
# без pull, миграций и перезаписи .env/секретов.
#
# Манифесты и скрипты берутся из OCI-образа <prefix>/unitman-release:<версия>
# в том же реестре, что и образы приложения.
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$ROOT_DIR"

ENV_FILE="${ENV_FILE:-.env}"
RELEASES_DIR="$ROOT_DIR/.releases"
INSTALL_IN_PROGRESS="$ROOT_DIR/.install-in-progress"
COMPOSE_FILE="${COMPOSE_FILE:-compose.backend.yaml}"
STATE_FILE="$RELEASES_DIR/state.env"

DEFAULT_VERSION="stable"
DEFAULT_REGISTRY="ghcr.io/asdozzz"
RELEASE_LIB_URL="https://raw.githubusercontent.com/asdozzz/unitman-release/main/lib/release.sh"

COMMAND=""
TARGET=""
PREFIX_OVERRIDE=""
OFFLINE=""
PUBLIC_ADDRESS=""
ASSUME_YES=0

# Параметры update.
MODE="upgrade"
RESTORE_DB=1
BACKUP_MODE="auto"
BACKUP_DIR_OVERRIDE=""
KEEP=""
REPO_OVERRIDE=""

if [ -f "$ROOT_DIR/lib/release.sh" ]; then
    . "$ROOT_DIR/lib/release.sh"
elif [ -f "$ROOT_DIR/release.sh" ]; then
    # GitHub Release хранит ассеты плоско: lib/release.sh скачивается как release.sh.
    . "$ROOT_DIR/release.sh"
else
    # Однофайловая установка из публичного репозитория: докачиваем только lib.
    command -v curl >/dev/null 2>&1 || {
        printf '%s\n' "Не найдено: curl" >&2
        exit 1
    }
    mkdir -p "$ROOT_DIR/lib"
    curl -fsSL "$RELEASE_LIB_URL" -o "$ROOT_DIR/lib/release.sh" || {
        rm -f "$ROOT_DIR/lib/release.sh"
        printf '%s\n' "Не удалось скачать $RELEASE_LIB_URL" >&2
        exit 1
    }
    . "$ROOT_DIR/lib/release.sh"
fi

usage() {
    cat <<'EOF'
Использование: ./unitman.sh <команда> [ОПЦИИ]

Команды:
  install [VERSION]   первичная установка (при существующей установке с
                      версией работает как update)
  update [VERSION]    обновление, откат и обслуживание установки
  start               запустить существующий стек без pull и миграций
  stop                остановить контейнеры, сохранив тома, .env и секреты

Опции install:
  VERSION             версия релиза, например v1.2.4 (по умолчанию stable)
  --version VERSION   то же, что позиционный аргумент
  --address HOST      публичный IP или домен сервера без схемы и порта;
                      из него строятся URL API/Centrifugo/MinIO и адреса реестров
  --registry PREFIX   префикс реестра (по умолчанию ghcr.io/asdozzz)
  --offline PATH      каталог или tar.gz с манифестами релиза (без GHCR)
  --yes, -y           без интерактивных подтверждений
  -h, --help          эта справка

Образы в ghcr.io/asdozzz публичные, docker login не нужен. GHCR_USER/GHCR_TOKEN
опциональны и нужны только для приватного зеркала/собственного реестра.
EOF
}

usage_install() {
    usage
}

usage_update() {
    cat <<'EOF'
Использование: ./unitman.sh update [ОПЦИИ] [VERSION|CHANNEL]

VERSION     тег релиза, например v1.2.4
CHANNEL     stable (или другой мутабельный указатель)

Опции:
  --version VERSION     то же, что позиционный аргумент
  --channel CHANNEL     взять версию из указателя, например stable
  --rollback            вернуться к версии из последнего состояния
  --manifests-only      с --rollback: не восстанавливать БД из бэкапа
  --backup auto|always|never
                        когда делать бэкап БД (по умолчанию auto: только при миграциях)
  --backup-dir DIR      каталог бэкапов (по умолчанию BACKUP_DIR из .env)
  --keep N              сколько бэкапов хранить (по умолчанию BACKUP_KEEP или 5)
  --registry PREFIX     префикс реестра, например ghcr.io/owner
  --release-repo REPO   репозиторий релиза, по умолчанию <prefix>/unitman-release
  --address HOST        публичный IP или домен без схемы/порта (обновляет
                        вычисляемые URL API/Centrifugo/MinIO и адреса реестров)
  --yes, -y             без интерактивных подтверждений
  -h, --help            эта справка
EOF
}

usage_start() {
    cat <<'EOF'
Использование: ./unitman.sh start

Поднимает уже установленный стек backend/front через docker compose
(`up -d --remove-orphans`) без pull, миграций и изменения .env/секретов.
EOF
}

usage_stop() {
    cat <<'EOF'
Использование: ./unitman.sh stop

Останавливает контейнеры backend/front через docker compose stop.
Контейнеры, тома, .env и секреты сохраняются.
EOF
}

if [ "$#" -eq 0 ]; then
    usage >&2
    exit 2
fi

case "$1" in
    -h|--help)
        usage
        exit 0
        ;;
    install|update|start|stop)
        COMMAND="$1"
        shift
        ;;
    *)
        usage >&2
        die "Неизвестная команда: $1"
        ;;
esac

case "$COMMAND" in
    install)
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --version)
                    [ "$#" -ge 2 ] || die "--version требует значение"
                    TARGET="$2"
                    shift 2
                    ;;
                v[0-9]*|[0-9]*|stable|rc|latest)
                    TARGET="$1"
                    shift
                    ;;
                --registry)
                    [ "$#" -ge 2 ] || die "--registry требует значение"
                    PREFIX_OVERRIDE="$2"
                    shift 2
                    ;;
                --address|--public-address)
                    [ "$#" -ge 2 ] || die "--address требует значение"
                    PUBLIC_ADDRESS="$2"
                    shift 2
                    ;;
                --offline)
                    [ "$#" -ge 2 ] || die "--offline требует путь"
                    OFFLINE="$2"
                    shift 2
                    ;;
                --yes|-y)
                    ASSUME_YES=1
                    shift
                    ;;
                -h|--help)
                    usage_install
                    exit 0
                    ;;
                *)
                    usage_install >&2
                    die "Неизвестный аргумент: $1"
                    ;;
            esac
        done
        ;;
    update)
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --version)
                    [ "$#" -ge 2 ] || die "--version требует значение"
                    TARGET="$2"
                    shift 2
                    ;;
                --channel)
                    [ "$#" -ge 2 ] || die "--channel требует значение"
                    TARGET="$2"
                    shift 2
                    ;;
                --rollback)
                    MODE="rollback"
                    shift
                    ;;
                --manifests-only)
                    RESTORE_DB=0
                    shift
                    ;;
                --backup)
                    [ "$#" -ge 2 ] || die "--backup требует значение"
                    BACKUP_MODE="$2"
                    shift 2
                    ;;
                --backup-dir)
                    [ "$#" -ge 2 ] || die "--backup-dir требует значение"
                    BACKUP_DIR_OVERRIDE="$2"
                    shift 2
                    ;;
                --keep)
                    [ "$#" -ge 2 ] || die "--keep требует значение"
                    KEEP="$2"
                    shift 2
                    ;;
                --registry)
                    [ "$#" -ge 2 ] || die "--registry требует значение"
                    PREFIX_OVERRIDE="$2"
                    shift 2
                    ;;
                --release-repo)
                    [ "$#" -ge 2 ] || die "--release-repo требует значение"
                    REPO_OVERRIDE="$2"
                    shift 2
                    ;;
                --address|--public-address)
                    [ "$#" -ge 2 ] || die "--address требует значение"
                    PUBLIC_ADDRESS="$2"
                    shift 2
                    ;;
                --yes|-y)
                    ASSUME_YES=1
                    shift
                    ;;
                -h|--help)
                    usage_update
                    exit 0
                    ;;
                v[0-9]*|[0-9]*|stable|rc|latest)
                    TARGET="$1"
                    shift
                    ;;
                *)
                    usage_update >&2
                    die "Неизвестный аргумент: $1"
                    ;;
            esac
        done
        ;;
    start)
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -h|--help)
                    usage_start
                    exit 0
                    ;;
                *)
                    usage_start >&2
                    die "Неизвестный аргумент: $1"
                    ;;
            esac
        done
        ;;
    stop)
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -h|--help)
                    usage_stop
                    exit 0
                    ;;
                *)
                    usage_stop >&2
                    die "Неизвестный аргумент: $1"
                    ;;
            esac
        done
        ;;
esac

export ASSUME_YES

compose() {
    docker compose --env-file "$ENV_FILE" -f "$ROOT_DIR/$COMPOSE_FILE" "$@"
}

# compose_at VERSION ... — запускает compose с версией из аргумента, не меняя
# .env. Нужно, чтобы pull/migrate/up шли на новую версию, а .env обновлялся
# только после успешной проверки.
compose_at() {
    version=$1
    shift
    UNITMAN_VERSION="$version" docker compose --env-file "$ENV_FILE" \
        -f "$ROOT_DIR/$COMPOSE_FILE" "$@"
}

# migrate_backend_volumes_to_local IMAGE — переносит данные старых именованных
# Docker-томов в ./data. Непустые локальные каталоги не перезаписываются.
BACKEND_VOLUMES_MIGRATED=0
migrate_backend_volumes_to_local() {
    _migrate_backend_image=$1
    mkdir -p "$ROOT_DIR/data"

    _migrate_needed=0
    for _migrate_spec in \
        "unitman_pgdata:data/postgres" \
        "unitman_temporal-pgdata:data/temporal-postgres" \
        "unitman_redisdata:data/redis" \
        "unitman_beanstalkdata:data/beanstalkd" \
        "unitman_miniodata:data/minio" \
        "unitman_registrydata:data/registry" \
        "unitman_cacheregistrydata:data/registry-cache"
    do
        _migrate_volume=${_migrate_spec%%:*}
        _migrate_rel=${_migrate_spec#*:}
        _migrate_target="$ROOT_DIR/$_migrate_rel"
        if [ ! -d "$_migrate_target" ] || [ -z "$(ls -A "$_migrate_target" 2>/dev/null || true)" ]; then
            if docker volume inspect "$_migrate_volume" >/dev/null 2>&1; then
                _migrate_needed=1
                break
            fi
        fi
    done

    if [ "$_migrate_needed" = "1" ]; then
        # Копировать данные работающих PostgreSQL/Redis/MinIO нельзя: сначала
        # останавливаем и удаляем старые контейнеры, затем переносим
        # согласованные файлы. Именованные тома при down без -v сохраняются.
        log "Останавливаю старые контейнеры перед переносом томов данных"
        compose down --remove-orphans >/dev/null 2>&1 || true
        BACKEND_VOLUMES_MIGRATED=1
    fi

    for _migrate_spec in \
        "unitman_pgdata:data/postgres" \
        "unitman_temporal-pgdata:data/temporal-postgres" \
        "unitman_redisdata:data/redis" \
        "unitman_beanstalkdata:data/beanstalkd" \
        "unitman_miniodata:data/minio" \
        "unitman_registrydata:data/registry" \
        "unitman_cacheregistrydata:data/registry-cache"
    do
        _migrate_volume=${_migrate_spec%%:*}
        _migrate_rel=${_migrate_spec#*:}
        _migrate_target="$ROOT_DIR/$_migrate_rel"

        if [ -d "$_migrate_target" ] && [ -n "$(ls -A "$_migrate_target" 2>/dev/null || true)" ]; then
            continue
        fi
        if ! docker volume inspect "$_migrate_volume" >/dev/null 2>&1; then
            continue
        fi

        log "Переношу данные Docker-тома $_migrate_volume -> $_migrate_rel"
        if ! migrate_legacy_volume_to_local "$ROOT_DIR" "$_migrate_volume" "$_migrate_target" "$_migrate_backend_image"; then
            die "Не удалось перенести Docker-том $_migrate_volume в $_migrate_rel"
        fi
    done
}

kv_get() {
    file=$1
    key=$2
    [ -f "$file" ] || return 0
    awk -v k="$key" 'BEGIN{FS="="} $1==k {sub(/^[^=]*=/,""); print; exit}' "$file"
}

install_file() {
    src=$1
    dst=$2
    cp "$src" "$dst.tmp.$$"
    chmod 0755 "$dst.tmp.$$"
    # Атомарная замена: запущенный shell продолжает читать старый inode.
    mv "$dst.tmp.$$" "$dst"
}

install_manifests() {
    dir=$1
    [ -d "$dir" ] || die "Нет манифестов $dir"

    for file in compose.backend.yaml compose.runner.yaml unitman-runner.service; do
        [ -f "$dir/$file" ] && install_file "$dir/$file" "$ROOT_DIR/$file"
    done
    for file in unitman.sh unitman-runner.sh; do
        [ -f "$dir/$file" ] && install_file "$dir/$file" "$ROOT_DIR/$file"
    done

    if [ -d "$dir/lib" ]; then
        mkdir -p "$ROOT_DIR/lib"
        for file in "$dir"/lib/*; do
            [ -f "$file" ] && install_file "$file" "$ROOT_DIR/lib/$(basename "$file")"
        done
    fi

    if [ -d "$dir/config" ]; then
        mkdir -p "$ROOT_DIR/config"
        for file in "$dir"/config/*; do
            [ -f "$file" ] && install_file "$file" "$ROOT_DIR/config/$(basename "$file")"
        done
    fi

    # Операторские утилиты (registry-gc.sh). Устанавливаются, но никогда не
    # вызываются из install/update автоматически: чистка кэша остаётся ручной.
    if [ -d "$dir/scripts" ]; then
        mkdir -p "$ROOT_DIR/scripts"
        for file in "$dir"/scripts/*; do
            [ -f "$file" ] && install_file "$file" "$ROOT_DIR/scripts/$(basename "$file")"
        done
    fi

    if [ -d "$dir/runner" ]; then
        mkdir -p "$ROOT_DIR/runner"
        for file in "$dir"/runner/*; do
            [ -f "$file" ] && install_file "$file" "$ROOT_DIR/runner/$(basename "$file")"
        done
    fi
}

backup_db() {
    reason=$1
    from_version=${CURRENT_VERSION:-unknown}
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    dir="$BACKUP_DIR/${from_version}-to-${VERSION}-${stamp}"

    log "Бэкап БД ($reason) -> $dir"
    mkdir -p "$dir"
    chmod 700 "$dir"

    db_size=$(compose exec -T postgres psql -U "$DB_USER" -d "$DB_NAME" -tAc \
        'select pg_database_size(current_database())' | tr -d '[:space:]')
    case "$db_size" in
        ''|*[!0-9]*) die "Не удалось определить размер БД (postgres не запущен?)" ;;
    esac

    free_kb=$(df -Pk "$BACKUP_DIR" | awk 'NR==2 {print $4}')
    required_kb=$(( (db_size / 1024) * 3 + 2097152 ))
    if [ "$free_kb" -lt "$required_kb" ]; then
        die "Мало места для бэкапа: свободно ${free_kb} КБ, нужно ${required_kb} КБ"
    fi

    compose exec -T postgres pg_dump -U "$DB_USER" -d "$DB_NAME" \
        -Fc --no-owner --no-privileges > "$dir/app.dump"
    [ -s "$dir/app.dump" ] || die "pg_dump вернул пустой файл"

    compose exec -T postgres pg_restore -l < "$dir/app.dump" > "$dir/app.dump.list" \
        || die "Дамп не читается pg_restore -l"
    sha256sum "$dir/app.dump" > "$dir/app.dump.sha256"

    cp "$ENV_FILE" "$dir/env.copy"
    chmod 600 "$dir/env.copy"
    if [ -d "$ROOT_DIR/secrets/jwt" ]; then
        cp -r "$ROOT_DIR/secrets/jwt" "$dir/jwt"
        chmod -R 700 "$dir/jwt"
    fi

    cat > "$dir/meta.env" <<EOF
FROM_VERSION=$from_version
TO_VERSION=$VERSION
DB_SIZE_BYTES=$db_size
CREATED_AT=$stamp
BACKUP_REASON=$reason
EOF

    if [ -n "${BACKUP_POST_CMD:-}" ]; then
        log "Выгрузка бэкапа: $BACKUP_POST_CMD"
        sh -c "$BACKUP_POST_CMD \"$dir\"" || log "ВНИМАНИЕ: выгрузка бэкапа завершилась ошибкой"
    fi

    log "Бэкап готов: $dir"
    BACKUP_CREATED="$dir"

    # Ротация: оставляем KEEP последних каталогов.
    if [ "$KEEP" -gt 0 ] 2>/dev/null; then
        ls -1dt "$BACKUP_DIR"/*/ 2>/dev/null | tail -n "+$((KEEP + 1))" | while read -r old; do
            [ -n "$old" ] && rm -rf "$old"
        done
    fi
}

wait_ready() {
    expected=$1
    i=0
    while [ "$i" -lt 60 ]; do
        running=$(compose ps --services --filter status=running 2>/dev/null || true)
        ok=1
        for svc in web web-worker web-temporal front; do
            printf '%s\n' "$running" | grep -qx "$svc" || ok=0
        done

        if [ "$ok" = 1 ]; then
            code=$(curl -s -o /dev/null -w '%{http_code}' \
                "http://127.0.0.1:${API_PORT}/api/runner/list" 2>/dev/null || true)
            case "$code" in
                2*|3*|4*) ;;
                *) ok=0 ;;
            esac
        fi

        if [ "$ok" = 1 ]; then
            body=$(curl -fsS "http://127.0.0.1:${API_PORT}/api/version" 2>/dev/null || true)
            if [ -n "$body" ]; then
                printf '%s' "$body" | grep -F "$expected" >/dev/null 2>&1 \
                    || die "API отвечает версией, отличной от $expected: $body"
            else
                log "Эндпоинт /api/version недоступен в этой сборке: проверены контейнеры и HTTP-ответ API"
            fi
            return 0
        fi

        i=$((i + 1))
        sleep 2
    done

    return 1
}

# start_background_jobs [VERSION] — запускает планировщики фоновых задач
# (`app:jobs start`) в web-worker. RoadRunner создаёт сервисы планировщика
# через RPC, и они живут только в памяти процесса web-worker, поэтому команду
# нужно выполнять после каждого up/старта контейнера, а не только при установке.
start_background_jobs() {
    version=${1:-}
    i=0
    last_output=""

    while [ "$i" -lt 30 ]; do
        if [ -n "$version" ]; then
            if last_output=$(compose_at "$version" exec -T web-worker php bin/console app:jobs start 2>&1); then
                return 0
            fi
        else
            if last_output=$(compose exec -T web-worker php bin/console app:jobs start 2>&1); then
                return 0
            fi
        fi
        i=$((i + 1))
        sleep 2
    done

    [ -n "$last_output" ] && log "Последний вывод app:jobs start: $last_output"
    die "Не удалось запустить фоновые задачи (app:jobs start). Проверьте: docker compose --env-file $ENV_FILE -f $COMPOSE_FILE logs web-worker"
}

check_images() {
    expected=$1
    # .env ещё содержит старую версию: подставляем целевую через окружение.
    images=$(UNITMAN_VERSION="$expected" docker compose --env-file "$ENV_FILE" \
        -f "$ROOT_DIR/$COMPOSE_FILE" config --images 2>/dev/null || true)
    for name in unitman-backend unitman-front; do
        printf '%s\n' "$images" | grep -F "${name}:${expected}" >/dev/null 2>&1 \
            || die "Сервис $name не на версии $expected. Образы: $images"
    done
}

run_install() {
    need docker
    need curl
    need openssl
    docker compose version >/dev/null 2>&1 || die "Нужен docker compose v2"

    ghcr_login

    if [ -f "$ENV_FILE" ] && [ -n "$OFFLINE" ] && [ ! -f "$INSTALL_IN_PROGRESS" ]; then
        die "Установка уже есть: offline-обновление выполняется через ./unitman.sh update с UNITMAN_RELEASE_REPO, указывающим на локальный реестр"
    fi

    # Уже установлено: с версией — это обновление.
    if [ -f "$ENV_FILE" ] && [ -z "$OFFLINE" ] && [ ! -f "$INSTALL_IN_PROGRESS" ]; then
        CURRENT_VERSION=$(env_get UNITMAN_VERSION)
        [ -n "$TARGET" ] || die "Установка уже есть ($CURRENT_VERSION): используйте ./unitman.sh update <версия>, ./unitman.sh start или ./unitman.sh stop"
        log "Установка уже есть ($CURRENT_VERSION): передаю управление ./unitman.sh update"
        run_update
        return 0
    fi

    # Маркер незавершённой первичной установки: после исправления .env (например,
    # занятого порта) повторный install продолжит установку, а не уйдёт в update.
    : > "$INSTALL_IN_PROGRESS"

    PREFIX=${PREFIX_OVERRIDE:-$(env_get UNITMAN_IMAGE_PREFIX)}
    [ -n "$PREFIX" ] || PREFIX="$DEFAULT_REGISTRY"
    case "$PREFIX" in
        *CHANGE_ME*) die "--registry не заполнен" ;;
    esac

    REPO=$(release_repo "$PREFIX" "$(env_get UNITMAN_RELEASE_REPO)")
    [ -n "$TARGET" ] || TARGET="$DEFAULT_VERSION"

    mkdir -p "$RELEASES_DIR"
    BUNDLE="$RELEASES_DIR/.install-$$"

    if [ -n "$OFFLINE" ]; then
        if [ -d "$OFFLINE" ]; then
            mkdir -p "$BUNDLE"
            cp -R "$OFFLINE"/. "$BUNDLE"/
        elif [ -f "$OFFLINE" ]; then
            mkdir -p "$BUNDLE"
            tar -xzf "$OFFLINE" -C "$BUNDLE"
        else
            die "Не найден --offline путь: $OFFLINE"
        fi
        RESOLVED=$(json_get "$BUNDLE/release.json" version)
        : "${RESOLVED:=$TARGET}"
    else
        pull_release "$REPO" "$TARGET" "$BUNDLE"
        verify_release "$BUNDLE"
        RESOLVED=$(json_get "$BUNDLE/release.json" version)
        : "${RESOLVED:=$TARGET}"
    fi

    DEST="$RELEASES_DIR/$RESOLVED"
    rm -rf "$DEST"
    mv "$BUNDLE" "$DEST"

    install_manifests "$DEST"

    if [ ! -f "$ENV_FILE" ]; then
        log "Создаю $ENV_FILE"
        cp "$DEST/.env.example" "$ENV_FILE"
        env_set UNITMAN_VERSION "$RESOLVED"
        env_set UNITMAN_IMAGE_PREFIX "$PREFIX"

        chmod 600 "$ENV_FILE"
    else
        env_set UNITMAN_VERSION "$RESOLVED"
        env_set UNITMAN_IMAGE_PREFIX "$PREFIX"
    fi

    if [ -z "$PUBLIC_ADDRESS" ]; then
        PUBLIC_ADDRESS=${UNITMAN_PUBLIC_ADDRESS:-$(env_get UNITMAN_PUBLIC_ADDRESS)}
    fi
    if [ -z "$PUBLIC_ADDRESS" ] && [ "$ASSUME_YES" != "1" ] && [ -t 0 ]; then
        printf 'Публичный адрес сервера (IP или домен, без схемы и порта): '
        read -r PUBLIC_ADDRESS || PUBLIC_ADDRESS=""
    fi
    [ -n "$PUBLIC_ADDRESS" ] || die "Укажите --address <IP|домен> или UNITMAN_PUBLIC_ADDRESS"
    apply_public_address "$PUBLIC_ADDRESS"
    check_required_ports

    # All required secrets are generated once and never overwritten on update.
    # Values are never printed; output only names variables that were generated.
    ensure_env_secret() {
        key=$1
        [ -n "$(env_get "$key")" ] || env_set "$key" "$(openssl rand -hex 32)"
    }
    ensure_env_secret_b64() {
        key=$1
        [ -n "$(env_get "$key")" ] || env_set "$key" "$(openssl rand -base64 32)"
    }

    ensure_env_secret APP_SECRET
    ensure_env_secret MEDIATEKA_UPLOAD_TOKEN_SECRET
    ensure_env_secret OAUTH_STATE_SECRET
    ensure_env_secret JWT_PASSPHRASE
    ensure_env_secret DB_PASS
    ensure_env_secret REDIS_PASSWORD
    ensure_env_secret REDIS_USER_PASSWORD
    ensure_env_secret MINIO_ROOT_PASSWORD
    ensure_env_secret TEMPORAL_DB_PASSWORD
    ensure_env_secret RUNNER_SECRET_MASTER_KEY
    ensure_env_secret_b64 OPENCODE_CREDENTIALS_KEY
    ensure_env_secret_b64 LICHNIY_TOKEN_CREDENTIALS_KEY
    ensure_env_secret_b64 MAIL_SETTINGS_KEY
    ensure_env_secret CENTRIFUGO_API_KEY
    ensure_env_secret CENTRIFUGO_SECRET

    log "Секреты в $ENV_FILE заполнены (пустые значения сгенерированы, существующие сохранены)."

    chmod 600 "$ENV_FILE"

    # JWT-ключи монтируются в контейнеры и не попадают в образ.
    mkdir -p secrets
    chmod 700 secrets
    if [ ! -f secrets/jwt/private.pem ]; then
        log "Генерирую JWT-ключи в secrets/jwt"
        mkdir -p secrets/jwt
        chmod 700 secrets/jwt
        passphrase=$(env_get JWT_PASSPHRASE)
        [ -n "$passphrase" ] || die "JWT_PASSPHRASE пуст в $ENV_FILE"
        openssl genpkey -out secrets/jwt/private.pem -aes256 -algorithm rsa \
            -pkeyopt rsa_keygen_bits:4096 -pass "pass:${passphrase}"
        openssl pkey -in secrets/jwt/private.pem -out secrets/jwt/public.pem \
            -pubout -passin "pass:${passphrase}"
        chmod 600 secrets/jwt/private.pem
    fi
    chmod 700 secrets/jwt

    BACKUP_DIR=$(env_get BACKUP_DIR)
    : "${BACKUP_DIR:=./backups}"
    case "$BACKUP_DIR" in
        /*) ;;
        *) BACKUP_DIR="$ROOT_DIR/$BACKUP_DIR" ;;
    esac
    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"

    ensure_shared_network

    if [ -n "$OFFLINE" ]; then
        log "Offline-режим: образы не скачиваются, используются локальные"
    else
        log "Скачиваю образы $RESOLVED"
        if ! compose pull; then
            die "Не удалось скачать образы $RESOLVED. Если используется приватный реестр/зеркало и ошибка unauthorized: выполните docker login ghcr.io с токеном scope read:packages или задайте GHCR_USER/GHCR_TOKEN в окружении/.env."
        fi
    fi

    # Web Push не работает без VAPID-пары: публичный ключ отдаётся фронтенду,
    # приватный используется сервером. Генерируем один раз, пока оба значения
    # пусты; существующая пара сохраняется.
    if vapid_keys_need_generation; then
        log "Генерирую VAPID-ключи для Web Push"
        vapid_keys=$(compose run --rm --no-deps web php -r '
require "vendor/autoload.php";
$keys = Minishlink\WebPush\VAPID::createVapidKeys();
Minishlink\WebPush\VAPID::validate([
    "subject" => "mailto:admin@example.com",
    "publicKey" => $keys["publicKey"],
    "privateKey" => $keys["privateKey"],
]);
echo $keys["publicKey"], " ", $keys["privateKey"], PHP_EOL;
') || die "Не удалось сгенерировать VAPID-ключи"
        vapid_public=${vapid_keys%% *}
        vapid_private=${vapid_keys#* }
        vapid_keys_save "$vapid_public" "$vapid_private" \
            || die "Генератор VAPID вернул некорректную пару"
        log "VAPID-ключи записаны в $ENV_FILE (значения не печатаются)."
    fi

    log "Переношу старые тома данных в локальные каталоги, если они есть"
    migrate_backend_volumes_to_local "${PREFIX}/unitman-backend:${RESOLVED}"

    log "Готовлю базы данных"
    compose up -d --wait postgres temporal-postgres
    sync_postgres_password postgres "$(env_get DB_USER)" "$(env_get DB_NAME)" "$(env_get DB_PASS)"
    sync_postgres_password temporal-postgres temporal postgres "$(env_get TEMPORAL_DB_PASSWORD)"

    log "Применяю миграции"
    if ! compose run --rm migrate; then
        die "Миграции не применились. Если ошибка «password authentication failed»: каталог БД остался от прошлой установки с другим паролем. Для чистой установки остановите стек и удалите ./data (данные будут потеряны): docker compose --env-file $ENV_FILE -f $COMPOSE_FILE down && rm -rf ./data. Либо восстановите прежние DB_PASS/TEMPORAL_DB_PASSWORD в $ENV_FILE."
    fi

    log "Инициализирую таблицы проекций"
    if ! compose run --rm --no-deps web php bin/console app:projections:init --no-interaction; then
        die "Не удалось инициализировать таблицы проекций"
    fi

    log "Поднимаю сервисы"
    compose up -d --remove-orphans

    log "Запускаю фоновые задачи"
    start_background_jobs

    API_PORT=$(env_get UNITMAN_API_PORT)
    : "${API_PORT:=8082}"

    i=0
    while [ "$i" -lt 60 ]; do
        code=$(curl -s -o /dev/null -w '%{http_code}' \
            "http://127.0.0.1:${API_PORT}/api/runner/list" 2>/dev/null || true)
        case "$code" in
            2*|3*|4*) break ;;
        esac
        i=$((i + 1))
        sleep 2
    done
    if [ "$i" -ge 60 ]; then
        die "API не ответил за 120 секунд. Проверьте: docker compose --env-file $ENV_FILE -f $COMPOSE_FILE logs"
    fi

    # Копируем предсобранные образы юнита, IDE и workspace в кэш-реестр бэкенда:
    # он принимает push. Pull-through прокси (UNITMAN_REGISTRY_PUBLIC_PORT, :5000)
    # push не принимает (405), поэтому использовать его нельзя. Копирование
    # best-effort: при ошибке образы остаются в GHCR, откуда раннер тянет их
    # напрямую (config.ImagePrefix), и установка не прерывается.
    REGISTRY_PORT=$(env_get UNITMAN_CACHE_REGISTRY_PUBLIC_PORT)
    : "${REGISTRY_PORT:=5001}"
    REGISTRY="127.0.0.1:${REGISTRY_PORT}"
    i=0
    until curl -fsS "http://${REGISTRY}/v2/" >/dev/null 2>&1; do
        i=$((i + 1))
        [ "$i" -lt 60 ] || die "Кэш-реестр $REGISTRY не поднялся"
        sleep 2
    done

    for image in unit workspace workspace-ide; do
        SRC="${PREFIX}/unitman-${image}:${RESOLVED}"
        DST="${REGISTRY}/unitman/${image}:${RESOLVED}"
        log "Публикую $SRC -> $DST"
        if docker pull "$SRC" \
            && docker tag "$SRC" "$DST" \
            && docker push "$DST"; then
            :
        else
            log "  пропущено: не удалось опубликовать образ в $REGISTRY;"
            log "  раннер берёт образ напрямую из ${PREFIX}"
        fi
    done

    rm -f "$INSTALL_IN_PROGRESS"
    log "Готово: $RESOLVED"
    log "Проверьте:"
    log "  docker compose --env-file $ENV_FILE -f $COMPOSE_FILE ps"
    log "  curl -fsS http://127.0.0.1:${API_PORT}/api/runner/list || true"
    log "Обновление в дальнейшем: ./unitman.sh update <версия>"
}

run_update() {
    need docker
    need curl
    docker compose version >/dev/null 2>&1 || die "Нужен docker compose v2"
    [ -f "$ENV_FILE" ] || die "Нет $ENV_FILE: сначала выполните ./unitman.sh install"

    if [ -n "$PUBLIC_ADDRESS" ]; then
        apply_public_address "$PUBLIC_ADDRESS"
    else
        apply_public_address
    fi
    check_required_ports

    ghcr_login

    ensure_shared_network

    # ----------------------------------------------------------------------
    # Параметры установки
    # ----------------------------------------------------------------------

    PREFIX=${PREFIX_OVERRIDE:-$(env_get UNITMAN_IMAGE_PREFIX)}
    [ -n "$PREFIX" ] || die "UNITMAN_IMAGE_PREFIX не задан в .env или --registry"
    case "$PREFIX" in
        *CHANGE_ME*) die "UNITMAN_IMAGE_PREFIX не заполнен (--registry ghcr.io/owner)" ;;
    esac

    REPO=$(release_repo "$PREFIX" "${REPO_OVERRIDE:-$(env_get UNITMAN_RELEASE_REPO)}")
    CURRENT_VERSION=$(env_get UNITMAN_VERSION)

    BACKUP_DIR=${BACKUP_DIR_OVERRIDE:-$(env_get BACKUP_DIR)}
    : "${BACKUP_DIR:=$ROOT_DIR/backups}"
    case "$BACKUP_DIR" in
        /*) ;;
        *) BACKUP_DIR="$ROOT_DIR/$BACKUP_DIR" ;;
    esac
    KEEP=${KEEP:-$(env_get BACKUP_KEEP)}
    : "${KEEP:=5}"
    BACKUP_POST_CMD=$(env_get BACKUP_POST_CMD)
    DB_USER=$(env_get DB_USER)
    DB_NAME=$(env_get DB_NAME)

    API_PORT=$(env_get UNITMAN_API_PORT)
    : "${API_PORT:=8082}"

    mkdir -p "$RELEASES_DIR" "$BACKUP_DIR"

    # ----------------------------------------------------------------------
    # Откат
    # ----------------------------------------------------------------------

    if [ "$MODE" = "rollback" ]; then
        [ -f "$STATE_FILE" ] || die "Нет $STATE_FILE: откатывать нечего"

        PREV_VERSION=$(kv_get "$STATE_FILE" PREVIOUS_VERSION)
        PREV_MANIFESTS=$(kv_get "$STATE_FILE" PREVIOUS_MANIFESTS)
        PREV_BACKUP=$(kv_get "$STATE_FILE" BACKUP_DIR)

        [ -n "$PREV_VERSION" ] || die "В состоянии нет PREVIOUS_VERSION"
        [ -n "$PREV_MANIFESTS" ] && [ -d "$PREV_MANIFESTS" ] \
            || die "Нет манифестов предыдущей версии ($PREV_MANIFESTS). Откат возможен только из .releases"

        if [ "$RESTORE_DB" = "1" ] && [ -n "$PREV_BACKUP" ]; then
            [ -f "$PREV_BACKUP/app.dump" ] || die "Нет дампа $PREV_BACKUP/app.dump (используйте --manifests-only)"
            confirm "Восстановить БД из $PREV_BACKUP и вернуть версию $PREV_VERSION?"
        elif [ "$RESTORE_DB" = "1" ]; then
            log "Бэкап для этого перехода не создавался: откатываю только манифесты и образы"
            RESTORE_DB=0
        else
            confirm "Вернуть версию $PREV_VERSION без восстановления БД?"
        fi

        if [ "$RESTORE_DB" = "1" ]; then
            log "Останавливаю сервисы, которые пишут в БД"
            compose stop web web-worker web-temporal front >/dev/null 2>&1 || true

            log "Восстанавливаю БД из $PREV_BACKUP/app.dump"
            compose exec -T postgres dropdb -U "$DB_USER" --force "$DB_NAME"
            compose exec -T postgres createdb -U "$DB_USER" "$DB_NAME"
            compose exec -T postgres pg_restore -U "$DB_USER" -d "$DB_NAME" \
                --no-owner --no-privileges < "$PREV_BACKUP/app.dump"
        fi

        install_manifests "$PREV_MANIFESTS"
        env_set UNITMAN_VERSION "$PREV_VERSION"

        log "Поднимаю сервисы на $PREV_VERSION"
        compose_at "$PREV_VERSION" up -d --remove-orphans

        if ! wait_ready "$PREV_VERSION"; then
            die "Сервисы не вышли в готовность после отката. Логи: docker compose --env-file $ENV_FILE -f $COMPOSE_FILE logs"
        fi
        start_background_jobs "$PREV_VERSION"

        rm -f "$STATE_FILE"
        log "Откат завершён: $PREV_VERSION"
        log "Незавершённые задачи Temporal и собранные юниты могли остаться от новой версии — проверьте их в админке."
        return 0
    fi

    # ----------------------------------------------------------------------
    # Обновление
    # ----------------------------------------------------------------------

    [ -n "$TARGET" ] || { usage_update >&2; die "Укажите версию или --channel stable"; }

    PULL_DIR="$RELEASES_DIR/.pull-$$"
    log "Получаю релиз $TARGET из $REPO"
    pull_release "$REPO" "$TARGET" "$PULL_DIR"
    verify_release "$PULL_DIR"

    VERSION=$(json_get "$PULL_DIR/release.json" version)
    [ -n "$VERSION" ] || VERSION="$TARGET"

    DEST="$RELEASES_DIR/$VERSION"
    rm -rf "$DEST"
    mv "$PULL_DIR" "$DEST"

    if [ "$VERSION" = "$CURRENT_VERSION" ]; then
        log "Версия $VERSION уже установлена"
        return 0
    fi

    MIGRATIONS_PRESENT=$(json_get "$DEST/release.json" migrations.present)
    : "${MIGRATIONS_PRESENT:=true}"

    case "$BACKUP_MODE" in
        auto)
            if [ "$MIGRATIONS_PRESENT" = "true" ]; then
                DO_BACKUP=1
            else
                DO_BACKUP=0
            fi
            ;;
        always) DO_BACKUP=1 ;;
        never) DO_BACKUP=0 ;;
        *) die "--backup должен быть auto, always или never" ;;
    esac

    if [ "$DO_BACKUP" = "0" ]; then
        confirm "Бэкап БД не будет создан. Продолжить обновление до $VERSION?"
    fi

    confirm "Обновить установку с ${CURRENT_VERSION:-unknown} до $VERSION?"

    # Состояние пишем до изменений: при падении на любом шаге останется откат.
    if [ -n "$CURRENT_VERSION" ]; then
        PREVIOUS_MANIFESTS="$RELEASES_DIR/$CURRENT_VERSION"
    else
        PREVIOUS_MANIFESTS=""
    fi

    cat > "$STATE_FILE" <<EOF
PREVIOUS_VERSION=$CURRENT_VERSION
PREVIOUS_MANIFESTS=$PREVIOUS_MANIFESTS
BACKUP_DIR=
TARGET_VERSION=$VERSION
UPDATED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

    if [ "$DO_BACKUP" = "1" ]; then
        BACKUP_CREATED=""
        if [ "$MIGRATIONS_PRESENT" = "true" ]; then
            backup_db "миграции"
        else
            backup_db "принудительно"
        fi
        # Обновляем состояние путём с уже созданным бэкапом.
        tmp="$STATE_FILE.tmp.$$"
        awk -v d="$BACKUP_CREATED" 'BEGIN{FS="="} $1=="BACKUP_DIR" {print "BACKUP_DIR="d; next} {print}' \
            "$STATE_FILE" > "$tmp"
        mv "$tmp" "$STATE_FILE"
    fi

    log "Устанавливаю манифесты $VERSION"
    install_manifests "$DEST"
    if [ -n "$PREFIX_OVERRIDE" ]; then
        env_set UNITMAN_IMAGE_PREFIX "$PREFIX_OVERRIDE"
    fi

    log "Скачиваю образы $VERSION"
    compose_at "$VERSION" pull

    # Существующие установки до появления VAPID получают пару при первом
    # обновлении. Если оба ключа уже заданы, значения не меняются.
    if vapid_keys_need_generation; then
        log "Генерирую VAPID-ключи для Web Push"
        vapid_keys=$(compose_at "$VERSION" run --rm --no-deps web php -r '
require "vendor/autoload.php";
$keys = Minishlink\WebPush\VAPID::createVapidKeys();
Minishlink\WebPush\VAPID::validate([
    "subject" => "mailto:admin@example.com",
    "publicKey" => $keys["publicKey"],
    "privateKey" => $keys["privateKey"],
]);
echo $keys["publicKey"], " ", $keys["privateKey"], PHP_EOL;
') || die "Не удалось сгенерировать VAPID-ключи"
        vapid_public=${vapid_keys%% *}
        vapid_private=${vapid_keys#* }
        vapid_keys_save "$vapid_public" "$vapid_private" \
            || die "Генератор VAPID вернул некорректную пару"
        log "VAPID-ключи записаны в $ENV_FILE (значения не печатаются)."
    fi

    log "Переношу старые тома данных в локальные каталоги, если они есть"
    migrate_backend_volumes_to_local "${PREFIX}/unitman-backend:${VERSION}"

    if [ "$BACKEND_VOLUMES_MIGRATED" = "1" ]; then
        log "Поднимаю базы данных на локальных каталогах"
        compose_at "$VERSION" up -d --wait postgres temporal-postgres \
            || die "Не удалось запустить PostgreSQL после переноса данных"
    fi

    # Пароли в .env могли измениться (например, после восстановления из бэкапа):
    # синхронизируем роли с текущим .env, чтобы миграции не упали на аутентификации.
    sync_postgres_password postgres "$(env_get DB_USER)" "$(env_get DB_NAME)" "$(env_get DB_PASS)"
    sync_postgres_password temporal-postgres temporal postgres "$(env_get TEMPORAL_DB_PASSWORD)"

    log "Применяю миграции"
    compose_at "$VERSION" run --rm migrate

    log "Инициализирую таблицы проекций"
    if ! compose_at "$VERSION" run --rm --no-deps web php bin/console app:projections:init --no-interaction; then
        die "Не удалось инициализировать таблицы проекций. Откат: ./unitman.sh update --rollback"
    fi

    log "Пересоздаю сервисы"
    compose_at "$VERSION" up -d --remove-orphans

    if ! wait_ready "$VERSION"; then
        die "Сервисы не вышли в готовность. Откат: ./unitman.sh update --rollback"
    fi
    start_background_jobs "$VERSION"
    check_images "$VERSION"

    env_set UNITMAN_VERSION "$VERSION"
    tmp="$STATE_FILE.tmp.$$"
    awk -v d="$(date -u +%Y-%m-%dT%H:%M:%SZ)" 'BEGIN{FS="="} $1=="UPDATED_AT" {print "UPDATED_AT="d; next} {print}' \
        "$STATE_FILE" > "$tmp"
    mv "$tmp" "$STATE_FILE"

    log "Готово: $VERSION"
    log "  Манифесты: $DEST"
    if [ -n "${BACKUP_CREATED:-}" ]; then
        log "  Бэкап:    $BACKUP_CREATED"
    fi
    log "  Откат:    ./unitman.sh update --rollback"
    log "Не забудьте обновить раннер на сервере 2: ./unitman-runner.sh update $VERSION"
}

run_start() {
    [ -f "$ENV_FILE" ] || die "Нет $ENV_FILE: сначала выполните ./unitman.sh install"
    need docker
    docker compose version >/dev/null 2>&1 || die "Нужен docker compose v2"
    ensure_shared_network
    log "Запускаю существующий стек ($ENV_FILE)"
    compose up -d --remove-orphans
    log "Запускаю фоновые задачи"
    start_background_jobs
    log "Готово: сервисы запущены (без pull, миграций и изменения .env/секретов)."
}

run_stop() {
    [ -f "$ENV_FILE" ] || die "Нет $ENV_FILE: сначала выполните ./unitman.sh install"
    need docker
    docker compose version >/dev/null 2>&1 || die "Нужен docker compose v2"
    log "Останавливаю сервисы ($ENV_FILE)"
    compose stop
    log "Готово: сервисы остановлены (контейнеры, тома, .env и секреты сохранены)."
}

case "$COMMAND" in
    install) run_install ;;
    update) run_update ;;
    start) run_start ;;
    stop) run_stop ;;
esac
