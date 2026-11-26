# Unitman release

Приватный репозиторий релизов: workflow сборки, шаблоны compose, скрипты
установки и клиентская документация. Исходников здесь нет.

## Как выпустить релиз

1. Actions → workflow `release` → `Run workflow`.
2. Указать `version` в формате `v1.2.3` и `ref` (ветка или тег исходников,
   по умолчанию `master`).
3. Дождаться зелёного workflow: соберутся образы `ghcr.io/<owner>/unitman/*`
   и GitHub Release с ассетами.
4. Скачать ассеты из GitHub Release.
5. Установить на два сервера (см. ниже).
6. Выдать клиенту доступ к этому репозиторию, pull-токен GHCR и ассеты.

## Состав релиза

| Файл | Назначение |
| --- | --- |
| `compose.backend.yaml` | Сервер 1: бэкенд и фронт |
| `compose.runner.yaml` | Сервер 2: nginx-прокси раннера |
| `.env.example` | Шаблон окружения |
| `install.sh` | Установка сервера 1 |
| `install-runner.sh` | Установка сервера 2 |
| `unitman-runner.service` | systemd-юнит раннера |
| `config/` | Конфиги registry и Centrifugo |
| `runner/` | nginx-конфиг и заглушка прокси |
| `unitman-runner_*_linux_amd64.tar.gz` | Бинарь раннера |
| `unitman-release_*.tar.gz` | Все манифесты одним архивом |
| `checksums.txt` | Контрольные суммы |

## Сервер 1: бэкенд и фронт

Требования: Docker с compose v2, 4+ ГБ RAM, домен для фронта.

```sh
tar -xzf unitman-release_v1.2.3.tar.gz
cd unitman-release_v1.2.3
cp .env.example .env
# заполните домены: UNITMAN_REGISTRY_PUBLIC_ADDRESS, VITE_API_HOST, VITE_CENTRIFUGE_HOST
# и CORS_ALLOW_ORIGIN под домен фронта, если API открыт напрямую.
export GHCR_USER=<github-user>
export GHCR_TOKEN=<token с read:packages>
sh install.sh
```

`install.sh` сгенерирует секреты (если `.env` не заполнен), создаст JWT-ключи
в `secrets/jwt`, скачает образы, применит миграции, поднимет сервисы и
скопирует образы `unit` и `ide` в локальный реестр для раннера.

Проверка:

```sh
docker compose --env-file .env -f compose.backend.yaml ps
curl -fsS http://127.0.0.1:8082/api/health || true
```

## Сервер 2: раннер

Требования: Docker, установленный `sysbox-runc`, доступ к API, Temporal и
реестру сервера 1.

```sh
tar -xzf unitman-release_v1.2.3.tar.gz
cd unitman-release_v1.2.3
tar -xzf unitman-runner_v1.2.3_linux_amd64.tar.gz
export GHCR_USER=<github-user>
export GHCR_TOKEN=<token с read:packages>
sh install-runner.sh <backend-host>
```

Скрипт проверит sysbox, зарегистрирует раннер (`unitman-runner init`),
установит systemd-юнит и поднимет nginx-прокси на `8087`.

После установки в админке задайте публичный адрес раннера (`publicAddress`),
например `https://runner.example.com`, указывающий на порт `8087`.

Проверка:

```sh
curl -fsS http://127.0.0.1:8087/__unitman/health
systemctl status unitman-runner
```

## Обновление

1. Скачать новый GitHub Release.
2. Сервер 1: заменить образы и применить миграции:
   ```sh
   docker compose --env-file .env -f compose.backend.yaml pull
   docker compose --env-file .env -f compose.backend.yaml run --rm migrate
   docker compose --env-file .env -f compose.backend.yaml up -d
   ```
3. Сервер 2: заменить бинарь и перезапустить:
   ```sh
   install -m 0755 unitman-runner /opt/unitman/unitman-runner
   systemctl restart unitman-runner
   docker compose -f compose.runner.yaml up -d
   ```
4. Проверить health и один тестовый юнит.

Откат: вернуть предыдущий тег образов и бинаря, перезапустить; миграции
откатываются только из резервной копии БД.

## Ограничения MVP

- Только `linux/amd64`.
- Образы тегируются версией, без digest и подписи; теги не перезаписываются.
- Edge-сервисы не публикуются.
- `upgrade.sh` и `uninstall.sh` отсутствуют: обновление командами выше.
