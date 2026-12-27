#!/bin/sh
# Жизненный цикл сервера 2 (runner): install, update, start, stop.
#
#   ./unitman-runner.sh install <backend-host> [--version ...] [--registry ...] [--offline ...] [--home DIR] [--yes]
#   ./unitman-runner.sh update  [VERSION|--channel stable] [--rollback] [--registry ...] [--home DIR] [--no-restart] [--yes]
#   ./unitman-runner.sh start   [--home DIR]
#   ./unitman-runner.sh stop    [--home DIR]
#
# config.json создаётся только при первичной установке. update/start/stop и
# повторный install с существующим config.json никогда не вызывают init и не
# меняют runnerId/секрет. Бинарь скачивается из OCI-образа
# <prefix>/unitman-release:<версия> и сверяется по checksums.txt.
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$ROOT_DIR"

RUNTIME_HOME="${UNITMAN_HOME:-}"
DEFAULT_VERSION="stable"
DEFAULT_REGISTRY="ghcr.io/asdozzz"
RELEASE_LIB_URL="https://raw.githubusercontent.com/asdozzz/unitman-release/main/lib/release.sh"

COMMAND=""
TARGET=""
PREFIX_OVERRIDE=""
OFFLINE=""
BACKEND_HOST=""
MODE="upgrade"
NO_RESTART=0
REPO_OVERRIDE=""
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

usage() {
    cat <<'EOF'
Использование: ./unitman-runner.sh <команда> [ОПЦИИ]

Команды:
  install <backend-host>  первичная установка и регистрация раннера
  update [VERSION]        обновление или откат бинаря без изменения config.json
  start                   запустить раннер и nginx-прокси
  stop                    остановить раннер и nginx-прокси

Опции install:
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

usage_install() {
    usage
}

usage_update() {
    cat <<'EOF'
Использование: ./unitman-runner.sh update [ОПЦИИ] [VERSION|CHANNEL]

  --version VERSION    версия релиза, например v1.2.4
  --channel CHANNEL    взять версию из указателя, например stable
  --rollback           вернуть предыдущий бинарь
  --registry PREFIX    префикс реестра, например ghcr.io/owner
  --release-repo REPO  репозиторий релиза, по умолчанию <prefix>/unitman-release
  --home DIR           каталог установки, по умолчанию /opt/unitman под root
                       или $HOME/.local/share/unitman под обычным пользователем
  --no-restart         не перезапускать раннер
  --yes, -y            без подтверждений
  -h, --help           эта справка

config.json с регистрацией и секретами не изменяется.
EOF
}

usage_start() {
    cat <<'EOF'
Использование: ./unitman-runner.sh start [--home DIR]

Запускает systemd-юнит unitman-runner (под root, если он установлен) либо
фоновый процесс unitman-runner, затем поднимает nginx-прокси compose.
config.json не изменяется.
EOF
}

usage_stop() {
    cat <<'EOF'
Использование: ./unitman-runner.sh stop [--home DIR]

Останавливает systemd-юнит unitman-runner (под root, если он установлен) либо
фоновый процесс unitman-runner, затем останавливает nginx-прокси compose.
config.json не изменяется.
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
        # Совместимый краткий запуск установки: backend-host без команды.
        case "$1" in
            http://*|https://*)
                COMMAND="install"
                ;;
            *)
                usage >&2
                die "Неизвестная команда: $1"
                ;;
        esac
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
                --registry)
                    [ "$#" -ge 2 ] || die "--registry требует значение"
                    PREFIX_OVERRIDE="$2"
                    shift 2
                    ;;
                --offline)
                    [ "$#" -ge 2 ] || die "--offline требует путь"
                    OFFLINE="$2"
                    shift 2
                    ;;
                --home)
                    [ "$#" -ge 2 ] || die "--home требует значение"
                    RUNTIME_HOME="$2"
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
                v[0-9]*|[0-9]*|stable|rc|latest)
                    TARGET="$1"
                    shift
                    ;;
                -*)
                    usage_install >&2
                    die "Неизвестный флаг: $1"
                    ;;
                *)
                    [ -z "$BACKEND_HOST" ] || { usage_install >&2; die "Лишний аргумент: $1"; }
                    BACKEND_HOST="$1"
                    shift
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
                --home)
                    [ "$#" -ge 2 ] || die "--home требует значение"
                    RUNTIME_HOME="$2"
                    shift 2
                    ;;
                --no-restart)
                    NO_RESTART=1
                    shift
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
    start|stop)
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --home)
                    [ "$#" -ge 2 ] || die "--home требует значение"
                    RUNTIME_HOME="$2"
                    shift 2
                    ;;
                -h|--help)
                    if [ "$COMMAND" = "start" ]; then usage_start; else usage_stop; fi
                    exit 0
                    ;;
                *)
                    if [ "$COMMAND" = "start" ]; then usage_start >&2; else usage_stop >&2; fi
                    die "Неизвестный аргумент: $1"
                    ;;
            esac
        done
        ;;
