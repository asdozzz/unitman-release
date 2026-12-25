#!/bin/sh
# Обновление сервера 1 (backend + front) по версии.
#
# Установка версии:   ./upgrade.sh v1.2.4
# Канал stable:       ./upgrade.sh --channel stable
# Откат последнего:   ./upgrade.sh --rollback
# Только манифесты:   ./upgrade.sh --rollback --manifests-only
#
# Релиз скачивается из GHCR как OCI-образ <prefix>/unitman-release:<tag>.
# Архивы GitHub Release не нужны: клиент уже авторизован в том же реестре,
# откуда берутся образы backend/front.
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$ROOT_DIR"

COMPOSE_FILE="${COMPOSE_FILE:-compose.backend.yaml}"
ENV_FILE="${ENV_FILE:-.env}"
RELEASES_DIR="$ROOT_DIR/.releases"
STATE_FILE="$RELEASES_DIR/state.env"
BACKUP_DIR_OVERRIDE=""
KEEP=""
PREFIX_OVERRIDE=""
REPO_OVERRIDE=""
PUBLIC_ADDRESS=""
TARGET=""
MODE="upgrade"
RESTORE_DB=1
BACKUP_MODE="auto"
ASSUME_YES=0

. "$ROOT_DIR/lib/release.sh"

usage() {
    cat <<'EOF'
Использование: ./upgrade.sh [ОПЦИИ] [VERSION|CHANNEL]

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
            usage
            exit 0
            ;;
        v[0-9]*|[0-9]*|stable|rc|latest)
            TARGET="$1"
            shift
            ;;
        *)
            usage >&2
            die "Неизвестный аргумент: $1"
            ;;
    esac
done

export ASSUME_YES

need docker
need curl
docker compose version >/dev/null 2>&1 || die "Нужен docker compose v2"
[ -f "$ENV_FILE" ] || die "Нет $ENV_FILE: сначала выполните install.sh"

if [ -n "$PUBLIC_ADDRESS" ]; then
    apply_public_address "$PUBLIC_ADDRESS"
else
    apply_public_address
fi
check_required_ports

ghcr_login

ensure_shared_network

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
    for file in install.sh upgrade.sh install-runner.sh upgrade-runner.sh; do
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
    # вызываются из install.sh/upgrade.sh: чистка кэша остаётся ручной.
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

# --------------------------------------------------------------------------
# Параметры установки
# --------------------------------------------------------------------------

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

API_PORT=$(env_get UNITMAN_API_PORT)
: "${API_PORT:=8082}"

mkdir -p "$RELEASES_DIR" "$BACKUP_DIR"

# --------------------------------------------------------------------------
# Откат
# --------------------------------------------------------------------------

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
        die "Сервисы не вышли в готовность после откката. Логи: docker compose --env-file $ENV_FILE -f $COMPOSE_FILE logs"
    fi

    rm -f "$STATE_FILE"
    log "Откат завершён: $PREV_VERSION"
    log "Незавершённые задачи Temporal и собранные юниты могли остаться от новой версии — проверьте их в админке."
    exit 0
fi

# --------------------------------------------------------------------------
# Обновление
# --------------------------------------------------------------------------

[ -n "$TARGET" ] || { usage >&2; die "Укажите версию или --channel stable"; }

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
    exit 0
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

# Пароли в .env могли измениться (например, после восстановления из бэкапа):
# синхронизируем роли с текущим .env, чтобы миграции не упали на аутентификации.
sync_postgres_password postgres "$(env_get DB_USER)" "$(env_get DB_NAME)" "$(env_get DB_PASS)"
sync_postgres_password temporal-postgres temporal postgres "$(env_get TEMPORAL_DB_PASSWORD)"

log "Применяю миграции"
compose_at "$VERSION" run --rm migrate

log "Пересоздаю сервисы"
compose_at "$VERSION" up -d --remove-orphans

if ! wait_ready "$VERSION"; then
    die "Сервисы не вышли в готовность. Откат: ./upgrade.sh --rollback"
fi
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
log "  Откат:    ./upgrade.sh --rollback"
log "Не забудьте обновить раннер на сервере 2: ./upgrade-runner.sh $VERSION"
