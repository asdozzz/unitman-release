# Unitman release

Публичный репозиторий релизов: workflow сборки, шаблоны compose, скрипты
жизненного цикла и клиентская документация. Исходников приложения здесь нет —
репозитории с исходниками остаются приватными.

Все контейнерные образы публикуются в публичный GHCR `ghcr.io/<owner>`:
установка и обновление не требуют `docker login` и GHCR-токенов. Манифесты,
скрипты и бинарь раннера публикуются как OCI-образ
`ghcr.io/<owner>/unitman-release:<версия>`. Клиент указывает версию (по
умолчанию `stable`), остальное делают два скрипта:

- `unitman.sh` — сервер 1 (backend + front): `install`, `update`, `start`, `stop`;
- `unitman-runner.sh` — сервер 2 (раннер): `install`, `update`, `start`, `stop`.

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
unitman.sh  unitman-runner.sh
unitman-runner.service  lib/release.sh
config/  runner/  scripts/  release.json  checksums.txt  unitman-runner
```

## Сохранение состояния

Скрипты жизненного цикла не перегенерируют существующие данные:

- `unitman.sh install`/`unitman.sh update` заполняют только пустые секреты в
  `.env`; уже заданные значения не перезаписываются. `secrets/jwt` создаётся
  только если отсутствует `private.pem`; существующие JWT-ключи сохраняются.
  VAPID-пара генерируется один раз, только пока оба ключа пусты.
- `unitman-runner.sh install`/`unitman-runner.sh update`/`start`/`stop` никогда
  не вызывают повторный `init`, если `config.json` уже есть: `runnerId`,
  секрет регистрации и остальные поля сохраняются. `init` выполняется только
  при первичной установке без `config.json`.
- `unitman.sh stop` — это `docker compose stop`: контейнеры, тома, `.env` и
  секреты остаются на месте. `unitman.sh start` поднимает существующий стек
  (`docker compose up -d --remove-orphans`) без pull, миграций, пересчёта
  адресов и перезаписи секретов.
- `unitman-runner.sh start`/`stop` управляют только systemd-юнитом или
  фоновым процессом раннера и nginx-прокси; `config.json` не изменяется.

## Сервер 1: установка

Требования: Docker с compose v2, 4+ ГБ RAM, публичный IP или домен сервера
(раннер всегда находится на другом хосте).

Установка без GHCR-логина: по умолчанию берётся `stable` из `ghcr.io/asdozzz`.
Достаточно одного файла `unitman.sh`:

```sh
curl -fsSL https://raw.githubusercontent.com/asdozzz/unitman-release/main/unitman.sh -o unitman.sh
chmod +x unitman.sh
./unitman.sh install --address 203.0.113.10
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

Для однохостовой установки с `--address localhost` (или `127.0.0.1`) браузерные
URL остаются на `localhost`, но адреса реестров для юнитов/workspace
подставляются как `unitman-registry:5000` и `unitman-cache-registry:5000`:
внутри контейнера `localhost` указывает на сам контейнер, а не на хост. Эти
имена резолвятся в общей сети `unitman_default`, и на внутреннем порту `5000`
(не на опубликованных `5000`/`5001`). Для внешнего раннера (`--address` — IP или
домен) адреса реестров остаются равны `UNITMAN_PUBLIC_ADDRESS`.

Скрипты идемпотентно создают docker-сеть `unitman_default` и подключают её в
compose как внешнюю (`external: true`), поэтому установка не конфликтует с уже
существующей сетью с таким именем.

Перед установкой и обновлением `unitman.sh install`/`unitman.sh update`
проверяют занятость всех host-портов backend (`UNITMAN_FRONT_PORT`,
`UNITMAN_API_PORT`, `UNITMAN_CENTRIFUGO_PORT`, `MINIO_PORT`,
`MINIO_CONSOLE_PORT`, `UNITMAN_TEMPORAL_PUBLIC_PORT`, `TEMPORAL_UI_PORT`,
`UNITMAN_REGISTRY_PUBLIC_PORT`, `UNITMAN_CACHE_REGISTRY_PUBLIC_PORT`,
`UNITMAN_REGISTRY_UI_PUBLIC_PORT`). Если порт занят, скрипт перечислит
переменные для `.env` и остановится до запуска контейнеров; после правки
`.env` достаточно повторить тот же запуск. На время первичной установки
создаётся маркер `.install-in-progress`: повторный `unitman.sh install`
продолжит начатую установку, а не перейдёт в режим обновления. После успеха
маркер удаляется. Все данные сервисов хранятся локально в каталоге `./data`
рядом с установкой (`data/postgres`, `data/temporal-postgres`, `data/redis`,
`data/beanstalkd`, `data/minio`, `data/registry`, `data/registry-cache`),
поэтому переносятся вместе с каталогом установки. Для чистой базы остановите
стек и удалите каталог `./data` — это удалит все данные:
`docker compose --env-file .env -f compose.backend.yaml down && rm -rf ./data`.

