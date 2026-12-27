#!/bin/sh
# registry-gc.sh - ручная чистка локальных реестров (unitman-cache-registry и
# unitman-registry).
#
# READ-ONLY по умолчанию. Любая мутация выполняется только с --apply.
# Автоматических вызовов нет: ни unitman.sh, ни unitman-runner.sh этот скрипт не
# запускают. Это аварийное средство оператора на случай переполнения диска, а
# также единственный способ освободить место после удаления тегов через UI
# (unitman-registry-ui): DELETE через registry v2 лишь снимает ссылки.
#
# Важно: удаление тегов через API лишь снимает ссылки. Место на диске
# освобождает только `registry garbage-collect`, который нельзя запускать на
# работающем реестре. Поэтому --apply останавливает выбранные реестры на время
# GC: это кратковременный downtime, о котором скрипт предупреждает.
#
# Usage:
#   scripts/registry-gc.sh                            # план для кэш-реестра
#   scripts/registry-gc.sh --registry proxy           # план для прокси-реестра
#   scripts/registry-gc.sh --registry both            # план для обоих
#   scripts/registry-gc.sh --days 3                   # план с другим порогом
#   scripts/registry-gc.sh --registry both --apply    # удалить и выполнить GC
#   scripts/registry-gc.sh --apply --yes              # без интерактивного вопроса
#
# Options:
#   --registry T    cache (по умолчанию), proxy или both
#   --days N        удалять теги старше N суток (по умолчанию 7)
#   --keep-tags L   список тегов через запятую, которые не удаляются (main);
#                   пустое значение '' отключает keep-логику
#   --dry-run       только показать план (поведение по умолчанию)
#   --apply         выполнить удаление и garbage-collect
#   --yes, -y       не спрашивать подтверждение (только вместе с --apply)
#   -h, --help      эта справка
#
# Environment:
#   COMPOSE_FILE    compose-файл (по умолчанию <repo>/compose.backend.yaml)
#   ENV_FILE        env-файл (по умолчанию <repo>/.env)
#   UNITMAN_CACHE_REGISTRY_PUBLIC_PORT  loopback-порт кэш-реестра (5001)
#   UNITMAN_REGISTRY_PUBLIC_PORT        loopback-порт прокси-реестра (5000)
#
# Скрипт не печатает значения переменных окружения и не читает .env напрямую:
# compose делает это сам.

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)

COMPOSE_FILE=${COMPOSE_FILE:-$REPO_ROOT/compose.backend.yaml}
ENV_FILE=${ENV_FILE:-$REPO_ROOT/.env}
DATA_ROOT=/var/lib/registry/docker/registry/v2/repositories

TARGETS=cache
DAYS=7
KEEP_TAGS=main
APPLY=0
ASSUME_YES=0

log() { printf '%s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
registry-gc.sh - ручная чистка локальных реестров (кэш сборки и прокси).

READ-ONLY по умолчанию; мутации только с --apply. Скрипт останавливает
выбранные реестры на время garbage-collect, поэтому --apply сопровождается
кратковременным downtime. Удаление необратимо.

Usage:
  scripts/registry-gc.sh                            # план для кэш-реестра
  scripts/registry-gc.sh --registry proxy           # план для прокси-реестра
  scripts/registry-gc.sh --registry both            # план для обоих
  scripts/registry-gc.sh --days 3                   # план с другим порогом
  scripts/registry-gc.sh --registry both --apply    # удалить и выполнить GC
  scripts/registry-gc.sh --apply --yes              # без интерактивного вопроса

Options:
  --registry T    cache (по умолчанию), proxy или both
  --days N        удалять теги старше N суток (по умолчанию 7)
  --keep-tags L   теги через запятую, которые не удаляются (main);
                  пустое значение '' отключает keep-логику
  --dry-run       только показать план (поведение по умолчанию)
  --apply         выполнить удаление и garbage-collect
  --yes, -y       не спрашивать подтверждение (только вместе с --apply)
  -h, --help      эта справка

Environment:
  COMPOSE_FILE    compose-файл (по умолчанию <repo>/compose.backend.yaml)
  ENV_FILE        env-файл (по умолчанию <repo>/.env)
  UNITMAN_CACHE_REGISTRY_PUBLIC_PORT  loopback-порт кэш-реестра (5001)
  UNITMAN_REGISTRY_PUBLIC_PORT        loopback-порт прокси-реестра (5000)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --registry)
            [ "$#" -ge 2 ] || die "--registry требует значение"
            TARGETS=$2
            shift 2
            ;;
        --days)
            [ "$#" -ge 2 ] || die "--days требует значение"
            DAYS=$2
            shift 2
            ;;
        --keep-tags)
            [ "$#" -ge 2 ] || die "--keep-tags требует значение"
            KEEP_TAGS=$2
            shift 2
            ;;
        --dry-run)
            APPLY=0
            shift
            ;;
        --apply)
            APPLY=1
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
        *)
            usage >&2
            die "неизвестный аргумент: $1"
            ;;
    esac
