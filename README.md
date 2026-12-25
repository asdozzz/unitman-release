# Unitman release

Публичный репозиторий релизов: workflow сборки, шаблоны compose, скрипты
установки и клиентская документация. Исходников приложения здесь нет —
репозитории с исходниками остаются приватными.

Все контейнерные образы публикуются в публичный GHCR `ghcr.io/<owner>`:
установка и обновление не требуют `docker login` и GHCR-токенов. Манифесты,
скрипты и бинарь раннера публикуются как OCI-образ
`ghcr.io/<owner>/unitman-release:<версия>`. Клиент указывает версию (по
умолчанию `stable`), остальное делают `install.sh`, `upgrade.sh` и
`upgrade-runner.sh`.

## Как выпустить релиз

1. Actions → workflow `release` → `Run workflow`.
2. Заполнить входы:
   - `version` — `v1.2.3`;
   - `ref` — ветка или тег исходников, по умолчанию `master`; для образа
     `workspace-ide` всегда берётся ветка `main` репозитория `unitman-differ`;
   - `channel` — `stable`, `rc` или `none` (мутабельный указатель релиза);
   - `migrations` — есть ли миграции БД (влияет на автоматический бэкап);
   - `temporal_changed` — меняется ли образ Temporal;
   - `min_runner_version` — минимальная совместимая версия раннера.
3. Дождаться зелёного workflow: соберутся образы `ghcr.io/<owner>/unitman-*`,
   OCI-релиз `ghcr.io/<owner>/unitman-release:<version>` и GitHub Release.
   GitHub App релиза должен иметь доступ к репозиторию `unitman-differ`,
   иначе сборка `workspace-ide` упадёт на checkout.
4. Все пакеты GHCR (`unitman-backend`, `unitman-front`, `unitman-unit`,
   `unitman-workspace`, `unitman-workspace-ide`, `unitman-release`) должны быть
   **public** — клиенты и раннеры тянут их без `docker login`. Видимость
   задаётся один раз в настройках пакета и наследуется новыми тегами.
   Исходные репозитории при этом остаются приватными.

## Что публикуется

| Артефакт | Где | Назначение |
| --- | --- | --- |
| `unitman-backend`, `unitman-front` | GHCR **public**, тег `vX.Y.Z` | образы приложения, тег не перезаписывается |
| `unitman-unit`, `unitman-workspace`, `unitman-workspace-ide` | GHCR **public**, тег `vX.Y.Z` | образы раннера, тянутся без `docker login`; `unitman-workspace-ide` собирается из репозитория `unitman-differ` (`Dockerfile` в его корне) |
| `unitman-release` | GHCR **public**, теги `vX.Y.Z`, `X`, `X.Y`, `stable`/`rc` | манифесты, скрипты, `release.json`, `checksums.txt`, бинарь раннера |
| GitHub Release | тег `vX.Y.Z` | те же файлы по отдельности и `unitman-release_vX.Y.Z.tar.gz` для offline |
| `unitman-runner_*_linux_amd64.tar.gz` | GitHub Release | offline-установка раннера |

Внутри OCI-релиза (`/release`):

```
compose.backend.yaml   compose.runner.yaml   .env.example
install.sh  upgrade.sh  install-runner.sh  upgrade-runner.sh
unitman-runner.service  lib/release.sh
config/  runner/  release.json  checksums.txt  unitman-runner
```

## Сервер 1: установка

Требования: Docker с compose v2, 4+ ГБ RAM, публичный IP или домен сервера
(раннер всегда находится на другом хосте).

Установка без GHCR-логина: по умолчанию берётся `stable` из `ghcr.io/asdozzz`.
Достаточно одного файла `install.sh`:

```sh
curl -fsSL https://raw.githubusercontent.com/asdozzz/unitman-release/main/install.sh -o install.sh
chmod +x install.sh
./install.sh --address 203.0.113.10
```