При переходе со старой версии, где данные лежали в именованных Docker-томах
(`unitman_pgdata`, `unitman_temporal-pgdata` и др.), `install`/`update`
автоматически копирует их содержимое в пустые каталоги `./data/...`.
Непустые локальные каталоги не перезаписываются; старые тома после копирования
не удаляются.

Конкретная версия, другой адрес или реестр:

```sh
./unitman.sh install v1.2.4 --address unitman.example.com
./unitman.sh install v1.2.4 --address unitman.example.com --registry ghcr.io/<owner>
```

Либо через git:

```sh
git clone https://github.com/asdozzz/unitman-release.git
cd unitman-release
./unitman.sh install
```

`unitman.sh` при отсутствии `lib/release.sh` сам скачает его из публичного
репозитория, затем скачает публичный OCI-релиз. Образы `unitman-backend` и
`unitman-front` тоже публичные, поэтому `docker login ghcr.io` и токены не
нужны. `GHCR_USER`/`GHCR_TOKEN` (в окружении или `.env`) остаются опциональными
для приватного зеркала или собственного реестра.

`unitman.sh install` скачает OCI-релиз, установит `unitman.sh` и
`unitman-runner.sh` вместе с манифестами, создаст `.env` и заполнит пустые
секреты, создаст JWT-ключи в `secrets/jwt` (если их нет), скачает образы,
применит миграции, поднимет сервисы, запустит планировщики фоновых задач
(`app:jobs start`) и скопирует `unit`/`workspace`/`workspace-ide` в локальный
кэш-реестр раннера. Если `.env` уже есть и указана
версия, команда `unitman.sh install vX.Y.Z` работает как `unitman.sh update`.

Проверка:

```sh
docker compose --env-file .env -f compose.backend.yaml ps
curl -fsS http://127.0.0.1:8082/api/runner/list || true
```

## Сервер 1: запуск и остановка

```sh
./unitman.sh stop
./unitman.sh start
```

`stop` вызывает `docker compose stop` и не удаляет контейнеры, тома, `.env`
или секреты. `start` поднимает уже установленный стек с существующими
образами через `docker compose up -d --remove-orphans` и заново запускает
планировщики фоновых задач (`app:jobs start`): без `pull`, миграций,
изменения `.env` и пересоздания секретов. Запуск `app:jobs start` нужен после
каждого старта `web-worker`, потому что RoadRunner-сервисы планировщика живут
только в памяти этого контейнера.

### Перенос установки сервера 1 в другой каталог

Все данные лежат в самом каталоге установки (`./data`, `.env`, `secrets/`,
`backups/`), но контейнеры хранят абсолютные пути bind-монтов. Поэтому:

```sh
./unitman.sh stop
docker compose --env-file .env -f compose.backend.yaml down
cd ..
mv <old-install-dir> <new-install-dir>
cd <new-install-dir>
./unitman.sh start
```

`down` без `-v` удаляет контейнеры, но не локальные каталоги данных; после
запуска из нового места контейнеры создаются с новыми абсолютными путями.

## Сервер 1: обновление по версии

```sh
./unitman.sh update v1.2.4
# или последняя stable:
./unitman.sh update --channel stable
```

Что делает скрипт:

1. Скачивает `unitman-release:v1.2.4` из GHCR и проверяет `checksums.txt`.
2. Делает бэкап БД (`pg_dump -Fc`) до любых изменений, если в `release.json`
   стоит `migrations.present: true`; путь — `backups/<from>-to-<to>-<ts>`.