done

case "$TARGETS" in
    cache|proxy|both) ;;
    *) die "--registry должен быть cache, proxy или both: $TARGETS" ;;
esac

case "$DAYS" in
    ''|*[!0-9]*) die "--days должен быть целым числом, получено: $DAYS" ;;
esac
[ "$DAYS" -ge 1 ] || die "--days должен быть >= 1: вечная чистка запрещена"

need() {
    command -v "$1" >/dev/null 2>&1 || die "нужен $1"
}

need docker
need curl

[ -f "$COMPOSE_FILE" ] || die "нет compose-файла: $COMPOSE_FILE"
[ -f "$ENV_FILE" ] || die "нет env-файла: $ENV_FILE (сначала ./unitman.sh install)"

compose() {
    docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" "$@"
}

targets_list() {
    case "$TARGETS" in
        cache) printf 'cache\n' ;;
        proxy) printf 'proxy\n' ;;
        both) printf 'cache\nproxy\n' ;;
    esac
}

service_for() {
    case "$1" in
        cache) printf 'unitman-cache-registry\n' ;;
        proxy) printf 'unitman-registry\n' ;;
    esac
}

port_for() {
    case "$1" in
        cache) printf '%s\n' "${UNITMAN_CACHE_REGISTRY_PUBLIC_PORT:-5001}" ;;
        proxy) printf '%s\n' "${UNITMAN_REGISTRY_PUBLIC_PORT:-5000}" ;;
    esac
}

is_kept_tag() {
    tag=$1
    old_ifs=$IFS
    IFS=','
    for kept in $KEEP_TAGS; do
        if [ "$tag" = "$kept" ]; then
            IFS=$old_ifs
            return 0
        fi
    done
    IFS=$old_ifs
    return 1
}

# Теги репозитория. docker exec, а не API: _catalog не отдаёт теги, а листинг
# тегов API не сообщает возраст манифеста.
list_tags() {
    repo=$1
    docker exec "$CONTAINER_ID" \
        ls -1 "${DATA_ROOT}/${repo}/_manifests/tags" 2>/dev/null || true
}

list_repositories() {
    docker exec "$CONTAINER_ID" sh -c \
        "find ${DATA_ROOT} -type d -name _manifests" 2>/dev/null \
        | sed -e "s#^${DATA_ROOT}/##" -e 's#/_manifests$##' \
        | grep -v '^$' || true
}

now=$(date +%s)
cutoff=$((now - DAYS * 86400))

PLANNED=0
DELETED=0
FAILED=0
KEPT=0
AFFECTED=""

