#!/bin/sh
# Общие функции доставки релиза.
#
# Релиз публикуется как OCI-образ ghcr.io/<owner>/unitman-release:<tag>, внутри
# которого в /release лежат compose-файлы, скрипты, release.json, checksums.txt
# и бинарь раннера. Клиент уже авторизован в GHCR для образов, поэтому
# отдельный архив и отдельный токен не нужны: docker pull/create/cp.
#
# Файл подключается через `. ./lib/release.sh` и не выполняется сам по себе.

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

log() {
    printf '%s\n' "$*"
}

need() {
    command -v "$1" >/dev/null 2>&1 || die "Не найдено: $1"
}

# confirm "<вопрос>" — спрашивает подтверждение, если не задан --yes.
confirm() {
    prompt=$1
    if [ "${ASSUME_YES:-0}" = "1" ]; then
        return 0
    fi
    if [ ! -t 0 ]; then
        die "$prompt (нет TTY: повторите с --yes)"
    fi
    printf '%s [y/N]: ' "$prompt"
    read -r answer || answer=""
    case "$answer" in
        y|Y|yes|YES) return 0 ;;
        *) die "Отменено" ;;
    esac
}

# env_get KEY — читает значение из $ENV_FILE без выполнения файла как shell.
# Снимает обрамляющие кавычки, чтобы BACKUP_POST_CMD="rclone copy" работал.
env_get() {
    key=$1
    [ -f "$ENV_FILE" ] || return 0
    awk -v k="$key" 'BEGIN{FS="="} $1==k {sub(/^[^=]*=/,""); print; exit}' "$ENV_FILE" \
        | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'\$//"
}

# ghcr_login — опциональный логин в GHCR с GHCR_USER/GHCR_TOKEN из окружения
# или $ENV_FILE. Для публичных образов ghcr.io/asdozzz не нужен; нужен только
# для приватного зеркала/собственного реестра (токен со scope read:packages).
# Пустые значения не ошибка — допускается заранее выполненный docker login.
ghcr_login() {
    ghcr_user=${GHCR_USER:-}
    ghcr_token=${GHCR_TOKEN:-}
    if { [ -z "$ghcr_user" ] || [ -z "$ghcr_token" ]; } \
        && [ -n "${ENV_FILE:-}" ] && [ -f "$ENV_FILE" ]; then
        [ -n "$ghcr_user" ] || ghcr_user=$(env_get GHCR_USER)
        [ -n "$ghcr_token" ] || ghcr_token=$(env_get GHCR_TOKEN)
    fi
    [ -n "$ghcr_user" ] && [ -n "$ghcr_token" ] || return 0
    need docker
    log "Логин в GHCR как $ghcr_user"
    printf '%s' "$ghcr_token" | docker login ghcr.io -u "$ghcr_user" --password-stdin >/dev/null \
        || die "Не удалось войти в ghcr.io как $ghcr_user (проверьте GHCR_USER/GHCR_TOKEN и scope read:packages)"
}