Вместо `203.0.113.10` можно указать домен, например `unitman.example.com`.
Это единственный обязательный адрес: из него и портов из `.env` автоматически
строятся:

| Переменная | Значение по умолчанию |
| --- | --- |
| `VITE_API_HOST` | `http://<address>:<UNITMAN_API_PORT>/api` (`:8082`) |
| `VITE_CENTRIFUGE_HOST` | `ws://<address>:<UNITMAN_CENTRIFUGO_PORT>/connection/websocket` (`:8000`) |
| `MINIO_PUBLIC_ENDPOINT` | `http://<address>:<MINIO_PORT>` (`:9000`) |
| `UNITMAN_REGISTRY_PUBLIC_ADDRESS` | `<address>` (порт `UNITMAN_REGISTRY_PUBLIC_PORT`, `:5000`) |
| `UNITMAN_CACHE_REGISTRY_PUBLIC_ADDRESS` | `<address>` (порт `UNITMAN_CACHE_REGISTRY_PUBLIC_PORT`, `:5001`) |

Без `--address` скрипт спросит адрес в TTY, либо возьмёт
`UNITMAN_PUBLIC_ADDRESS` из окружения/`.env`. Сейчас используются `http`/`ws`
с разными портами; `https`/`wss` через reverse proxy пока не входит в схему.

Скрипты идемпотентно создают docker-сеть `unitman_default` и подключают её в
compose как внешнюю (`external: true`), поэтому установка не конфликтует с уже
существующей сетью с таким именем.

Перед установкой и обновлением `install.sh`/`upgrade.sh` проверяют занятость
всех host-портов backend (`UNITMAN_FRONT_PORT`, `UNITMAN_API_PORT`,
`UNITMAN_CENTRIFUGO_PORT`, `MINIO_PORT`, `MINIO_CONSOLE_PORT`,
`UNITMAN_TEMPORAL_PUBLIC_PORT`, `TEMPORAL_UI_PORT`,
`UNITMAN_REGISTRY_PUBLIC_PORT`, `UNITMAN_CACHE_REGISTRY_PUBLIC_PORT`,
`UNITMAN_REGISTRY_UI_PUBLIC_PORT`). Если порт занят, скрипт перечислит
переменные для `.env` и остановится до запуска контейнеров; после правки
`.env` достаточно повторить тот же запуск. На время первичной установки
создаётся маркер `.install-in-progress`: повторный `install.sh` продолжит
начатую установку, а не перейдёт в режим обновления. После успеха маркер
удаляется. Если установка выполняется поверх существующих томов данных,
пароли ролей PostgreSQL и Temporal синхронизируются с текущим `.env`, а данные
сохраняются. Для полностью чистой базы удалите тома проекта
(`docker compose --env-file .env -f compose.backend.yaml down -v`) — это
удалит все данные.

Конкретная версия, другой адрес или реестр:

```sh
./install.sh v1.2.4 --address unitman.example.com
./install.sh v1.2.4 --address unitman.example.com --registry ghcr.io/<owner>
```

Либо через git:

```sh
git clone https://github.com/asdozzz/unitman-release.git
cd unitman-release
./install.sh
```

`install.sh` при отсутствии `lib/release.sh` сам скачает его из публичного
репозитория, затем скачает публичный OCI-релиз. Образы `unitman-backend` и
`unitman-front` тоже публичные, поэтому `docker login ghcr.io` и токены не
нужны. `GHCR_USER`/`GHCR_TOKEN` (в окружении или `.env`) остаются опциональными
для приватного зеркала или собственного реестра.

`install.sh` скачает OCI-релиз, сгенерирует `.env` и секреты, создаст
JWT-ключи в `secrets/jwt`, скачает образы, применит миграции, поднимет сервисы
и скопирует `unit`/`workspace`/`workspace-ide` в локальный реестр раннера.

Проверка:

```sh
docker compose --env-file .env -f compose.backend.yaml ps
curl -fsS http://127.0.0.1:8082/api/runner/list || true
```

