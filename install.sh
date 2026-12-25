#!/bin/sh
# Установка сервера 1 (backend + front).
#
# Установка версии:  ./install.sh [VERSION] [--address IP|DOMAIN] [--registry PREFIX]
# По умолчанию:      stable из ghcr.io/asdozzz; адрес спрашивается интерактивно
# Обновление:        ./upgrade.sh v1.2.4
# Без сети (архив):  ./install.sh --offline ./unitman-release_v1.2.4.tar.gz
#
# Манифесты и скрипты берутся из OCI-образа <prefix>/unitman-release:<версия>
# в том же реестре, что и образы приложения, поэтому отдельный архив не нужен.
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$ROOT_DIR"

ENV_FILE="${ENV_FILE:-.env}"
RELEASES_DIR="$ROOT_DIR/.releases"
INSTALL_IN_PROGRESS="$ROOT_DIR/.install-in-progress"
COMPOSE_FILE="compose.backend.yaml"

DEFAULT_VERSION="stable"
DEFAULT_REGISTRY="ghcr.io/asdozzz"
RELEASE_LIB_URL="https://raw.githubusercontent.com/asdozzz/unitman-release/main/lib/release.sh"

VERSION=""
PREFIX=""
OFFLINE=""
PUBLIC_ADDRESS=""
ASSUME_YES=0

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
Использование: ./install.sh [VERSION] [ОПЦИИ]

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

while [ "$#" -gt 0 ]; do
    case "$1" in
        --version)
            [ "$#" -ge 2 ] || die "--version требует значение"
            VERSION="$2"
            shift 2
            ;;
        v[0-9]*|[0-9]*|stable|rc|latest)
            VERSION="$1"
            shift
            ;;
        --registry)
            [ "$#" -ge 2 ] || die "--registry требует значение"
            PREFIX="$2"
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
            usage
            exit 0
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
need openssl
docker compose version >/dev/null 2>&1 || die "Нужен docker compose v2"

ghcr_login

if [ -f "$ENV_FILE" ] && [ -n "$OFFLINE" ] && [ ! -f "$INSTALL_IN_PROGRESS" ]; then
    die "Установка уже есть: offline-обновление выполняется через upgrade.sh с UNITMAN_RELEASE_REPO, указывающим на локальный реестр"
fi

# --------------------------------------------------------------------------
# Уже установлено: обновление по версии
# --------------------------------------------------------------------------

if [ -f "$ENV_FILE" ] && [ -z "$OFFLINE" ] && [ ! -f "$INSTALL_IN_PROGRESS" ]; then
    CURRENT_VERSION=$(env_get UNITMAN_VERSION)
    [ -n "$VERSION" ] || die "Установка уже есть ($CURRENT_VERSION): укажите версию для обновления (например ./install.sh v1.2.4)"
    TARGET="$VERSION"

    if [ -f "$ROOT_DIR/upgrade.sh" ]; then
        log "Установка уже есть ($CURRENT_VERSION): передаю управление upgrade.sh"
        if [ "$ASSUME_YES" = "1" ]; then
            if [ -n "$PUBLIC_ADDRESS" ]; then
                exec "$ROOT_DIR/upgrade.sh" --yes --address "$PUBLIC_ADDRESS" "$TARGET"
            fi
            exec "$ROOT_DIR/upgrade.sh" --yes "$TARGET"
        fi
        if [ -n "$PUBLIC_ADDRESS" ]; then
            exec "$ROOT_DIR/upgrade.sh" --address "$PUBLIC_ADDRESS" "$TARGET"
        fi
        exec "$ROOT_DIR/upgrade.sh" "$TARGET"
    fi
fi

# Маркер незавершённой первичной установки: после исправления .env (например,
# занятого порта) повторный install.sh продолжит установку, а не уйдёт в upgrade.
: > "$INSTALL_IN_PROGRESS"

# --------------------------------------------------------------------------
# Получение манифестов
# --------------------------------------------------------------------------