# service_for/port_for/REGISTRY_URL/CONTAINER_ID задаются основным циклом.
process_tags() {
    for repo in $(list_repositories); do
        for tag in $(list_tags "$repo"); do
            if is_kept_tag "$tag"; then
                KEPT=$((KEPT + 1))
                continue
            fi

            link="${DATA_ROOT}/${repo}/_manifests/tags/${tag}/current/link"
            mtime=$(docker exec "$CONTAINER_ID" stat -c %Y "$link" 2>/dev/null || true)
            if [ -z "$mtime" ]; then
                warn "пропуск ${repo}:${tag}: не удалось прочитать mtime"
                continue
            fi

            [ "$mtime" -ge "$cutoff" ] && continue

            digest=$(docker exec "$CONTAINER_ID" cat "$link" 2>/dev/null || true)
            case "$digest" in
                sha256:*) ;;
                *)
                    warn "пропуск ${repo}:${tag}: не удалось прочитать digest"
                    continue
                    ;;
            esac

            age_days=$(( (now - mtime) / 86400 ))
            PLANNED=$((PLANNED + 1))

            if [ "$APPLY" -eq 0 ]; then
                log "would delete ${repo}:${tag} (${digest}, ${age_days}d)"
                continue
            fi

            if curl -fsS -X DELETE "${REGISTRY_URL}/v2/${repo}/manifests/${digest}" >/dev/null; then
                log "deleted ${repo}:${tag} (${digest}, ${age_days}d)"
                DELETED=$((DELETED + 1))
            else
                warn "не удалось удалить ${repo}:${tag} (${digest})"
                FAILED=$((FAILED + 1))
            fi
        done
    done
}

log "Режим: $( [ "$APPLY" -eq 1 ] && printf 'APPLY (удаление + garbage-collect)' || printf 'DRY-RUN (ничего не меняется)' )"
log "Порог: ${DAYS} суток; keep-теги: ${KEEP_TAGS}"
log ""

for TARGET in $(targets_list); do
    SERVICE=$(service_for "$TARGET")
    PORT=$(port_for "$TARGET")
    case "$PORT" in
        ''|*[!0-9]*) die "порт для ${SERVICE} должен быть числом: $PORT" ;;
    esac
    REGISTRY_URL="http://127.0.0.1:${PORT}"

    CONTAINER_ID=$(compose ps -q "$SERVICE" 2>/dev/null | head -n 1 || true)
    [ -n "$CONTAINER_ID" ] || die "контейнер ${SERVICE} не запущен (compose ps -q пуст)"

    curl -fsS "${REGISTRY_URL}/v2/" >/dev/null 2>&1 \
        || die "реестр ${SERVICE} (${REGISTRY_URL}) не отвечает; проверьте порт и health контейнера"

    log "=== ${SERVICE} (${REGISTRY_URL}) ==="
    before=$DELETED
    process_tags
    if [ "$DELETED" -gt "$before" ]; then
        AFFECTED="${AFFECTED} ${TARGET}"
    fi
    log ""
done

log "Итого: к удалению ${PLANNED}, удалено ${DELETED}, ошибок ${FAILED}, сохранено keep-тегов ${KEPT}"

if [ "$APPLY" -eq 0 ]; then
    log "Это был dry-run. Повторите с --apply, чтобы удалить теги и освободить место."
    exit 0
fi

if [ -z "${AFFECTED# }" ]; then
    log "Удалять нечего: garbage-collect не требуется."
    exit 0
fi

log ""
warn "Следующий шаг остановит и запустит garbage-collect для:${AFFECTED}."
warn "Это кратковременный downtime выбранных реестров; удаление необратимо."
warn "Автоматической чистки нет: без этого шага место на диске не освободится."

if [ "$ASSUME_YES" -ne 1 ]; then
    printf 'Продолжить? [y/N] '
    answer=""
    if ! read -r answer </dev/tty 2>/dev/null; then
        die "нет интерактивного терминала: используйте --yes или откажитесь от --apply"
    fi
    case "$answer" in
        y|Y|yes|YES) ;;
        *) log "Отменено."; exit 0 ;;
    esac
fi

start_registry() {
    compose start "$1" >/dev/null 2>&1 || warn "не удалось запустить $1, проверьте вручную"
}

for TARGET in $AFFECTED; do
    SERVICE=$(service_for "$TARGET")

    log "Останавливаю ${SERVICE}..."
    compose stop "$SERVICE" >/dev/null
    trap "start_registry ${SERVICE}" EXIT INT TERM

    log "Запускаю garbage-collect для ${SERVICE}..."
    compose run --rm "$SERVICE" garbage-collect --delete-untagged=true \
        /etc/docker/registry/config.yml

    log "Запускаю ${SERVICE}..."
    compose start "$SERVICE" >/dev/null
    trap - EXIT INT TERM
done

log "Готово."
