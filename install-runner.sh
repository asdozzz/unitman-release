#!/bin/sh
# Установка сервера 2 (runner).
#
#   ./install-runner.sh <backend-host>
#   ./install-runner.sh --version v1.2.4 --registry ghcr.io/owner <backend-host>
#   ./install-runner.sh --offline ./unitman-release_v1.2.4.tar.gz <backend-host>
#
# Если раннер уже установлен, скрипт передаёт управление upgrade-runner.sh.
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$ROOT_DIR"

RUNTIME_HOME="${UNITMAN_HOME:-}"
RELEASES_DIR=""
DEFAULT_VERSION="stable"
DEFAULT_REGISTRY="ghcr.io/asdozzz"
RELEASE_LIB_URL="https://raw.githubusercontent.com/asdozzz/unitman-release/main/lib/release.sh"

VERSION=""
PREFIX=""
OFFLINE=""
BACKEND_HOST=""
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

if [ "$(id -u)" -eq 0 ]; then
    IS_ROOT=1
else
    IS_ROOT=0
fi

if [ -z "$RUNTIME_HOME" ]; then
    if [ "$IS_ROOT" = "1" ]; then
        RUNTIME_HOME="/opt/unitman"
    else
        [ -n "${HOME:-}" ] || die "Не задан HOME: укажите --home DIR"
        RUNTIME_HOME="${XDG_DATA_HOME:-$HOME/.local/share}/unitman"
    fi
fi
RELEASES_DIR="$RUNTIME_HOME/.releases"

usage() {
    cat <<'EOF'
Использование: ./install-runner.sh [ОПЦИИ] <backend-host>

  --version VERSION   версия релиза, например v1.2.4 (по умолчанию stable)
  --registry PREFIX   префикс реестра (по умолчанию ghcr.io/asdozzz)
  --offline PATH      каталог или tar.gz с манифестами релиза
  --home DIR          каталог установки, по умолчанию /opt/unitman под root
                      или $HOME/.local/share/unitman под обычным пользователем
  --yes, -y           без подтверждений
  -h, --help          эта справка

backend-host — адрес API сервера 1, например http://203.0.113.10:8082
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --version)
            VERSION="$2"
            shift 2
            ;;
        --registry)
            PREFIX="$2"
            shift 2
            ;;
        --offline)
            OFFLINE="$2"
            shift 2
            ;;
        --home)
            RUNTIME_HOME="$2"
            RELEASES_DIR="$RUNTIME_HOME/.releases"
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
        -*)
            usage >&2
            die "Неизвестный флаг: $1"
            ;;
        *)
            BACKEND_HOST="$1"
            shift
            ;;
    esac
done

export ASSUME_YES
need docker
docker compose version >/dev/null 2>&1 || die "Нужен docker compose v2"

if ! docker info --format '{{json .Runtimes}}' | grep -q 'sysbox-runc'; then
    die "Не найден docker runtime sysbox-runc. Установите sysbox и повторите."
fi

ghcr_login

ensure_shared_network

# Уже установленный раннер обновляем тем же механизмом, что и upgrade-runner.sh.
if [ -x "$RUNTIME_HOME/unitman-runner" ] && [ -f "$RUNTIME_HOME/config.json" ] && [ -z "$OFFLINE" ]; then
    [ -n "$VERSION" ] || die "Раннер уже установлен: укажите --version для обновления"
    if [ -f "$ROOT_DIR/upgrade-runner.sh" ]; then
        log "Раннер уже установлен: передаю управление upgrade-runner.sh"
        if [ "$ASSUME_YES" = "1" ]; then
            exec "$ROOT_DIR/upgrade-runner.sh" --yes --home "$RUNTIME_HOME" "$VERSION"
        fi
        exec "$ROOT_DIR/upgrade-runner.sh" --home "$RUNTIME_HOME" "$VERSION"
    fi
fi

[ -n "$BACKEND_HOST" ] || { usage >&2; die "Укажите backend-host"; }

