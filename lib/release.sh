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
        jq -r ".$path // empty" "$file"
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
