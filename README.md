# Unitman release

Приватный репозиторий релизов: workflow сборки, шаблоны compose, скрипты
установки и клиентская документация. Исходников здесь нет.

Обновление клиента не требует архивов: манифесты, скрипты и бинарь раннера
публикуются как OCI-образ `ghcr.io/<owner>/unitman-release:<версия>` в том же
реестре, что и образы приложения. Клиент указывает версию, остальное делают
`upgrade.sh` и `upgrade-runner.sh`.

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
4. Образы раннера (`unitman-unit`, `unitman-workspace`,
   `unitman-workspace-ide`) сделать публичными — раннер тянет их без
   `docker login`. `unitman-backend` и `unitman-front` остаются приватными:
   клиенту выдаётся pull-токен GHCR для сервера backend.

## Что публикуется

| Артефакт | Где | Назначение |
| --- | --- | --- |
| `unitman-backend`, `unitman-front` | GHCR **private**, тег `vX.Y.Z` | образы приложения, тег не перезаписывается |
| `unitman-unit`, `unitman-workspace`, `unitman-workspace-ide` | GHCR **public**, тег `vX.Y.Z` | образы раннера, тянутся без `docker login`; `unitman-workspace-ide` собирается из репозитория `unitman-differ` (`Dockerfile` в его корне) |
| `unitman-release` | GHCR **public** (рекомендуется), теги `vX.Y.Z`, `X`, `X.Y`, `stable`/`rc` | манифесты, скрипты, `release.json`, `checksums.txt`, бинарь раннера |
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

Требования: Docker с compose v2, 4+ ГБ RAM, домен для фронта.

Первичная установка без архива — одноразово получить скрипты (через git или
GitHub Release), дальше всё делает `install.sh`:

```sh
git clone --branch v1.2.4 <repo-url> unitman-release
cd unitman-release
export GHCR_USER=<github-user>
export GHCR_TOKEN=<token с read:packages>
./install.sh --version v1.2.4 --registry ghcr.io/<owner>
```

Либо без git (нужны два файла релиза):

```sh
mkdir -p unitman && cd unitman && mkdir -p lib
BASE=https://github.com/<owner>/unitman-release/releases/download/v1.2.4
curl -fL -H "Authorization: Bearer $GITHUB_TOKEN" "$BASE/install.sh" -o install.sh
curl -fL -H "Authorization: Bearer $GITHUB_TOKEN" "$BASE/lib/release.sh" -o lib/release.sh
chmod +x install.sh
./install.sh --version v1.2.4 --registry ghcr.io/<owner>
```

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
`--registry PREFIX`, `--release-repo REPO`, `--yes`. При `--backup never`
скрипт требует явного подтверждения.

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

Порты Temporal (`7233`), Temporal UI (`8088`), MinIO (`9000`/`9001`) и
Centrifugo (`8000`) по умолчанию биндятся только на loopback (`127.0.0.1`).
Bind host переопределяется переменными `TEMPORAL_BIND_HOST`,
`TEMPORAL_UI_BIND_HOST`, `MINIO_BIND_HOST`, `MINIO_CONSOLE_BIND_HOST` и
`CENTRIFUGO_BIND_HOST`.

- `127.0.0.1` (по умолчанию) — доступ только с этого хоста. Раннер, браузер и
  внутренние сервисы используют имена и порты compose-сети, поэтому
  межсервисная связность не меняется.
- Внешний доступ — через reverse proxy (nginx/traefik) на том же хосте: прокси
  слушает 443, контейнеры остаются на loopback.
- `0.0.0.0` — явный opt-in. Используйте только за файрволом/прокси, которым вы
  управляете.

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
кеш Docker Hub для раннера. Публикуемый порт по умолчанию привязан к loopback:

```yaml
ports:
  - "${UNITMAN_REGISTRY_BIND_HOST:-127.0.0.1}:${UNITMAN_REGISTRY_PUBLIC_PORT:-5000}:5000"
```

Так реестр доступен только с самого сервера 1. Раннер обращается к нему через
reverse proxy (предпочтительно) или через `UNITMAN_REGISTRY_PUBLIC_ADDRESS`,
указывающий на этот прокси.

Если прямой доступ всё же нужен, задайте в `.env`
`UNITMAN_REGISTRY_BIND_HOST=0.0.0.0` — это явный opt-in. Перед публичным
открытием проверьте `config/registry.yml`: аутентификация там не настроена, а
`storage.delete.enabled: true` разрешает удаление манифестов. Не выставляйте
реестр в интернет без аутентификации (`htpasswd`/token) и TLS-прокси.

### Реестр кэша сборки

`unitman-cache-registry` (`registry:2.8.3` + `config/registry-cache.yml`) —
второй, отдельный реестр, который принимает push от юнитов для BuildKit
`cache_from`/`cache_to`. Pull-through прокси выше push не принимает (`405`),
поэтому хранилище кэша не может жить в нём.

```yaml
ports:
  - "${UNITMAN_CACHE_REGISTRY_BIND_HOST:-127.0.0.1}:${UNITMAN_CACHE_REGISTRY_PUBLIC_PORT:-5001}:5000"
```

Адрес уходит раннеру при регистрации: `UNITMAN_CACHE_REGISTRY_PUBLIC_ADDRESS`
(пусто = хост регистрации) и `UNITMAN_CACHE_REGISTRY_PUBLIC_PORT` (по умолчанию
`5001`). Раннер обязан видеть этот порт; для внешнего доступа — reverse proxy и
явный opt-in `UNITMAN_CACHE_REGISTRY_BIND_HOST=0.0.0.0`. Аутентификации нет:
не выставляйте напрямую в интернет.

### UI локальных реестров

`unitman-registry-ui` (`joxit/docker-registry-ui:2.6.0` +
`config/registry-ui-nginx.conf`) показывает каталог и теги обоих реестров
(прокси и кэш) в одном origin и умеет удалять теги.

```yaml
ports:
  - "${UNITMAN_REGISTRY_UI_BIND_HOST:-127.0.0.1}:${UNITMAN_REGISTRY_UI_PUBLIC_PORT:-5002}:80"
```

Маршруты внутри UI: `/registry/cache/` → `unitman-cache-registry:5000`,
`/registry/proxy/` → `unitman-registry:5000`. Порты 5000/5001 при этом остаются
на loopback, а CORS в реестрах не нужен. Адрес по умолчанию —
`http://127.0.0.1:5002`. Для удалённого доступа используйте SSH-тоннель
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

```sh
./install-runner.sh --version v1.2.4 --registry ghcr.io/<owner> <backend-host>
```

Скрипт проверит sysbox, скачает бинарь из OCI-релиза, зарегистрирует раннер
(`unitman-runner init`), установит systemd-юнит и поднимет nginx-прокси на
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
