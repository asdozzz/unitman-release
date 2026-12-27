#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT HUP INT TERM

# shellcheck disable=SC1091
. "$root/lib/release.sh"

default_home=$(resolve_runner_home "/srv/runner-install" "")
[ "$default_home" = "/srv/runner-install" ] || {
    printf '%s\n' "каталог по умолчанию должен совпадать с каталогом установщика: $default_home" >&2
    exit 1
}

override_home=$(resolve_runner_home "/srv/runner-install" "/srv/custom")
[ "$override_home" = "/srv/custom" ] || {
    printf '%s\n' "явный --home/UNITMAN_HOME должен переопределять каталог: $override_home" >&2
    exit 1
}

cat > "$work/unitman-runner.service" <<'EOF'
[Service]
WorkingDirectory=/opt/unitman
Environment=UNITMAN_HOME=/opt/unitman
ExecStart=/opt/unitman/unitman-runner start --foreground
EOF

install_runner_service "$work/unitman-runner.service" "$work/installed.service" "/srv/unitman data"

content=$(cat "$work/installed.service")
case "$content" in
    *"/opt/unitman"*)
        printf '%s\n' "в установленном unit остался /opt/unitman:" >&2
        printf '%s\n' "$content" >&2
        exit 1
        ;;
esac

for expected in \
    'WorkingDirectory=/srv/unitman data' \
    'Environment=UNITMAN_HOME=/srv/unitman data' \
    'ExecStart=/srv/unitman data/unitman-runner start --foreground'
do
    printf '%s\n' "$content" | grep -Fq -- "$expected" || {
        printf '%s\n' "в unit нет строки: $expected" >&2
        printf '%s\n' "$content" >&2
        exit 1
    }
done

perm=$(stat -c '%a' "$work/installed.service")
[ "$perm" = "644" ] || {
    printf '%s\n' "ожидались права 644, получено $perm" >&2
    exit 1
}

# Скрипт по умолчанию использует свой каталог и игнорирует старый
# ~/.local/share/unitman, даже если там лежат config.json и бинарь.
installer_dir="$work/installer"
fake_home="$work/home"
fakebin="$work/bin"
mkdir -p "$installer_dir/lib" "$fake_home/.local/share/unitman" "$fakebin"
cp "$root/unitman-runner.sh" "$installer_dir/unitman-runner.sh"
cp "$root/lib/release.sh" "$installer_dir/lib/release.sh"
chmod +x "$installer_dir/unitman-runner.sh"
printf '{}\n' > "$fake_home/.local/share/unitman/config.json"
printf '#!/bin/sh\n' > "$fake_home/.local/share/unitman/unitman-runner"
chmod +x "$fake_home/.local/share/unitman/unitman-runner"
cat > "$fakebin/docker" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "compose" ] && [ "${2:-}" = "version" ]; then
    printf 'Docker Compose version v2.0.0-test\n'
fi
exit 0
EOF
chmod +x "$fakebin/docker"

if output=$(HOME="$fake_home" PATH="$fakebin:$PATH" sh "$installer_dir/unitman-runner.sh" start 2>&1); then
    printf '%s\n' "start без установленного раннера должен завершиться ошибкой" >&2
    exit 1
fi
printf '%s\n' "$output" | grep -Fq "Раннер не установлен в $installer_dir" || {
    printf '%s\n' "скрипт должен использовать каталог установщика, получено:" >&2
    printf '%s\n' "$output" >&2
    exit 1
}
if printf '%s\n' "$output" | grep -Fq "$fake_home/.local/share/unitman"; then
    printf '%s\n' "скрипт не должен использовать старый ~/.local/share/unitman:" >&2
    printf '%s\n' "$output" >&2
    exit 1
fi

if output=$(HOME="$fake_home" PATH="$fakebin:$PATH" sh "$installer_dir/unitman-runner.sh" start --home "$work/custom" 2>&1); then
    printf '%s\n' "start с --home без установленного раннера должен завершиться ошибкой" >&2
    exit 1
fi
printf '%s\n' "$output" | grep -Fq "Раннер не установлен в $work/custom" || {
    printf '%s\n' "явный --home должен переопределять каталог, получено:" >&2
    printf '%s\n' "$output" >&2
    exit 1
}

printf '%s\n' "unitman runner home tests: PASS"