## Сервер 1: обновление по версии

```sh
./upgrade.sh v1.2.4
# или последняя stable:
./upgrade.sh --channel stable
```

Что делает скрипт:

1. Скачивает `unitman-release:v1.2.4` из GHCR и проверяет `checksums.txt`.
2. Делает бэкап БД (`pg_dump -Fc`) до любых изменений, если в `release.json`
   стоит `migrations.present: true`; путь — `backups/<from>-to-<to>-<ts>`.
3. Кладёт манифесты версии в `.releases/v1.2.4`, обновляет рабочие
   `compose.*.yaml`, `config/`, `runner/` и скрипты.
4. `docker compose pull`, one-shot `migrate`, `up -d`.
5. Проверяет, что `web`, `web-worker`, `web-temporal`, `front` запущены,
   образы соответствуют версии, а API отвечает по HTTP.
6. Только после этого пишет `UNITMAN_VERSION=v1.2.4` в `.env`.

Опции: `--backup auto|always|never`, `--backup-dir DIR`, `--keep N`,
`--registry PREFIX`, `--release-repo REPO`, `--address HOST`, `--yes`.
`--address` пересчитывает публичные URL и адреса реестров из одного адреса.
При `--backup never` скрипт требует явного подтверждения.

### Откат

```sh
./upgrade.sh --rollback                  # манифесты, образы и БД
./upgrade.sh --rollback --manifests-only # без восстановления БД
```

Откат берёт предыдущую версию и путь к бэкапу из `.releases/state.env`:
останавливает сервисы, пишущие в БД, делает `dropdb`/`createdb`,
`pg_restore`, возвращает манифесты и поднимает сервисы. Down-миграции не
запускаются. Если бэкапа для перехода не было, скрипт откатывает только
образы и манифесты.

После отката незавершённые задачи Temporal могли остаться от новой версии —
проверьте их в админке.

### Бэкапы

- По умолчанию `BACKUP_DIR=./backups`, хранится `BACKUP_KEEP=5` последних.
- В каталог бэкапа попадают `app.dump`, `app.dump.list` (проверка
  `pg_restore -l`), `sha256`, копия `.env` и `secrets/jwt`.
- `BACKUP_POST_CMD` вызывается с путём бэкапа последним аргументом — для
  выгрузки за пределы хоста, например `BACKUP_POST_CMD="rclone copy"`.
- Перед обновлением проверяется свободное место: не меньше 3× размера БД плюс
  2 ГБ.

## Сетевой доступ и Centrifugo

### Порты

Раннер всегда находится на другом хосте, поэтому сервисы, нужные раннеру и
браузеру, по умолчанию публикуются на всех интерфейсах (`0.0.0.0`):

- front — `80`, API — `8082`;
- Temporal — `7233`, MinIO API — `9000`, Centrifugo — `8000`;
- `unitman-registry` — `5000`, `unitman-cache-registry` — `5001`.

Temporal UI (`8088`), консоль MinIO (`9001`) и UI локальных реестров (`5002`)
остаются на loopback (`127.0.0.1`). Bind host переопределяется переменными
`TEMPORAL_BIND_HOST`, `TEMPORAL_UI_BIND_HOST`, `MINIO_BIND_HOST`,
`MINIO_CONSOLE_BIND_HOST`, `CENTRIFUGO_BIND_HOST`,
`UNITMAN_REGISTRY_BIND_HOST`, `UNITMAN_CACHE_REGISTRY_BIND_HOST`,
`UNITMAN_REGISTRY_UI_BIND_HOST`.

У Temporal и обоих реестров нет аутентификации, а у реестров разрешено удаление
(`storage.delete.enabled: true`). Порты `7233`, `5000`, `5001` должны быть
доступны раннеру, но не должны быть открыты в интернет: используйте доверенную
сеть/VPN или firewall. Схема публикации сейчас `http`/`ws` с отдельными
портами; TLS/reverse proxy — отдельная задача.

