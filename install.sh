#!/bin/sh
# Установка сервера 1 (backend + front). Запускать из каталога с ассетами релиза.
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$ROOT_DIR"

COMPOSE_FILE="${COMPOSE_FILE:-compose.backend.yaml}"
ENV_FILE="${ENV_FILE:-.env}"

need() {
    command -v "$1" >/dev/null 2>&1 || {
        echo "Не найдено: $1" >&2
        exit 1
    }
}

need docker
docker compose version >/dev/null 2>&1 || {
    echo "Нужен docker compose v2" >&2
    exit 1
}

random_hex() {
    openssl rand -hex 32
}

random_b64() {
    openssl rand -base64 32
}

if [ ! -f "$ENV_FILE" ]; then
    echo "Создаю $ENV_FILE из .env.example"
    cp .env.example "$ENV_FILE"

    # Секреты. Значения можно заменить вручную после установки.
    sed -i \
        -e "s|^APP_SECRET=.*|APP_SECRET=$(random_hex)|" \
        -e "s|^JWT_PASSPHRASE=.*|JWT_PASSPHRASE=$(random_hex)|" \
        -e "s|^DB_PASS=.*|DB_PASS=$(random_hex)|" \
        -e "s|^RUNNER_SECRET_MASTER_KEY=.*|RUNNER_SECRET_MASTER_KEY=$(random_hex)|" \
        -e "s|^REDIS_PASSWORD=.*|REDIS_PASSWORD=$(random_hex)|" \
        -e "s|^REDIS_USER_PASSWORD=.*|REDIS_USER_PASSWORD=$(random_hex)|" \
        -e "s|^MINIO_ROOT_PASSWORD=.*|MINIO_ROOT_PASSWORD=$(random_hex)|" \
        -e "s|^TEMPORAL_DB_PASSWORD=.*|TEMPORAL_DB_PASSWORD=$(random_hex)|" \
        -e "s|^CENTRIFUGO_API_KEY=.*|CENTRIFUGO_API_KEY=$(random_hex)|" \
        -e "s|^CENTRIFUGO_SECRET=.*|CENTRIFUGO_SECRET=$(random_hex)|" \
        -e "s|^OPENCODE_CREDENTIALS_KEY=.*|OPENCODE_CREDENTIALS_KEY=$(random_b64)|" \
        -e "s|^LICHNIY_TOKEN_CREDENTIALS_KEY=.*|LICHNIY_TOKEN_CREDENTIALS_KEY=$(random_b64)|" \
        "$ENV_FILE"
    chmod 600 "$ENV_FILE"
    echo "Проверьте в $ENV_FILE: UNITMAN_REGISTRY_PUBLIC_ADDRESS, VITE_API_HOST, VITE_CENTRIFUGE_HOST."
fi

# JWT-ключи монтируются в контейнеры и не попадают в образ.
if [ ! -f secrets/jwt/private.pem ]; then
    echo "Генерирую JWT-ключи в secrets/jwt"
    mkdir -p secrets/jwt
    # shellcheck disable=SC1090
    . "./$ENV_FILE"
    openssl genpkey -out secrets/jwt/private.pem -aes256 -algorithm rsa \
        -pkeyopt rsa_keygen_bits:4096 -pass "pass:${JWT_PASSPHRASE}"
    openssl pkey -in secrets/jwt/private.pem -out secrets/jwt/public.pem \
        -pubout -passin "pass:${JWT_PASSPHRASE}"
    chmod 600 secrets/jwt/private.pem
fi

if [ -n "${GHCR_TOKEN:-}" ] && [ -n "${GHCR_USER:-}" ]; then
    echo "Логин в GHCR как $GHCR_USER"
    printf '%s' "$GHCR_TOKEN" | docker login ghcr.io -u "$GHCR_USER" --password-stdin
fi

echo "Скачиваю образы"
docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" pull

echo "Применяю миграции"
docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" run --rm migrate

echo "Поднимаю сервисы"
docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up -d

# Раннер берёт образы юнита и IDE из локального реестра бэкенда.
# Копируем их из GHCR в unitman-registry под именами, которые ждёт раннер.
if [ -n "${UNITMAN_VERSION:-}" ] && [ -n "${UNITMAN_IMAGE_PREFIX:-}" ]; then
    REGISTRY="127.0.0.1:${UNITMAN_REGISTRY_PUBLIC_PORT:-5000}"
    echo "Жду готовности локального реестра $REGISTRY"
    i=0
    until wget -q -O /dev/null "http://${REGISTRY}/v2/" 2>/dev/null || \
          curl -fsS "http://${REGISTRY}/v2/" >/dev/null 2>&1; do
        i=$((i + 1))
        [ "$i" -lt 60 ] || {
            echo "Реестр $REGISTRY не поднялся" >&2
            exit 1
        }
        sleep 2
    done
    for image in unit ide; do
        SRC="${UNITMAN_IMAGE_PREFIX}/unitman-${image}:${UNITMAN_VERSION}"
        DST="${REGISTRY}/unitman/${image}:${UNITMAN_VERSION}"
        echo "Публикую $SRC -> $DST"
        docker pull "$SRC"
        docker tag "$SRC" "$DST"
        docker push "$DST"
    done
fi

echo "Готово. Проверьте:"
echo "  docker compose --env-file $ENV_FILE -f $COMPOSE_FILE ps"
echo "  curl -fsS http://127.0.0.1:${UNITMAN_API_PORT:-8082}/api/health || true"
