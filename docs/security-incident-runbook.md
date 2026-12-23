# Security incident runbook: cleanup, rotation and verification (WS-12)

> **Canonical copy:** this file, [`docs/security-incident-runbook.md`](../docs/security-incident-runbook.md),
> is the version-controlled source of truth in `unitman-release`. A byte-identical
> working copy lives at the workspace root `plans/security-incident-runbook.md`
> (not version-controlled). Edit the canonical copy first, then copy it out.
>
> **This document contains no real secrets.** Placeholders are written as
> `***REDACTED***` and token-family labels are written without their literal
> separators (for example `github_pat****`, `ghp****`, `glpat****`, `sk****`)
> so the repository's own scanners do not flag documentation. A real
> fine-grained GitHub token is the label plus an underscore plus 22+ characters.

This runbook executes the containment and cleanup phase for the verified
incident inventory produced by WS-1..WS-10. It is written for an operator with
shell access to the backend host (Docker Compose stack from this repository)
and to the runner host.

Prerequisites:

- Read [`docs/secrets.md`](secrets.md) - every rotation procedure lives there.
- Read [`scripts/check-secrets.sh`](../scripts/check-secrets.sh) - the
  dependency-free verification scanner.
- Have a tested database backup / PITR window before any `--apply`.
- Have provider consoles open (GitHub/GitLab, OpenAI and any other LLM
  provider, object storage, database, Redis, MinIO).

---

## 0. Ground rules (read first)

1. **Rotate before you delete.** A deleted-but-still-valid token is still a
   breach. Deletion only removes copies; it never invalidates the credential.
2. **Containment before remediation.** Revoke/rotate at the source first, then
   stop writers, then purge copies.
3. **Never print secret values.** Report paths, table names and counts only.
   Never `cat` an env file, `runner.log` or `.git/config`.
4. **`--apply` is destructive.** Every mutating script path is gated. Take a
   backup (or confirm PITR) first. `clean-logs` and `purge-ai-chat` delete data.
5. **Do not rewrite historical event payloads in place.** WS-2 legacy support
   (upcaster + migration) has been removed. The test database is recreated from
   the current migrations; for real data, restore from backup and re-add repo
   credentials through the UI. Never edit historical payloads by hand.
6. **History rewrite is a separate, coordinated decision.** `git filter-repo`
   or BFG requires a force-push and every clone to re-clone. Rotation already
   makes old values worthless; history rewrite is optional hygiene.
7. **Some data is out of our reach.** Provider-side LLM conversation history
   cannot be purged by us. Rotation is the compensating control.

---

## 1. Asset inventory and coverage

| # | Asset | Location (verified) | Revoke / rotate | Purge copy | Verify |
|---|-------|---------------------|-----------------|------------|--------|
| 1 | Repo PATs in plaintext (legacy) | Old `repo_list.payload.token`; old `unitman_event_store` payloads | Revoke PAT at GitHub/GitLab, issue new, re-add via UI | Recreate test DB from current migrations; for real data restore from backup and re-add | `repo_list`/event-store tokens absent; `tokenCipher` present |
| 2 | Credentials in clone URLs | Temporal activity payloads `StorageUrl`; runner containers; `docker-dind` sync scripts | Revoke PAT, re-issue; WS-4 redaction already stops new leaks | Terminate/purge Temporal workflows (or DB-level, HIGH RISK); runner maintenance | `StorageUrl` userinfo count = 0 |
| 3 | Logs with `StorageUrl` | `unitman-runner/runner.log`; Docker JSON logs; aggregator archives | n/a | `clean-logs --apply`; Docker log truncate; aggregator delete | `grep -l` count = 0 |
| 4 | PAT in git remote | `unitman-runner/.git/config` `remote.origin.url` | Revoke PAT | `strip-git-remote --apply` | `git remote -v` masked, no userinfo |
| 5 | AI chat tool results | `ai_chat_message.content`, `ai_chat_message.tool_calls`; provider history | Revoke LLM keys | `purge-ai-chat --apply`; provider history cannot be purged | token-like row count = 0 |
| 6 | Keys in git history | `unitman/.env.graph`, `unitman/.roo/mcp.json` (OpenAI-style), `unitman/plans/project-audit.md` (JWT passphrase) | Revoke OpenAI keys; regenerate JWT keypair + `JWT_PASSPHRASE` (invalidates all sessions) | Optional history rewrite (filter-repo/BFG) | gitleaks `--redact` = 0; tip redacted |
| 7 | Secrets in `.env.dist` | `APP_SECRET`, DB/Redis/MinIO passwords, `OAUTH_STATE_SECRET` | Rotate all per `docs/secrets.md` | Values already placeholders in tip | `check-secrets.sh` = 0 |
| 8 | Centrifugo static secrets | `config/centrifugo.json` (WS-7 removed literals) | Rotate `CENTRIFUGO_API_KEY` / `CENTRIFUGO_SECRET` per `docs/secrets.md` | Ensure config has no literal key/secret | container starts with env-only secrets; `check-secrets.sh` = 0 |
| 9 | Frontend JWT + CORS | WS-6 (implemented) | n/a | n/a | Post-deploy: ROLE_USER `/api/repo/activeList` = 403; API отвечает `Access-Control-Allow-Origin: *` без `Access-Control-Allow-Credentials`; refresh-токен передаётся в JSON, cookie не выставляются |