esac

export ASSUME_YES

if [ -z "$RUNTIME_HOME" ]; then
    if [ "$IS_ROOT" = "1" ]; then
        RUNTIME_HOME="/opt/unitman"
    elif [ -f "$ROOT_DIR/config.json" ] || [ -d "$ROOT_DIR/.releases" ]; then
        RUNTIME_HOME="$ROOT_DIR"
    else
        [ -n "${HOME:-}" ] || die "Не задан HOME: укажите --home DIR"
        RUNTIME_HOME="${XDG_DATA_HOME:-$HOME/.local/share}/unitman"
    fi
fi
RUNTIME_HOME=${RUNTIME_HOME%/}
RELEASES_DIR="$RUNTIME_HOME/.releases"
BACKUP_DIR="$RUNTIME_HOME/backups"
STATE_FILE="$RELEASES_DIR/runner-state.env"
BIN="$RUNTIME_HOME/unitman-runner"
PREV_BIN="$BACKUP_DIR/unitman-runner.prev"

compose_runner() {
    ( cd "$RUNTIME_HOME" && docker compose -f compose.runner.yaml "$@" )
}

runner_in_home() {
    ( cd "$RUNTIME_HOME" && UNITMAN_HOME="$RUNTIME_HOME" "$BIN" "$@" )
}

restart_runner() {
    if [ "$NO_RESTART" = "1" ]; then
        log "Перезапуск пропущен (--no-restart)"
        return 0
    fi
    if [ "$IS_ROOT" = "1" ] && [ -f /etc/systemd/system/unitman-runner.service ] \
        && command -v systemctl >/dev/null 2>&1; then
        systemctl restart unitman-runner
        sleep 3
        if ! systemctl is-active --quiet unitman-runner; then
            log "ВНИМАНИЕ: unitman-runner не активен. Последние строки лога:"
            tail -n 30 "$RUNTIME_HOME/runner.log" 2>/dev/null || true
            die "Раннер не запустился. Откат: $0 update --rollback --home $RUNTIME_HOME"
        fi
        log "unitman-runner активен ($(systemctl show -p ActiveEnterTimestamp --value unitman-runner))"
    elif [ -x "$BIN" ]; then
        log "systemd-юнит не установлен: перезапускаю раннер в фоне"
        runner_in_home stop >/dev/null 2>&1 || true
        if ! runner_in_home start; then
            log "ВНИМАНИЕ: не удалось запустить раннер. Последние строки лога:"
            tail -n 30 "$RUNTIME_HOME/runner.log" 2>/dev/null || true
            die "Раннер не запустился. Откат: $0 update --rollback --home $RUNTIME_HOME"
        fi
    else
        log "systemd-юнит не установлен и бинарь не найден: перезапустите раннер вручную"
    fi
}

current_version() {
    if [ -x "$BIN" ]; then
        "$BIN" version 2>/dev/null || printf 'unknown\n'
    else
        printf 'none\n'
    fi
}