# port_in_use PORT — истина, если TCP-порт уже слушается на хосте.
port_in_use() {
    port=$1
    if command -v ss >/dev/null 2>&1; then
        [ -n "$(ss -H -ltn "sport = :${port}" 2>/dev/null)" ]
        return $?
    fi
    hex=$(printf '%04X' "$port")
    awk -v h="$hex" '
        FNR > 1 {
            split($2, a, ":")
            if ($4 == "0A" && toupper(a[2]) == h) { found = 1; exit }
        }
        END { exit(found ? 0 : 1) }
    ' /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

# own_project_ports [PROJECT] — host-порты, уже опубликованные запущенными
# контейнерами compose-проекта (по умолчанию unitman). При обновлении их не
# считаем конфликтом: compose пересоздаст свои контейнеры.
own_project_ports() {
    project=${1:-unitman}
    docker ps -q --filter "label=com.docker.compose.project=${project}" 2>/dev/null \
        | while IFS= read -r cid; do
            [ -n "$cid" ] || continue
            docker inspect --format '{{range $p, $conf := .NetworkSettings.Ports}}{{range $conf}}{{println .HostPort}}{{end}}{{end}}' "$cid" 2>/dev/null || true
        done \
        | sort -u
}

# check_required_ports — проверяет занятость всех host-портов backend из .env.
# Порты своих контейнеров проекта unitman не считаются конфликтом. При
# конфликте печатает конкретные переменные .env, которые нужно изменить.
check_required_ports() {
    own_ports=$(own_project_ports unitman)
    conflicts=""

    while IFS='|' read -r var service default_port; do
        [ -n "$var" ] || continue
        port=$(env_get "$var")
        [ -n "$port" ] || port=$default_port
        case "$port" in
            ''|*[!0-9]*)
                die "Некорректный порт в $ENV_FILE: ${var}=${port}"
                ;;
        esac
        if printf '%s\n' "$own_ports" | grep -qx "$port"; then
            continue
        fi
        if port_in_use "$port"; then
            conflicts="${conflicts}${var}|${port}|${service}
"
        fi
    done <<'PORTS'
UNITMAN_FRONT_PORT|front|80
UNITMAN_API_PORT|web (API)|8082
UNITMAN_CENTRIFUGO_PORT|centrifugo|8000
MINIO_PORT|minio (API)|9000
MINIO_CONSOLE_PORT|minio (консоль)|9001
UNITMAN_TEMPORAL_PUBLIC_PORT|temporal|7233
TEMPORAL_UI_PORT|temporal-ui|8088
UNITMAN_REGISTRY_PUBLIC_PORT|unitman-registry|5000
UNITMAN_CACHE_REGISTRY_PUBLIC_PORT|unitman-cache-registry|5001
UNITMAN_REGISTRY_UI_PUBLIC_PORT|unitman-registry-ui|5002
PORTS

    [ -n "$conflicts" ] || return 0

    {
        printf '%s\n' "Заняты порты, необходимые Unitman:"
        printf '%s\n' "$conflicts" | while IFS='|' read -r var port service; do
            [ -n "$var" ] || continue
            printf '  - %s: порт %s занят (%s)\n' "$var" "$port" "$service"
        done
        printf '\n%s\n' "Замените занятые порты в $ENV_FILE и повторите запуск:"
        printf '%s\n' "$conflicts" | while IFS='|' read -r var port service; do
            [ -n "$var" ] || continue
            printf '  %s=<свободный_порт>  # сейчас %s (%s)\n' "$var" "$port" "$service"
        done
        printf '\n%s\n' "После изменения портов перезапустите скрипт: вычисляемые URL и адреса реестров пересчитаются автоматически."
    } >&2
    die "Освободите порты или измените переменные в $ENV_FILE"
}

# sync_postgres_password SERVICE USER DB PASSWORD — приводит пароль роли
# PostgreSQL к значению из .env. Нужен при повторной установке поверх старого
# volume: база инициализирована прежним паролем, а .env уже содержит новый.
# Подключение идёт через локальный сокет контейнера (trust в официальном
# образе postgres). Ошибка не фатальна: если trust отключён, установка
# продолжит работать с прежним поведением.
sync_postgres_password() {
    service=$1
    pg_user=$2
    pg_db=$3
    pg_pass=$4
    [ -n "$service" ] && [ -n "$pg_user" ] && [ -n "$pg_db" ] && [ -n "$pg_pass" ] || return 0
    user_sql=$(printf '%s' "$pg_user" | sed 's/"/""/g')
    pass_sql=$(printf '%s' "$pg_pass" | sed "s/'/''/g")
    printf "ALTER ROLE \"%s\" WITH LOGIN PASSWORD '%s';\n" "$user_sql" "$pass_sql" \
        | docker compose --env-file "$ENV_FILE" -f "$ROOT_DIR/$COMPOSE_FILE" exec -T "$service" \
            psql -U "$pg_user" -d "$pg_db" -v ON_ERROR_STOP=1 >/dev/null 2>&1 || true
}

# ensure_shared_network — создаёт docker-сеть unitman_default, если её нет.
# Compose подключает её как external: true, поэтому не падает на уже
# существующей сети без compose-меток (например, созданной вручную).
ensure_shared_network() {
    if ! docker network inspect unitman_default >/dev/null 2>&1; then
        docker network create unitman_default >/dev/null \
            || die "Не удалось создать docker-сеть unitman_default"
    fi
}