3. Кладёт манифесты версии в `.releases/v1.2.4`, обновляет рабочие
   `compose.*.yaml`, `config/`, `runner/`, `scripts/`, `lib/` и оба скрипта
   `unitman.sh`/`unitman-runner.sh`.
4. `docker compose pull`, one-shot `migrate`, `up -d`.
5. Проверяет, что `web`, `web-worker`, `web-temporal`, `front` запущены,
   образы соответствуют версии, а API отвечает по HTTP; запускает `app:jobs start`.
6. Только после этого пишет `UNITMAN_VERSION=v1.2.4` в `.env`.

Существующие секреты в `.env`, `secrets/jwt` и VAPID-пара при обновлении не
перегенерируются.

Опции: `--backup auto|always|never`, `--backup-dir DIR`, `--keep N`,
`--registry PREFIX`, `--release-repo REPO`, `--address HOST`, `--yes`.
`--address` пересчитывает публичные URL и адреса реестров из одного адреса.
При `--backup never` скрипт требует явного подтверждения.

### Откат

```sh
./unitman.sh update --rollback                  # манифесты, образы и БД
./unitman.sh update --rollback --manifests-only # без восстановления БД
```

Откат берёт предыдущую версию и путь к бэкапу из `.releases/state.env`:
останавливает сервисы, пишущие в БД, делает `dropdb`/`createdb`,
`pg_restore`, возвращает манифесты и поднимает сервисы. Down-миграции не
запускаются. Если бэкапа для перехода не было, скрипт откатывает только
образы и манифесты. Секреты и JWT-ключи при откате сохраняются.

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

Temporal UI (`8088`) поднимается в основном стеке и вместе с консолью MinIO
(`9001`) и UI локальных реестров (`5002`) остаётся на loopback (`127.0.0.1`).
Bind host переопределяется переменными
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

`unitman.sh install` генерирует `CENTRIFUGO_API_KEY` и `CENTRIFUGO_SECRET`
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
равен `UNITMAN_PUBLIC_ADDRESS` (кроме loopback-адреса — см. выше, тогда это
`unitman-registry:5000` для контейнеров на `unitman_default`).

У реестра нет аутентификации, а `storage.delete.enabled: true` разрешает
удаление манифестов. Не открывайте порт `5000` в интернет без доверенной
сети/firewall или аутентифицированного TLS-прокси.

### Реестр кэша сборки

`unitman-cache-registry` (`registry:2.8.3` + `config/registry-cache.yml`) —
второй, отдельный реестр, который принимает push от юнитов для BuildKit
`cache_from`/`cache_to`. Pull-through прокси выше push не принимает (`405`),
поэтому хранилище кэша не может жить в нём.

`unitman.sh install` публикует в этот реестр (`127.0.0.1:${UNITMAN_CACHE_REGISTRY_PUBLIC_PORT:-5001}`)
предсобранные образы `unitman/unit`, `unitman/workspace` и
`unitman/workspace-ide`. Если push не удался, установка не прерывается:
раннер берёт образы напрямую из GHCR (`config.ImagePrefix`).

Кэш-реестр всегда находится рядом с backend. Он слушает
`0.0.0.0:${UNITMAN_CACHE_REGISTRY_PUBLIC_PORT:-5001}`, а его адрес для раннера
(`UNITMAN_CACHE_REGISTRY_PUBLIC_ADDRESS`) автоматически равен
`UNITMAN_PUBLIC_ADDRESS`; отдельного адреса задавать не нужно. Для
loopback-установки (`--address localhost`/`127.0.0.1`) адрес автоматически
становится `unitman-cache-registry:5000` — иначе BuildKit внутри контейнера
юнита пытался бы пушить кэш в собственный `localhost`. Раннер получает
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
вызывается из `unitman.sh`/`unitman-runner.sh`: это осознанно, чтобы
обновление не удаляло данные и не останавливало реестр без ведома оператора.
Флаг `--registry cache|proxy|both` выбирает реестр: `cache` (по умолчанию),
`proxy` (после удаления в прокси-реестре) или оба.

## Сервер 2: раннер

Требования: Docker, `sysbox-runc`, доступ к API, Temporal и реестру сервера 1.
Достаточно одного файла `unitman-runner.sh`:

```sh
curl -fsSL https://raw.githubusercontent.com/asdozzz/unitman-release/main/unitman-runner.sh -o unitman-runner.sh
chmod +x unitman-runner.sh
./unitman-runner.sh install http://203.0.113.10:8082
```

