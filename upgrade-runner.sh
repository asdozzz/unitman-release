#!/bin/sh
# Обновление раннера на сервере 2 по версии.
#
#   ./upgrade-runner.sh v1.2.4
#   ./upgrade-runner.sh --channel stable
#   ./upgrade-runner.sh --rollback
#
# Бинарь скачивается из OCI-образа <prefix>/unitman-release:<версия> (тот же
# GHCR, что и образы приложения), сверяется по checksums.txt и заменяется
# атомарно. config.json с регистрацией и секретами не трогается.
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$ROOT_DIR"

RUNTIME_HOME="${UNITMAN_HOME:-}"
RELEASES_DIR=""
BACKUP_DIR=""
STATE_FILE=""
BIN=""
PREV_BIN=""

TARGET=""
PREFIX=""
REPO_OVERRIDE=""
MODE="upgrade"
NO_RESTART=0
ASSUME_YES=0

. "$ROOT_DIR/lib/release.sh"

if [ "$(id -u)" -eq 0 ]; then
    IS_ROOT=1
else
    IS_ROOT=0
fi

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
RELEASES_DIR="$RUNTIME_HOME/.releases"
BACKUP_DIR="$RUNTIME_HOME/backups"
STATE_FILE="$RELEASES_DIR/runner-state.env"
BIN="$RUNTIME_HOME/unitman-runner"
PREV_BIN="$BACKUP_DIR/unitman-runner.prev"

usage() {
    cat <<'EOF'
Использование: ./upgrade-runner.sh [ОПЦИИ] [VERSION|CHANNEL]

  --version VERSION    версия релиза, например v1.2.4
  --channel CHANNEL    взять версию из указателя, например stable
  --rollback           вернуть предыдущий бинарь
  --registry PREFIX    префикс реестра, например ghcr.io/owner
  --release-repo REPO  репозиторий релиза, по умолчанию <prefix>/unitman-release
  --home DIR           каталог установки, по умолчанию /opt/unitman под root
                       или $HOME/.local/share/unitman под обычным пользователем
  --no-restart         не перезапускать systemd-юнит
  --yes, -y            без подтверждений
  -h, --help           эта справка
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
        --registry)
            [ "$#" -ge 2 ] || die "--registry требует значение"
            PREFIX="$2"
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
            RELEASES_DIR="$RUNTIME_HOME/.releases"
            BACKUP_DIR="$RUNTIME_HOME/backups"
            STATE_FILE="$RELEASES_DIR/runner-state.env"
            BIN="$RUNTIME_HOME/unitman-runner"
            PREV_BIN="$BACKUP_DIR/unitman-runner.prev"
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

RUNTIME_HOME=${RUNTIME_HOME%/}
if ! mkdir -p "$RELEASES_DIR" "$BACKUP_DIR" 2>/dev/null; then
    die "Нет прав на запись в $RUNTIME_HOME. Укажите --home <доступный каталог> или запустите через sudo."
fi

ghcr_login

ensure_shared_network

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
            die "Раннер не запустился. Откат: $0 --rollback --home $RUNTIME_HOME"
        fi
        log "unitman-runner активен ($(systemctl show -p ActiveEnterTimestamp --value unitman-runner))"
    elif [ -x "$BIN" ]; then
        log "systemd-юнит не установлен: перезапускаю раннер в фоне"
        ( cd "$RUNTIME_HOME" && "$BIN" stop >/dev/null 2>&1 || true )
        if ! ( cd "$RUNTIME_HOME" && "$BIN" start ); then
            log "ВНИМАНИЕ: не удалось запустить раннер. Последние строки лога:"
            tail -n 30 "$RUNTIME_HOME/runner.log" 2>/dev/null || true
            die "Раннер не запустился. Откат: $0 --rollback --home $RUNTIME_HOME"
        fi
    else
        log "systemctl не найден: перезапустите раннер вручную"
    fi
}

current_version() {
    if [ -x "$BIN" ]; then
        "$BIN" version 2>/dev/null || printf 'unknown\n'
    else
        printf 'none\n'
    fi
}

# --------------------------------------------------------------------------
# Откат
# --------------------------------------------------------------------------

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
    exit 0
fi

# --------------------------------------------------------------------------
# Обновление
# --------------------------------------------------------------------------

PREFIX=${PREFIX:-${UNITMAN_IMAGE_PREFIX:-}}
[ -n "$PREFIX" ] || die "Укажите --registry ghcr.io/owner или UNITMAN_IMAGE_PREFIX"
REPO=$(release_repo "$PREFIX" "${REPO_OVERRIDE:-${UNITMAN_RELEASE_REPO:-}}")
[ -n "$TARGET" ] || { usage >&2; die "Укажите версию или --channel stable"; }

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
    exit 0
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

for file in compose.runner.yaml unitman-runner.service; do
    [ -f "$DEST/$file" ] && install -m 0644 "$DEST/$file" "$RUNTIME_HOME/$file"
done
if [ -d "$DEST/runner" ]; then
    mkdir -p "$RUNTIME_HOME/runner" "$RUNTIME_HOME/.docker/proxy"
    for file in "$DEST"/runner/*; do
        [ -f "$file" ] || continue
        base=$(basename "$file")
        install -m 0644 "$file" "$RUNTIME_HOME/runner/$base"
        install -m 0644 "$file" "$RUNTIME_HOME/.docker/proxy/$base"
    done
fi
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
log "  Откат:  $0 --rollback"