# apply_public_address [ADDRESS] — строит публичные URL и адреса реестров из
# единого UNITMAN_PUBLIC_ADDRESS (IP или домен без схемы и порта). Порты
# берутся из UNITMAN_API_PORT, UNITMAN_CENTRIFUGO_PORT, MINIO_PORT и
# UNITMAN_*_REGISTRY_PUBLIC_PORT; кэш-реестр всегда на том же адресе, что backend.
apply_public_address() {
    address=${1:-${UNITMAN_PUBLIC_ADDRESS:-}}
    [ -n "$address" ] || address=$(env_get UNITMAN_PUBLIC_ADDRESS)
    [ -n "$address" ] || return 0
    case "$address" in
        *://*|*/*|*:*|*' '*)
            die "UNITMAN_PUBLIC_ADDRESS должен быть IP или доменом без схемы и порта: $address"
            ;;
    esac

    api_port=$(env_get UNITMAN_API_PORT)
    : "${api_port:=8082}"
    centrifugo_port=$(env_get UNITMAN_CENTRIFUGO_PORT)
    : "${centrifugo_port:=8000}"
    minio_port=$(env_get MINIO_PORT)
    : "${minio_port:=9000}"
    registry_port=$(env_get UNITMAN_REGISTRY_PUBLIC_PORT)
    : "${registry_port:=5000}"
    cache_registry_port=$(env_get UNITMAN_CACHE_REGISTRY_PUBLIC_PORT)
    : "${cache_registry_port:=5001}"

    # Для loopback-адреса (установка сервера и раннера на одном хосте)
    # контейнеры юнитов и workspace не могут использовать localhost: внутри
    # контейнера он указывает на него самого. Они подключены к сети
    # unitman_default, где реестры доступны по именам compose-сервисов на
    # внутреннем порту 5000 (опубликованные порты наружу не подходят).
    # Для внешнего раннера публичный адрес не loopback, и подставляется он сам.
    registry_address=$address
    cache_registry_address=$address
    case "$address" in
        localhost|127.0.0.1)
            registry_address=unitman-registry:5000
            cache_registry_address=unitman-cache-registry:5000
            ;;
    esac

    env_set UNITMAN_PUBLIC_ADDRESS "$address"
    env_set VITE_API_HOST "http://${address}:${api_port}/api"
    env_set VITE_CENTRIFUGE_HOST "ws://${address}:${centrifugo_port}/connection/websocket"
    env_set MINIO_PUBLIC_ENDPOINT "http://${address}:${minio_port}"
    env_set UNITMAN_REGISTRY_PUBLIC_ADDRESS "$registry_address"
    env_set UNITMAN_CACHE_REGISTRY_PUBLIC_ADDRESS "$cache_registry_address"

    registry_log=$registry_address
    case "$registry_log" in
        *:*) ;;
        *) registry_log="${registry_log}:${registry_port}" ;;
    esac
    cache_registry_log=$cache_registry_address
    case "$cache_registry_log" in
        *:*) ;;
        *) cache_registry_log="${cache_registry_log}:${cache_registry_port}" ;;
    esac

    log "Публичный адрес $address: API :$api_port, Centrifugo :$centrifugo_port, MinIO :$minio_port, реестры ${registry_log} и ${cache_registry_log}"
}

# resolve_runner_home ROOT_DIR EXPLICIT — каталог установки раннера.
# Без явного --home/UNITMAN_HOME это всегда каталог, где лежит установщик.
resolve_runner_home() {
    _resolve_runner_root=$1
    _resolve_runner_explicit=${2:-}
    if [ -n "$_resolve_runner_explicit" ]; then
        printf '%s\n' "$_resolve_runner_explicit"
    else
        printf '%s\n' "$_resolve_runner_root"
    fi
}

# install_runner_service SRC DST HOME — устанавливает systemd-юнит раннера,
# подставляя фактический каталог установки вместо /opt/unitman из шаблона.
install_runner_service() {
    _install_runner_src=$1
    _install_runner_dst=$2
    _install_runner_home=$3
    _install_runner_tmp="$_install_runner_dst.tmp.$$"
    awk -v home="$_install_runner_home" '
        {
            out = ""
            while ((i = index($0, "/opt/unitman")) > 0) {
                out = out substr($0, 1, i - 1) home
                $0 = substr($0, i + length("/opt/unitman"))
            }
            print out $0
        }
    ' "$_install_runner_src" > "$_install_runner_tmp"
    chmod 0644 "$_install_runner_tmp"
    mv "$_install_runner_tmp" "$_install_runner_dst"
}

# migrate_legacy_volume_to_local WORKDIR VOLUME TARGET IMAGE — копирует данные
# старого именованного Docker-тома в локальный каталог. Непустой каталог не
# перезаписывается; отсутствие старого тома не считается ошибкой.
migrate_legacy_volume_to_local() {
    _migrate_workdir=$1
    _migrate_volume=$2
    _migrate_target=$3
    _migrate_image=$4

    if [ -d "$_migrate_target" ] && [ -n "$(ls -A "$_migrate_target" 2>/dev/null || true)" ]; then
        return 0
    fi

    if ! ( cd "$_migrate_workdir" && docker volume inspect "$_migrate_volume" >/dev/null 2>&1 ); then
        return 0
    fi

    mkdir -p "$_migrate_target"

    _migrate_cid=$(cd "$_migrate_workdir" && docker create -v "$_migrate_volume:/from" "$_migrate_image" 2>/dev/null | tail -n 1 | tr -d '\r')
    [ -n "$_migrate_cid" ] || return 1

    if ! ( cd "$_migrate_workdir" && docker cp "$_migrate_cid:/from/." "$_migrate_target" ); then
        ( cd "$_migrate_workdir" && docker rm -f "$_migrate_cid" >/dev/null 2>&1 ) || true
        return 1
    fi

    ( cd "$_migrate_workdir" && docker rm -f "$_migrate_cid" >/dev/null 2>&1 ) || true
    return 0
}