PREFIX=${PREFIX:-$(env_get UNITMAN_IMAGE_PREFIX)}
[ -n "$PREFIX" ] || PREFIX="$DEFAULT_REGISTRY"
case "$PREFIX" in
    *CHANGE_ME*) die "--registry не заполнен" ;;
esac

REPO=$(release_repo "$PREFIX" "$(env_get UNITMAN_RELEASE_REPO)")
[ -n "$VERSION" ] || VERSION="$DEFAULT_VERSION"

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
    : "${RESOLVED:=$VERSION}"
else
    pull_release "$REPO" "$VERSION" "$BUNDLE"
    verify_release "$BUNDLE"
    RESOLVED=$(json_get "$BUNDLE/release.json" version)
    : "${RESOLVED:=$VERSION}"
fi

DEST="$RELEASES_DIR/$RESOLVED"
rm -rf "$DEST"
mv "$BUNDLE" "$DEST"

# --------------------------------------------------------------------------
# Раскладка файлов в рабочий каталог
# --------------------------------------------------------------------------

install_file() {
    src=$1
    dst=$2
    cp "$src" "$dst.tmp.$$"
    chmod 0755 "$dst.tmp.$$"
    mv "$dst.tmp.$$" "$dst"
}

for file in "$COMPOSE_FILE" compose.runner.yaml unitman-runner.service; do
    [ -f "$DEST/$file" ] && install_file "$DEST/$file" "$ROOT_DIR/$file"
done
for file in upgrade.sh install.sh install-runner.sh upgrade-runner.sh; do
    [ -f "$DEST/$file" ] && install_file "$DEST/$file" "$ROOT_DIR/$file"
done
[ -d "$DEST/lib" ] && {
    mkdir -p "$ROOT_DIR/lib"
    for file in "$DEST"/lib/*; do install_file "$file" "$ROOT_DIR/lib/$(basename "$file")"; done
}
[ -d "$DEST/config" ] && {
    mkdir -p "$ROOT_DIR/config"
    for file in "$DEST"/config/*; do install_file "$file" "$ROOT_DIR/config/$(basename "$file")"; done
}
[ -d "$DEST/runner" ] && {
    mkdir -p "$ROOT_DIR/runner"
    for file in "$DEST"/runner/*; do install_file "$file" "$ROOT_DIR/runner/$(basename "$file")"; done
}

# --------------------------------------------------------------------------
# .env и секреты
# --------------------------------------------------------------------------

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

# All required secrets are generated once and never overwritten on upgrade.
# Values are never printed; output only names variables that were generated.
# - hex keys:    openssl rand -hex 32 (64 hex chars)
# - base64 keys: openssl rand -base64 32 (AES-256-GCM master keys expect this)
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

# --------------------------------------------------------------------------
# Запуск
# --------------------------------------------------------------------------

compose() {
    docker compose --env-file "$ENV_FILE" -f "$ROOT_DIR/$COMPOSE_FILE" "$@"
}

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
# приватный используется сервером. Генерируем один раз после pull, пока оба
# значения пусты; ротация — вручную очистить оба и повторить установку.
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

log "Готовлю базы данных"
compose up -d --wait postgres temporal-postgres
sync_postgres_password postgres "$(env_get DB_USER)" "$(env_get DB_NAME)" "$(env_get DB_PASS)"
sync_postgres_password temporal-postgres temporal postgres "$(env_get TEMPORAL_DB_PASSWORD)"

log "Применяю миграции"
if ! compose run --rm migrate; then
    die "Миграции не применились. Если ошибка «password authentication failed»: том БД остался от прошлой установки с другим паролем. Для чистой установки удалите тома (данные будут потеряны): docker compose --env-file $ENV_FILE -f $COMPOSE_FILE down -v. Либо восстановите прежние DB_PASS/TEMPORAL_DB_PASSWORD в $ENV_FILE."
fi

log "Поднимаю сервисы"
compose up -d --remove-orphans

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
log "Обновление в дальнейшем: ./upgrade.sh <версия>"