Note: the incident inventory calls the AI chat table `soobshenie_ai_chata`. The
verified schema names are `ai_chat_message` (messages, including tool results)
and `ai_chat_session` (provider session). The scripts target
`ai_chat_message`, discovered from
[`Version20261125120000`](../../unitman/src/AiChat/Migrations/Version20261125120000.php).

---

## 2. Phase 0 - inventory and backup (read-only + backup)

Goal: know what exists, and have a rollback point, before any mutation.

```sh
# Read-only inventory. DB checks skip cleanly when services are down.
cd unitman-release
./scripts/security-cleanup.sh scan

# Compose service names are read from compose.backend.yaml. The database is
# "postgres"; pass DB env only from your shell (never echoed):
#   export DB_USER DB_NAME PGPASSWORD
```

Backup before mutation (choose one; store off-host, encrypt at rest):

```sh
# Full logical backup of the application database.
docker compose -f compose.backend.yaml exec -T -e PGPASSWORD postgres \
  pg_dump -U "$DB_USER" -d "$DB_NAME" -Fc > "/secure/backup/unitman-$(date +%Y%m%dT%H%M%S).dump"

# Confirm PITR / managed snapshot exists for the Temporal database as well.
```

Record (do not paste values): the list of affected repos, the PAT labels to
revoke, the key labels to revoke, and the time of the last known-good backup.

Expected output: counts only, e.g. `db[repo_list_plaintext_token]: 3`.

---

## 3. Phase 1 - revoke and rotate at the source (containment)

Do this **before** Phase 2/3. Rotation makes every leaked copy worthless.

### 3.1 GitHub / GitLab PATs

1. Open the provider UI, identify the tokens by label (from Phase 0).
2. **Revoke** each token. Do not just regenerate in place if the provider keeps
   a grace window.
3. Issue replacement fine-grained tokens with the minimum scopes.
4. Re-add the credential through the application UI so WS-2 stores it as
   `tokenCipher` + `tokenHint` (never plaintext).

### 3.2 LLM / OpenAI-style keys and JWT passphrase

