#!/bin/sh
# Установка сервера 2 (runner). Запускать из каталога с ассетами релиза:
#   ./install-runner.sh <backend-host>
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$ROOT_DIR"

if [ "$#" -lt 1 ]; then
    echo "Использование: $0 <backend-host>" >&2
    exit 1
fi

BACKEND_HOST="$1"
RUNTIME_HOME="${UNITMAN_HOME:-/opt/unitman}"

command -v docker >/dev/null 2>&1 || {
    echo "Не найден docker" >&2
    exit 1
}
docker compose version >/dev/null 2>&1 || {
    echo "Нужен docker compose v2" >&2
    exit 1
}

if ! docker info --format '{{json .Runtimes}}' | grep -q 'sysbox-runc'; then
    echo "Не найден docker runtime sysbox-runc. Установите sysbox и повторите." >&2
    exit 1
fi

if [ ! -x ./unitman-runner ]; then
    echo "Нет бинаря unitman-runner. Распакуйте unitman-runner_*_linux_amd64.tar.gz рядом со скриптом." >&2
    exit 1
fi

if [ -n "${GHCR_TOKEN:-}" ] && [ -n "${GHCR_USER:-}" ]; then
    printf '%s' "$GHCR_TOKEN" | docker login ghcr.io -u "$GHCR_USER" --password-stdin
fi

install -d "$RUNTIME_HOME"
install -m 0755 ./unitman-runner "$RUNTIME_HOME/unitman-runner"

mkdir -p "$RUNTIME_HOME/runner" "$RUNTIME_HOME/.docker/proxy"
cp ./runner/nginx.conf "$RUNTIME_HOME/runner/nginx.conf"
cp ./runner/index.html "$RUNTIME_HOME/runner/index.html"
cp ./runner/nginx.conf "$RUNTIME_HOME/.docker/proxy/nginx.conf"
cp ./runner/index.html "$RUNTIME_HOME/.docker/proxy/index.html"
cp ./compose.runner.yaml "$RUNTIME_HOME/compose.runner.yaml"

cd "$RUNTIME_HOME"
echo "Регистрирую раннер на $BACKEND_HOST"
./unitman-runner init "$BACKEND_HOST"

install -m 0644 "$ROOT_DIR/unitman-runner.service" /etc/systemd/system/unitman-runner.service
systemctl daemon-reload
systemctl enable --now unitman-runner

docker compose -f compose.runner.yaml up -d

echo "Готово."
echo "Дальше: в админке задайте публичный адрес раннера (publicAddress) на порт 8087."
echo "Проверка: curl -fsS http://127.0.0.1:8087/__unitman/health"