По умолчанию все файлы раннера (`unitman-runner`, `config.json`, `.releases/`,
`backups/`, `projects/`, `workspaces/`, логи и состояние) создаются в той же
директории, где лежит сам `unitman-runner.sh`. Под root дополнительно создаётся
systemd-юнит с путями на эту директорию; без root systemd-юнит не создаётся, а
раннер запускается в фоне. Для системного сервиса с автозапуском запускайте
установку через `sudo` из нужного каталога.

Другой каталог можно задать явно через `--home DIR` или `UNITMAN_HOME=DIR`.

`unitman-runner.sh` при отсутствии `lib/release.sh` сам скачает его из
публичного репозитория. Конкретная версия, реестр или каталог установки:

```sh
# версия и реестр по умолчанию: stable и ghcr.io/asdozzz
./unitman-runner.sh install --version v1.2.4 --registry ghcr.io/<owner> http://203.0.113.10:8082
./unitman-runner.sh install --home /srv/unitman http://203.0.113.10:8082
```

Скрипт проверит sysbox, скачает бинарь из OCI-релиза, при отсутствии
`config.json` зарегистрирует раннер (`unitman-runner init`), создаст
docker-сеть `unitman_default`, запустит systemd-юнит (под root) или фоновый
процесс и поднимет nginx-прокси на `8087`. `config.json` создаётся один раз:
повторный `install` с уже существующим `config.json` не вызывает `init` и
сохраняет `runnerId` и секрет.

Запуск и остановка:

```sh
./unitman-runner.sh start
./unitman-runner.sh stop
```

Команды выполняются из каталога установки. Под root при установленном
systemd-юните используются `systemctl start/stop unitman-runner`, иначе —
фоновый `unitman-runner start/stop` в каталоге установки. Обе команды также
поднимают/останавливают nginx-прокси compose и не меняют `config.json`.

Обновление:

```sh
./unitman-runner.sh update v1.2.4
# или штатной командой самого раннера:
./unitman-runner update --version v1.2.4
# последняя stable:
./unitman-runner.sh update --channel stable
```

Бинарь скачивается из того же OCI-релиза, сверяется по `checksums.txt`,
заменяется атомарно (`unitman-runner.new` → `mv`), предыдущий сохраняется в
`backups/unitman-runner.prev`, затем раннер перезапускается (systemd-юнит или
фоновый процесс). `config.json`, `runnerId` и секрет при обновлении не
меняются; копия `config.json` дополнительно сохраняется в `backups/`.

Откат:

```sh
./unitman-runner.sh update --rollback
./unitman-runner update --rollback
```

После установки задайте в админке публичный адрес раннера (`publicAddress`),
например `https://runner.example.com`, указывающий на порт `8087`.

Проверка:

```sh
./unitman-runner version
systemctl status unitman-runner
curl -fsS http://127.0.0.1:8087/__unitman/health
```

Для установки без root проверьте запуск и лог в каталоге установки:

```sh
./unitman-runner.sh start
./unitman-runner.sh stop
tail -n 30 ./runner.log
```

## Закрытый контур

Онлайн-канал требует доступа к GHCR. Если его нет:

1. На машине с доступом выполнить `docker pull` всех образов версии и
   `ghcr.io/<owner>/unitman-release:<версия>`, затем `skopeo copy --all`
   (или `docker save`) в реестр клиента.
2. Указать в `.env` `UNITMAN_IMAGE_PREFIX=<реестр клиента>` и при
   необходимости `UNITMAN_RELEASE_REPO=<реестр>/unitman-release`.
3. Запускать `./unitman.sh update <версия>` / `./unitman-runner.sh update <версия>`
   без обращения к GitHub.
4. Полностью офлайн — `./unitman.sh install --offline unitman-release_vX.Y.Z.tar.gz`
   (или `./unitman-runner.sh install --offline ... <backend-host>`).

## Ограничения MVP

- Только `linux/amd64`.
- Образы тегируются версией, без digest и подписи; теги `vX.Y.Z` не
  перезаписываются, указатели `stable`, `X`, `X.Y` — перезаписываются.
- Edge-сервисы не публикуются.
- Команды удаления/деинсталляции нет: `stop` только останавливает контейнеры.