### Centrifugo

`install.sh` генерирует `CENTRIFUGO_API_KEY` и `CENTRIFUGO_SECRET`
(`openssl rand -hex 32`) один раз и не перезаписывает существующие значения.
Секреты передаются в контейнер через окружение и не хранятся в
`config/centrifugo.json`.

`allowed_origins` в `config/centrifugo.json` — `["*"]`: раннеры появляются
динамически, поэтому статический allowlist origin'ов не ведётся. Анонимные
подключения отключены (`allow_anonymous_connect_without_token: false`), клиент
подключается по короткоживущему connection-JWT из `/api/account/centrifugoToken`.
Клиентская публикация и admin-интерфейс отключены.

Проверка после установки:

```sh
docker compose --env-file .env -f compose.backend.yaml config >/dev/null
docker compose --env-file .env -f compose.backend.yaml logs centrifugo | tail
```

## Реестр образов: доступ и экспозиция

`unitman-registry` (`registry:2.8.3` + `config/registry.yml`) — pull-through
кеш Docker Hub для раннера. Слушает `0.0.0.0:${UNITMAN_REGISTRY_PUBLIC_PORT:-5000}`,
адрес для раннера — `UNITMAN_REGISTRY_PUBLIC_ADDRESS`, который автоматически
равен `UNITMAN_PUBLIC_ADDRESS`.

У реестра нет аутентификации, а `storage.delete.enabled: true` разрешает
удаление манифестов. Не открывайте порт `5000` в интернет без доверенной
сети/firewall или аутентифицированного TLS-прокси.

### Реестр кэша сборки

`unitman-cache-registry` (`registry:2.8.3` + `config/registry-cache.yml`) —
второй, отдельный реестр, который принимает push от юнитов для BuildKit
`cache_from`/`cache_to`. Pull-through прокси выше push не принимает (`405`),
поэтому хранилище кэша не может жить в нём.

`install.sh` публикует в этот реестр (`127.0.0.1:${UNITMAN_CACHE_REGISTRY_PUBLIC_PORT:-5001}`)
предсобранные образы `unitman/unit`, `unitman/workspace` и
`unitman/workspace-ide`. Если push не удался, установка не прерывается:
раннер берёт образы напрямую из GHCR (`config.ImagePrefix`).

Кэш-реестр всегда находится рядом с backend. Он слушает
`0.0.0.0:${UNITMAN_CACHE_REGISTRY_PUBLIC_PORT:-5001}`, а его адрес для раннера
(`UNITMAN_CACHE_REGISTRY_PUBLIC_ADDRESS`) автоматически равен
`UNITMAN_PUBLIC_ADDRESS`; отдельного адреса задавать не нужно. Раннер получает
`cacheRegistryHost` и `ports.cacheRegistry` при регистрации. Аутентификации
нет: не открывайте порт `5001` в интернет.

### UI локальных реестров

`unitman-registry-ui` (`joxit/docker-registry-ui:2.6.0` +
`config/registry-ui-nginx.conf`) показывает каталог и теги обоих реестров
(прокси и кэш) в одном origin и умеет удалять теги.

```yaml
ports:
  - "${UNITMAN_REGISTRY_UI_BIND_HOST:-127.0.0.1}:${UNITMAN_REGISTRY_UI_PUBLIC_PORT:-5002}:80"
```

Маршруты внутри UI: `/registry/cache/` → `unitman-cache-registry:5000`,
`/registry/proxy/` → `unitman-registry:5000`. Сам UI остаётся на loopback, CORS
в реестрах не нужен. Адрес по умолчанию — `http://127.0.0.1:5002`. Для удалённого доступа используйте SSH-тоннель
(`ssh -L 5002:127.0.0.1:5002 <server>`) либо reverse proxy с basic auth:
собственной аутентификации у UI нет, а удаление разрешено.

