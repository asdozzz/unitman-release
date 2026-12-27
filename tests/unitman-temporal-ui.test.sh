#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
compose="$root/compose.backend.yaml"

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

block=$(awk '
    /^  temporal-ui:/ { inside = 1; print; next }
    inside && /^  [A-Za-z0-9_-]+:/ { exit }
    inside { print }
' "$compose")

[ -n "$block" ] || fail "в compose.backend.yaml нет сервиса temporal-ui"
printf '%s\n' "$block" | grep -Fq 'image: temporalio/ui:2.58.1' \
    || fail "temporal-ui должен использовать образ temporalio/ui:2.58.1 (CSP совместим с Chrome 159)"

if printf '%s\n' "$block" | grep -Eq '^[[:space:]]+profiles:'; then
    fail "temporal-ui не должен быть скрыт за profiles: контейнер обязан запускаться штатным compose up"
fi

printf '%s\n' "$block" | grep -Fq 'TEMPORAL_ADDRESS: temporal:7233' \
    || fail "temporal-ui должен ходить в temporal:7233"
printf '%s\n' "$block" | grep -Fq 'TEMPORAL_UI_PORT' \
    || fail "temporal-ui должен публиковать настраиваемый порт TEMPORAL_UI_PORT"

printf '%s\n' "unitman temporal ui tests: PASS"