PREFIX=${PREFIX:-${UNITMAN_IMAGE_PREFIX:-}}
[ -n "$PREFIX" ] || PREFIX="$DEFAULT_REGISTRY"
REPO=$(release_repo "$PREFIX" "${UNITMAN_RELEASE_REPO:-}")
[ -n "$VERSION" ] || VERSION="$DEFAULT_VERSION"

if ! mkdir -p "$RELEASES_DIR" "$RUNTIME_HOME/backups" 2>/dev/null; then
    die "Нет прав на запись в $RUNTIME_HOME. Укажите --home <доступный каталог> или запустите через sudo."
fi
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
else
    pull_release "$REPO" "$VERSION" "$BUNDLE"
    verify_release "$BUNDLE"
fi

RESOLVED=$(json_get "$BUNDLE/release.json" version)
: "${RESOLVED:=$VERSION}"
DEST="$RELEASES_DIR/$RESOLVED"
rm -rf "$DEST"
mv "$BUNDLE" "$DEST"

[ -f "$DEST/unitman-runner" ] || die "В релизе нет бинаря unitman-runner"

install -d "$RUNTIME_HOME"
install -m 0755 "$DEST/unitman-runner" "$RUNTIME_HOME/unitman-runner"

mkdir -p "$RUNTIME_HOME/runner" "$RUNTIME_HOME/.docker/proxy"
for file in "$DEST"/runner/*; do
    [ -f "$file" ] || continue
    base=$(basename "$file")
    install -m 0644 "$file" "$RUNTIME_HOME/runner/$base"
    install -m 0644 "$file" "$RUNTIME_HOME/.docker/proxy/$base"
done
[ -f "$DEST/compose.runner.yaml" ] && install -m 0644 "$DEST/compose.runner.yaml" "$RUNTIME_HOME/compose.runner.yaml"
[ -f "$DEST/unitman-runner.service" ] && install -m 0644 "$DEST/unitman-runner.service" "$RUNTIME_HOME/unitman-runner.service"

if [ -d "$DEST/lib" ]; then
    mkdir -p "$RUNTIME_HOME/lib"
    for file in "$DEST"/lib/*; do install -m 0755 "$file" "$RUNTIME_HOME/lib/$(basename "$file")"; done
fi
for file in upgrade-runner.sh install-runner.sh; do
    [ -f "$DEST/$file" ] && install -m 0755 "$DEST/$file" "$RUNTIME_HOME/$file"
done

if [ ! -f "$RUNTIME_HOME/config.json" ]; then
    log "Регистрирую раннер на $BACKEND_HOST"
    ( cd "$RUNTIME_HOME" && ./unitman-runner init "$BACKEND_HOST" )
fi

if [ "$IS_ROOT" = "1" ] && [ -f "$RUNTIME_HOME/unitman-runner.service" ] && [ -d /etc/systemd/system ]; then
    install -m 0644 "$RUNTIME_HOME/unitman-runner.service" /etc/systemd/system/unitman-runner.service
    systemctl daemon-reload
    systemctl enable --now unitman-runner
    systemctl restart unitman-runner
    sleep 3
    systemctl is-active --quiet unitman-runner || die "unitman-runner не активен: journalctl -u unitman-runner"
else
    if [ "$IS_ROOT" != "1" ]; then
        log "Установка без root: systemd-юнит не устанавливается, раннер запускается в фоне."
        log "  Для системного сервиса в /opt/unitman запустите скрипт через sudo."
    fi
    ( cd "$RUNTIME_HOME" && ./unitman-runner start )
fi

( cd "$RUNTIME_HOME" && docker compose -f compose.runner.yaml up -d )

log "Готово: $("$RUNTIME_HOME/unitman-runner" version 2>/dev/null || printf '%s' "$RESOLVED")"
log "Дальше: в админке задайте публичный адрес раннера (publicAddress) на порт 8087."
log "Проверка: curl -fsS http://127.0.0.1:8087/__unitman/health"
log "Обновление: $RUNTIME_HOME/upgrade-runner.sh <версия>"