# env_set KEY VALUE — атомарно заменяет или добавляет строку в $ENV_FILE.
env_set() {
    key=$1
    value=$2
    [ -f "$ENV_FILE" ] || : > "$ENV_FILE"
    tmp="$ENV_FILE.tmp.$$"
    awk -v k="$key" -v v="$value" '
        BEGIN { FS="="; done=0 }
        $1==k && !done { print k"="v; done=1; next }
        { print }
        END { if (!done) print k"="v }
    ' "$ENV_FILE" > "$tmp"
    mv "$tmp" "$ENV_FILE"
}

# vapid_keys_need_generation — истина, если пара VAPID задана не полностью.
vapid_keys_need_generation() {
    [ -z "$(env_get VAPID_PUBLIC_KEY)" ] || [ -z "$(env_get VAPID_PRIVATE_KEY)" ]
}

# vapid_keys_save <public> <private> — записывает пару и subject по умолчанию.
# Проверяет формат (base64url, ожидаемые длины) и ничего не печатает.
vapid_keys_save() {
    vapid_public_key=$1
    vapid_private_key=$2
    [ -n "$vapid_public_key" ] && [ -n "$vapid_private_key" ] || return 1
    case "$vapid_public_key" in
        *[!A-Za-z0-9_-]*) return 1 ;;
    esac
    case "$vapid_private_key" in
        *[!A-Za-z0-9_-]*) return 1 ;;
    esac
    [ "${#vapid_public_key}" -ge 80 ] && [ "${#vapid_public_key}" -le 90 ] || return 1
    [ "${#vapid_private_key}" -ge 40 ] && [ "${#vapid_private_key}" -le 50 ] || return 1

    env_set VAPID_PUBLIC_KEY "$vapid_public_key"
    env_set VAPID_PRIVATE_KEY "$vapid_private_key"
    if [ -z "$(env_get VAPID_SUBJECT)" ]; then
        env_set VAPID_SUBJECT "mailto:admin@example.com"
    fi
    # env_set заменяет файл; возвращаем обязательный для .env режим.
    chmod 600 "$ENV_FILE"
    return 0
}

# json_get FILE dotted.path — значение из release.json. Использует jq, если он
# есть, иначе вытаскивает известные поля регуляркой.
json_get() {
    file=$1
    path=$2
    [ -f "$file" ] || return 1

    if command -v jq >/dev/null 2>&1; then
        jq -r ".$path | if . == null then empty else . end" "$file"
        return 0
    fi

    case "$path" in
        version)
            sed -n 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$file" | head -n1
            ;;
        migrations.present)
            grep -o '"present"[[:space:]]*:[[:space:]]*[a-zA-Z]*' "$file" \
                | head -n1 | sed 's/.*:[[:space:]]*//'
            ;;
        components.backend.tag)
            sed -n 's/.*"tag"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$file" | head -n1
            ;;
        minRunnerVersion)
            sed -n 's/.*"minRunnerVersion"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$file" | head -n1
            ;;
        *)
            return 1
            ;;
    esac
}

# release_repo <image-prefix> [explicit-repo]
release_repo() {
    prefix=$1
    explicit=${2:-}
    if [ -n "$explicit" ]; then
        printf '%s' "$explicit"
    else
        printf '%s/unitman-release' "$prefix"
    fi
}

# pull_release <repo> <tag> <dest-dir>
# Кладёт содержимое /release из образа в dest-dir.
pull_release() {
    repo=$1
    tag=$2
    dest=$3
    tmp="${dest}.tmp.$$"

    rm -rf "$tmp"
    mkdir -p "$tmp"

    log "Скачиваю релиз $repo:$tag"
    docker pull "$repo:$tag" >/dev/null || die "Не удалось скачать $repo:$tag (проверьте docker login ghcr.io)"

    container=$(docker create "$repo:$tag") || die "docker create $repo:$tag"
    if ! docker cp "$container:/release/." "$tmp/"; then
        docker rm -f "$container" >/dev/null 2>&1 || true
        die "В образе $repo:$tag нет каталога /release"
    fi
    docker rm -f "$container" >/dev/null 2>&1 || true

    rm -rf "$dest"
    mv "$tmp" "$dest"
}

# verify_release <dir> — проверяет sha256 файлов, перечисленных в checksums.txt.
# Архивные артефакты GitHub Release в наборе отсутствуют, поэтому
# --ignore-missing обязателен.
verify_release() {
    dir=$1
    [ -f "$dir/checksums.txt" ] || die "В релизе нет checksums.txt"
    ( cd "$dir" && sha256sum -c --ignore-missing --quiet checksums.txt ) \
        || die "Контрольные суммы релиза не совпали"
}