copy_release_runner_files() {
    dir=$1

    if [ -d "$dir/runner" ]; then
        mkdir -p "$RUNTIME_HOME/runner" "$RUNTIME_HOME/.docker/proxy"
        for file in "$dir"/runner/*; do
            [ -f "$file" ] || continue
            base=$(basename "$file")
            install -m 0644 "$file" "$RUNTIME_HOME/runner/$base"
            install -m 0644 "$file" "$RUNTIME_HOME/.docker/proxy/$base"
        done
    fi

    if [ -f "$dir/compose.runner.yaml" ]; then
        install -m 0644 "$dir/compose.runner.yaml" "$RUNTIME_HOME/compose.runner.yaml"
    fi
    if [ -f "$dir/unitman-runner.service" ]; then
        install -m 0644 "$dir/unitman-runner.service" "$RUNTIME_HOME/unitman-runner.service"
    fi

    if [ -d "$dir/lib" ]; then
        mkdir -p "$RUNTIME_HOME/lib"
        for file in "$dir"/lib/*; do
            [ -f "$file" ] || continue
            install -m 0755 "$file" "$RUNTIME_HOME/lib/$(basename "$file")"
        done
    fi

    if [ -f "$dir/unitman-runner.sh" ]; then
        install -m 0755 "$dir/unitman-runner.sh" "$RUNTIME_HOME/unitman-runner.sh"
    fi
}

run_install() {
    need docker
    docker compose version >/dev/null 2>&1 || die "Нужен docker compose v2"

    if ! docker info --format '{{json .Runtimes}}' | grep -q 'sysbox-runc'; then
        die "Не найден docker runtime sysbox-runc. Установите sysbox и повторите."
    fi

    ghcr_login

    ensure_shared_network

    # Уже установленный раннер с версией обновляем без повторного init.
    if [ -x "$BIN" ] && [ -f "$RUNTIME_HOME/config.json" ] && [ -z "$OFFLINE" ]; then
        [ -n "$TARGET" ] || die "Раннер уже установлен: используйте ./unitman-runner.sh update <версия>, ./unitman-runner.sh start или ./unitman-runner.sh stop"
        log "Раннер уже установлен: передаю управление ./unitman-runner.sh update"
        run_update
        return 0
    fi

    [ -n "$BACKEND_HOST" ] || { usage_install >&2; die "Укажите backend-host"; }

    PREFIX=${PREFIX_OVERRIDE:-${UNITMAN_IMAGE_PREFIX:-}}
    [ -n "$PREFIX" ] || PREFIX="$DEFAULT_REGISTRY"
    REPO=$(release_repo "$PREFIX" "${UNITMAN_RELEASE_REPO:-}")
    [ -n "$TARGET" ] || TARGET="$DEFAULT_VERSION"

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
        pull_release "$REPO" "$TARGET" "$BUNDLE"
        verify_release "$BUNDLE"
    fi

    RESOLVED=$(json_get "$BUNDLE/release.json" version)
    : "${RESOLVED:=$TARGET}"
    DEST="$RELEASES_DIR/$RESOLVED"
    rm -rf "$DEST"
    mv "$BUNDLE" "$DEST"

    [ -f "$DEST/unitman-runner" ] || die "В релизе нет бинаря unitman-runner"

    install -d "$RUNTIME_HOME"
    install -m 0755 "$DEST/unitman-runner" "$RUNTIME_HOME/unitman-runner"

    copy_release_runner_files "$DEST"

    if [ ! -f "$RUNTIME_HOME/config.json" ]; then
        log "Регистрирую раннер на $BACKEND_HOST"
        runner_in_home init "$BACKEND_HOST"
    else
        log "config.json уже есть: регистрация, runnerId и секрет сохраняются."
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
        runner_in_home start
    fi

    compose_runner up -d

    log "Готово: $("$RUNTIME_HOME/unitman-runner" version 2>/dev/null || printf '%s' "$RESOLVED")"
    log "Дальше: в админке задайте публичный адрес раннера (publicAddress) на порт 8087."
    log "Проверка: curl -fsS http://127.0.0.1:8087/__unitman/health"
    log "Обновление: $RUNTIME_HOME/unitman-runner.sh update <версия>"
}

run_update() {
    need docker

    if ! mkdir -p "$RELEASES_DIR" "$BACKUP_DIR" 2>/dev/null; then
        die "Нет прав на запись в $RUNTIME_HOME. Укажите --home <доступный каталог> или запустите через sudo."
    fi

    ghcr_login

    ensure_shared_network

    # ----------------------------------------------------------------------
    # Откат
    # ----------------------------------------------------------------------

    if [ "$MODE" = "rollback" ]; then
        [ -f "$STATE_FILE" ] || die "Нет $STATE_FILE: откатывать нечего"

        state_get() {
            awk -v k="$1" 'BEGIN{FS="="} $1==k {sub(/^[^=]*=/,""); print; exit}' "$STATE_FILE"
        }

        PREV_VERSION=$(state_get PREVIOUS_VERSION)
        PREV_FILE=$(state_get PREVIOUS_BIN)
        PREV_FILE=${PREV_FILE:-$PREV_BIN}

        [ -f "$PREV_FILE" ] || die "Нет предыдущего бинаря $PREV_FILE"
        confirm "Вернуть раннер на ${PREV_VERSION:-предыдущую версию}?"

        install -m 0755 "$PREV_FILE" "$BIN.tmp"
        mv "$BIN.tmp" "$BIN"
        restart_runner

        log "Откат завершён: $(current_version)"
        log "Регистрация и config.json не менялись."
        return 0
    fi

    # ----------------------------------------------------------------------
    # Обновление
    # ----------------------------------------------------------------------

    PREFIX=${PREFIX_OVERRIDE:-${UNITMAN_IMAGE_PREFIX:-}}
    [ -n "$PREFIX" ] || PREFIX="$DEFAULT_REGISTRY"
    REPO=$(release_repo "$PREFIX" "${REPO_OVERRIDE:-${UNITMAN_RELEASE_REPO:-}}")
    [ -n "$TARGET" ] || { usage_update >&2; die "Укажите версию или --channel stable"; }

    PULL_DIR="$RELEASES_DIR/.pull-$$"
    pull_release "$REPO" "$TARGET" "$PULL_DIR"
    verify_release "$PULL_DIR"

    RESOLVED=$(json_get "$PULL_DIR/release.json" version)
    : "${RESOLVED:=$TARGET}"
    DEST="$RELEASES_DIR/$RESOLVED"
    rm -rf "$DEST"
    mv "$PULL_DIR" "$DEST"

    [ -f "$DEST/unitman-runner" ] || die "В релизе нет бинаря unitman-runner"
    chmod 0755 "$DEST/unitman-runner"

    NEW_VERSION=$("$DEST/unitman-runner" version 2>/dev/null || printf '%s' "$RESOLVED")
    OLD_VERSION=$(current_version)

    if [ "$NEW_VERSION" = "$OLD_VERSION" ]; then
        log "Раннер уже на версии $OLD_VERSION"
        return 0
    fi

    confirm "Обновить раннер с $OLD_VERSION до $NEW_VERSION?"

    mkdir -p "$BACKUP_DIR"
    if [ -x "$BIN" ]; then
        cp "$BIN" "$PREV_BIN"
        chmod 0755 "$PREV_BIN"
    fi
    if [ -f "$RUNTIME_HOME/config.json" ]; then
        cp "$RUNTIME_HOME/config.json" "$BACKUP_DIR/config-$(date -u +%Y%m%dT%H%M%SZ).json"
        chmod 600 "$BACKUP_DIR"/config-*.json 2>/dev/null || true
    fi

    install -m 0755 "$DEST/unitman-runner" "$BIN.tmp"
    mv "$BIN.tmp" "$BIN"

    copy_release_runner_files "$DEST"

    if [ "$IS_ROOT" = "1" ] && [ -f "$DEST/unitman-runner.service" ] && [ -d /etc/systemd/system ]; then
        install -m 0644 "$DEST/unitman-runner.service" /etc/systemd/system/unitman-runner.service
        systemctl daemon-reload
    fi

    cat > "$STATE_FILE" <<EOF
PREVIOUS_VERSION=$OLD_VERSION
PREVIOUS_BIN=$PREV_BIN
TARGET_VERSION=$NEW_VERSION
UPDATED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

    restart_runner

    log "Готово: $NEW_VERSION (было $OLD_VERSION)"
    log "  Бинарь: $BIN"
    log "  Откат:  $0 update --rollback"
}

run_start() {
    need docker
    docker compose version >/dev/null 2>&1 || die "Нужен docker compose v2"

    if [ "$IS_ROOT" = "1" ] && [ -f /etc/systemd/system/unitman-runner.service ] \
        && command -v systemctl >/dev/null 2>&1; then
        systemctl start unitman-runner
        log "unitman-runner запущен через systemd"
    else
        [ -x "$BIN" ] || die "Раннер не установлен в $RUNTIME_HOME"
        runner_in_home start
    fi

    compose_runner up -d
    log "Готово: раннер и nginx-прокси запущены (config.json не изменялся)."
}

run_stop() {
    need docker
    docker compose version >/dev/null 2>&1 || die "Нужен docker compose v2"

    if [ "$IS_ROOT" = "1" ] && [ -f /etc/systemd/system/unitman-runner.service ] \
        && command -v systemctl >/dev/null 2>&1; then
        systemctl stop unitman-runner
        log "unitman-runner остановлен через systemd"
    else
        [ -x "$BIN" ] || die "Раннер не установлен в $RUNTIME_HOME"
        runner_in_home stop
    fi

    compose_runner stop
    log "Готово: раннер и nginx-прокси остановлены (config.json не изменялся)."
}

case "$COMMAND" in
    install) run_install ;;
    update) run_update ;;
    start) run_start ;;
    stop) run_stop ;;
esac