1. Revoke the leaked key at the provider (OpenAI dashboard → API keys).
2. Issue a replacement and store it through the application credential UI.
3. Rotate `JWT_PASSPHRASE` **and regenerate the JWT keypair** per
   [`docs/secrets.md`](secrets.md#jwt_passphrase). This invalidates **all**
   sessions - announce it.

### 3.3 Platform secrets

Rotate, one at a time, per [`docs/secrets.md`](secrets.md):

- `APP_SECRET`
- `MEDIATEKA_UPLOAD_TOKEN_SECRET`
- `OAUTH_STATE_SECRET`
- `DB_PASS`, `REDIS_USER_PASSWORD`, `MINIO_ROOT_PASSWORD`, `TEMPORAL_DB_PASSWORD`
- `RUNNER_SECRET_MASTER_KEY` (then re-init every runner with `runner init`)
- `OPENCODE_CREDENTIALS_KEY`, `LICHNIY_TOKEN_CREDENTIALS_KEY`, `MAIL_SETTINGS_KEY`
- `CENTRIFUGO_API_KEY`, `CENTRIFUGO_SECRET`

For `MAIL_SETTINGS_KEY`, rotate per [`docs/secrets.md`](secrets.md#mail_settings_key):
generate a new base64 32-byte key, restart the backend, then re-enter the SMTP
password in `/admin/mail` (stored passwords become undecryptable, no automatic
re-encryption). See also the «Настройка почты из административного интерфейса»
section of `unitman/docs/email-verification-oauth.md`.

Generate with `openssl rand -hex 32` (or `-base64 32` for AES keys), update
`.env` (mode `600`), restart the affected services. Never paste values into
tickets, chat or commit messages.

Expected output: services healthy after restart; no value printed by any step.

---

## 4. Phase 2 - stop writers (maintenance mode)

Purge only when nothing can re-create the sensitive rows or logs.

```sh
# Backend write path: stop web/worker/temporal workers (keep postgres up).
docker compose -f compose.backend.yaml stop web web-worker web-temporal

# Runner: stop activities / container so runner.log is no longer appended.
# Use the runner's own service unit; do not touch the checkout yet.
sudo systemctl stop unitman-runner   # unit name from unitman-runner.service
```

Temporal workers must be stopped before terminating workflows so no new
`StorageUrl` payload is written.

---

## 5. Phase 3 - purge copies

### 5.1 Logs (runner host + Docker + aggregator)

```sh
# Dry-run first: lists paths and byte sizes, never content.
RUNNER_DIR=/opt/unitman-runner ./scripts/security-cleanup.sh clean-logs

# Apply only after Phase 2. Creates a mode-600 quarantine tarball, then
# truncates each file in place. Destroy the quarantine after Phase 4.
RUNNER_DIR=/opt/unitman-runner ./scripts/security-cleanup.sh --apply clean-logs
```

Docker-managed JSON logs (root):

```sh
# Locate the log file per container, then truncate (do not delete the inode):
for id in $(docker ps -aq); do
  p=$(docker inspect --format '{{.LogPath}}' "$id" 2>/dev/null) || continue
  [ -n "$p" ] && sudo truncate -s 0 "$p"
done
```

Aggregator (Loki/ELK/CloudWatch): delete streams/indices by service label for
the incident window. This is provider/UI-specific; record the time range.

Rotated archives: include `*.gz`/`*.log.*` in `LOG_DIRS` so `clean-logs`
quarantines and truncates them too.

### 5.2 Temporal activity payloads (`StorageUrl`)

Preferred: terminate workflows through the CLI so Temporal cleans up history.

```sh
# CLI may not be installed on every host. If absent, run it from the admin tools
# image on the same Docker network (image tag must match the server, 1.24.x):
docker run --rm --network unitman_default \
  temporalio/admin-tools:1.24.2 \
  temporal workflow list --address temporal:7233 --namespace default

# For each affected workflow id:
docker run --rm --network unitman_default \
  temporalio/admin-tools:1.24.2 \
  temporal workflow terminate --address temporal:7233 --namespace default \
  --workflow-id <id> --reason "security-incident-ws12"

# Then delete history (availability depends on server version):
#   temporal workflow delete ...   # or rely on namespace retention expiry
```

DB-level deletion is **HIGH RISK** and vendor-caveated: the Temporal schema
(`executions`, `current_executions`, `history_node`, `history_tree`,
`buffered_events`, `events`) is internal. Only do it with a snapshot and under
vendor guidance; never delete rows piecemeal. Prefer terminate + retention.

```sh
./scripts/security-cleanup.sh check-temporal   # read-only probe / hints
```

### 5.3 `repo_list` plaintext scrub (legacy rows only)

The current schema has no plaintext `token`. This step is only for rows restored
from a pre-WS-2 backup. The script refuses to strip `token` if any row still
lacks `tokenCipher`; prefer recreating the test DB instead.

```sh
./scripts/security-cleanup.sh scan
./scripts/security-cleanup.sh scrub-repo-list          # dry-run SQL
./scripts/security-cleanup.sh --apply scrub-repo-list  # after backup
```

### 5.4 Event store (no legacy upcasting)

`unitman_event_store.payload` is EventSauce envelope JSON:
`{"headers": {...}, "payload": {...fields...}}`. WS-2 legacy support was
removed: there is no upcaster and no forward re-encryption migration.

1. For the test environment: drop/recreate the schema from current migrations.
2. For real data: restore from a pre-incident backup and re-add repository
   credentials through the UI.
3. Verify: no `token` key in repo events, only `token_cipher`/`token_hint`.
4. Do **not** edit historical payloads or old migration files by hand.

### 5.5 AI chat

```sh
./scripts/security-cleanup.sh purge-ai-chat          # dry-run SQL
./scripts/security-cleanup.sh --apply purge-ai-chat  # after backup
```

This deletes only `ai_chat_message` rows matching credential-like patterns; it
keeps sessions. Provider-side conversation history cannot be purged by us -
the rotated keys are what make it useless. Document the provider retention in
the postmortem.

### 5.6 Git remote userinfo (runner checkout)

```sh
# Dry-run first. The URL is never printed.
./scripts/security-cleanup.sh strip-git-remote /opt/unitman-runner

# Apply: backs up .git/config (mode 600), strips userinfo via
# `git remote set-url`, prints only "rewritten" plus a masked remote -v.
./scripts/security-cleanup.sh --apply strip-git-remote /opt/unitman-runner
```

The rewrite is idempotent: a second run prints
`origin already free of URL userinfo - nothing to do`.

### 5.7 `.env.dist` and Centrifugo

`.env.dist` already holds empty placeholders (WS-8). Confirm no value is
present, rotate every secret listed in section 3.3, and confirm
`config/centrifugo.json` contains no literal `api_key` / `token_hmac_secret_key`
(WS-7 removed them; entrypoint injects from env).

---

## 6. Phase 4 - verification (read-only, copy-pasteable)

```sh
cd unitman-release
./scripts/security-cleanup.sh verify
```

Manual checks (never print matches, only counts):

```sh
# 1. API authorization (after WS-1 deploys). Expect 403 for ROLE_USER and no
#    token/credential fields in the body.
curl -s -o /dev/null -w '%{http_code}\n' \
  -H "Authorization: Bearer $ROLE_USER_JWT" \
  "$API_BASE/api/repo/activeList"
curl -s -H "Authorization: Bearer $ROLE_USER_JWT" \
  "$API_BASE/api/repo/activeList" | grep -cE '"token"[[:space:]]*:'

# 2. Logs: count files only.
grep -RIlE 'oauth2:[^@/]+@|token@' /opt/unitman-runner /var/log/unitman 2>/dev/null | wc -l

# 3. Temporal history (if CLI available): count, never print body.
temporal workflow show --workflow-id "$WF" --namespace default \
  | grep -cE 'oauth2:[^@/[:space:]]+@'

# 4. Database counts (expect 0).
docker compose -f compose.backend.yaml exec -T -e PGPASSWORD postgres \
  psql -U "$DB_USER" -d "$DB_NAME" -tAc \
  "select count(*) from repo_list where jsonb_typeof(payload)='object' and jsonb_exists(payload,'token');"
docker compose -f compose.backend.yaml exec -T -e PGPASSWORD postgres \
  psql -U "$DB_USER" -d "$DB_NAME" -tAc \
  "select count(*) from unitman_event_store where jsonb_typeof(payload->'payload')='object' and jsonb_exists(payload->'payload','token');"
docker compose -f compose.backend.yaml exec -T -e PGPASSWORD postgres \
  psql -U "$DB_USER" -d "$DB_NAME" -tAc \
  "select count(*) from ai_chat_message where content ~* 'oauth2:[^@/[:space:]]+@' or coalesce(tool_calls::text,'') ~* 'oauth2:[^@/[:space:]]+@';"

# 5. Secret scan: dependency-free + gitleaks.
sh scripts/check-secrets.sh                     # expect: secret-scan: 0 findings
gitleaks detect --no-git --source . --config .gitleaks.toml --redact --no-banner  # if installed

# 6. Runner remote has no userinfo (masked output).
git -C /opt/unitman-runner remote -v | sed -E 's#(://)[^@/]*@#\1***@#g'
```

Acceptance: every count is `0`, `check-secrets.sh` reports `0 findings`,
applications start, and ROLE_USER cannot read `repo_list` through the API.

---

## 7. Phase 5 - unfreeze, monitor, postmortem

1. Start workers/runner (`docker compose ... start`, `systemctl start unitman-runner`).
2. Re-init every runner after `RUNNER_SECRET_MASTER_KEY` rotation.
3. Monitor auth failures, Temporal task backlog and 5xx for 24-72h.
4. Destroy the `security-quarantine-*` directory and off-host backups according
   to retention policy (they contain raw logs).
5. Postmortem: timeline, tokens revoked, rotation order, retention windows,
   provider-side data caveat, and the decision log for optional history rewrite.

---

## 8. Script reference (`scripts/security-cleanup.sh`)

All subcommands are **dry-run by default**. `--apply` is required for any
mutation. Unknown subcommands print usage and exit `2`.

| Subcommand | Read-only / mutating | `--apply` effect | Idempotent |
|------------|----------------------|------------------|------------|
| `scan` | read-only | n/a | yes |
| `verify` | read-only | n/a | yes |
| `check-temporal` | read-only | n/a | yes |
| `clean-logs` | mutating | quarantine + truncate | yes (truncating 0-byte files is a no-op) |
| `strip-git-remote DIR` | mutating | backup + `remote set-url` | yes (second run says "already free") |
| `purge-ai-chat` | mutating | `DELETE` matching rows | yes (`DELETE 0`) |
| `scrub-repo-list` | mutating | remove plaintext `token` | yes (`UPDATE 0`), refuses pre-WS-2 |

Examples:

```sh
./scripts/security-cleanup.sh scan
LOG_DIRS=/opt/unitman-runner ./scripts/security-cleanup.sh clean-logs
./scripts/security-cleanup.sh strip-git-remote /opt/unitman-runner
export DB_USER DB_NAME PGPASSWORD
./scripts/security-cleanup.sh --apply scrub-repo-list
```

DB access: the script discovers the `postgres` service from
`compose.backend.yaml` and passes `PGPASSWORD` into the container with
`docker compose exec -T -e PGPASSWORD` (inherited from your shell; never
echoed). Missing service or env is reported and skipped, never fatal for
read-only checks. Destructive SQL runs in `DO` blocks with row-count notices;
`DELETE` leaves dead tuples - schedule `VACUUM` (or `pg_repack`) after purge.

---

## 9. Optional history rewrite (separate decision)

Only after rotation. Requires force-push and coordinated re-clone.

```sh
# Example: drop the two historically committed files. Run on a mirror clone.
git clone --mirror <repo> repo.git
cd repo.git
git filter-repo --invert-paths --path .env.graph --path .roo/mcp.json
git push --force --all && git push --force --tags
```

BFG alternative: `java -jar bfg.jar --delete-files .env.graph repo.git`.
Both rewrite every SHA; open PRs/forks must be re-based or discarded. Link the
decision and approval in the postmortem.

---

## 10. Unverified commands and assumptions

- `temporal` CLI and `temporalio/admin-tools:1.24.2` were **not available** on
  the authoring host; `workflow list/show/terminate/delete` flags are from the
  Temporal v1.x CLI and must be confirmed against the deployed version.
- DB-level Temporal purge schema/table names are vendor-internal and were
  **not** exercised; treat as documentation-only, HIGH RISK.
- `gitleaks` was **not installed** on the authoring host; `detect --no-git
  --source --config --redact --no-banner` follows v8 flags used in
  `.pre-commit-config.yaml` (`protect --staged --redact --config`).
- `git filter-repo` / BFG flags were not executed; standard documented usage.
- DB service name `postgres` confirmed from `compose.backend.yaml`. The
  inventory's `soobshenie_ai_chata` was mapped to verified tables
  `ai_chat_message` / `ai_chat_session`.
- Docker log truncation requires root and stops new writes only after Phase 2.

---

## 11. Rollback

- **Rotation:** keep the previous value only until the new one is verified, in
  a secrets manager - never in the repo. Reverting a rotation re-opens the
  breach; prefer fixing forward.
- **`clean-logs`:** restore from the mode-600 quarantine tarball, then delete
  it again after re-purge.
- **`strip-git-remote`:** restore `.git/config.bak.<timestamp>` and re-run
  `runner init` if the remote must temporarily carry a credential.
- **DB purge/scrub:** restore from the Phase 0 dump (`pg_restore`) or PITR.
- **History rewrite:** only a mirror backup can undo a force-push.