Удаление тега в UI только снимает ссылки на манифесты, диск не освобождает.
Чистка тома ручная: `scripts/registry-gc.sh` (по умолчанию только показывает
план, мутации — с `--apply`). Скрипт ставится вместе с релизом, но никогда не
вызывается из `install.sh`/`upgrade.sh`: это осознанно, чтобы обновление не
удаляло данные и не останавливало реестр без ведома оператора. Флаг
`--registry cache|proxy|both` выбирает реестр: `cache` (по умолчанию),
`proxy` (после удаления в прокси-реестре) или оба.

## Сервер 2: раннер

Требования: Docker, `sysbox-runc`, доступ к API, Temporal и реестру сервера 1.
Достаточно одного файла `install-runner.sh`:

```sh
curl -fsSL https://raw.githubusercontent.com/asdozzz/unitman-release/main/install-runner.sh -o install-runner.sh
chmod +x install-runner.sh
./install-runner.sh http://203.0.113.10:8082
```

Под root раннер ставится в `/opt/unitman` как systemd-юнит. Если запустить
скрипт без root, он установится в `$HOME/.local/share/unitman` (или в `--home
DIR`), systemd-юнит создаваться не будет, а раннер запустится в фоне. Для
системного сервиса с автозапуском запускайте установку через `sudo`.

`install-runner.sh` при отсутствии `lib/release.sh` сам скачает его из
публичного репозитория. Конкретная версия или другой реестр:

```sh
# версия и реестр по умолчанию: stable и ghcr.io/asdozzz
./install-runner.sh --version v1.2.4 --registry ghcr.io/<owner> http://203.0.113.10:8082
```

Скрипт проверит sysbox, скачает бинарь из OCI-релиза, зарегистрирует раннер
(`unitman-runner init`), создаст docker-сеть `unitman_default`, установит
systemd-юнит и поднимет nginx-прокси на
`8087`. `config.json` создаётся один раз и при обновлениях не меняется.

Обновление:

```sh
/opt/unitman/upgrade-runner.sh v1.2.4
# или штатной командой самого раннера:
/opt/unitman/unitman-runner update --version v1.2.4
# последняя stable:
/opt/unitman/upgrade-runner.sh --channel stable
```

Бинарь скачивается из того же OCI-релиза, сверяется по `checksums.txt`,
заменяется атомарно (`unitman-runner.new` → `mv`), предыдущий сохраняется в
`backups/unitman-runner.prev`, затем перезапускается `unitman-runner.service`.
Откат:

```sh
/opt/unitman/upgrade-runner.sh --rollback
/opt/unitman/unitman-runner update --rollback
```

После установки задайте в админке публичный адрес раннера (`publicAddress`),
например `https://runner.example.com`, указывающий на порт `8087`.

Проверка:

```sh
/opt/unitman/unitman-runner version
systemctl status unitman-runner
curl -fsS http://127.0.0.1:8087/__unitman/health
```

## Закрытый контур

Онлайн-канал требует доступа к GHCR. Если его нет:

1. На машине с доступом выполнить `docker pull` всех образов версии и
   `ghcr.io/<owner>/unitman-release:<версия>`, затем `skopeo copy --all`
   (или `docker save`) в реестр клиента.
2. Указать в `.env` `UNITMAN_IMAGE_PREFIX=<реестр клиента>` и при
   необходимости `UNITMAN_RELEASE_REPO=<реестр>/unitman-release`.
3. Запускать `./upgrade.sh <версия>` / `./upgrade-runner.sh <версия>` без
   обращения к GitHub.
4. Полностью офлайн — `install.sh --offline unitman-release_vX.Y.Z.tar.gz`.

## Ограничения MVP

- Только `linux/amd64`.
- Образы тегируются версией, без digest и подписи; теги `vX.Y.Z` не
  перезаписываются, указатели `stable`, `X`, `X.Y` — перезаписываются.
- Edge-сервисы не публикуются.
- `uninstall.sh` отсутствует.
