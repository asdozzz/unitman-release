# Secrets: generation, rotation and blast radius

This document describes every secret the released stack needs. It contains no
secret values. `.env` is created by [`unitman.sh`](../unitman.sh) from
[`.env.example`](../.env.example); `unitman.sh install` fills empty values idempotently
and never overwrites existing ones, without printing any value.

General rules:

- `.env` is never committed and must be mode `600` (`chmod 600 .env`).
- `secrets/` and `secrets/jwt/` must be mode `700`; JWT private keys `600`.
- Generate hex secrets with `openssl rand -hex 32` (64 hex chars / 32 bytes).
- AES-256-GCM keys are **base64 of 32 raw bytes**:
  `openssl rand -base64 32`.
- Rotate one secret at a time, keep the old value available for rollback, and
  never paste values into tickets, chat, commit messages or logs.

## APP_SECRET

- **Purpose:** Symfony application secret (`kernel.secret`), also used to sign
  editor links (`HmacRedaktorLinkSigner`).
- **Consumers:** PHP backend only. The Go edge service no longer derives the
  runner key from it (see `RUNNER_SECRET_MASTER_KEY`).
- **Generate:** `openssl rand -hex 32` (also done by `unitman.sh install`).
- **Rotate:** replace the value, restart the PHP workers/containers.
- **Blast radius:** invalidates CSRF/remember-me style signed state, signed
  editor links, and Symfony secret-vault access. Does **not** invalidate JWT
  sessions or upload tokens anymore.
- **Order:** generate → update `.env` → restart backend. Users may need to
  re-open editor links.

## MEDIATEKA_UPLOAD_TOKEN_SECRET

- **Purpose:** HMAC-SHA256 key that signs stateless Mediateka direct-upload
  tokens. Previously reused `APP_SECRET`; now dedicated.
- **Consumers:** `App\Mediateka\Business\Utils\UploadTokenCodec` (PHP backend).
- **Generate:** `openssl rand -hex 32` (also done by `unitman.sh install`).
- **Rotation is fail-closed:** an empty value makes container/DI construction
  throw; there is no silent APP_SECRET fallback.
- **Rotate:** replace the value, restart the backend.
- **Blast radius:** every outstanding upload token becomes invalid; uploads
  started before the rotation fail at finalize and must be retried. No JWT or
  login impact.
- **Order:** finish or drain in-flight uploads if possible → generate → update
  `.env` → restart backend. Tokens signed with the old value are not trusted.

## OAUTH_STATE_SECRET

- **Purpose:** HMAC key for the OAuth `state` parameter (CSRF protection during
  OAuth redirects).
- **Consumers:** `HmacOAuthStateCodec` (PHP backend). TTL is `OAUTH_STATE_TTL`
  (default 600 s).
- **Generate:** `openssl rand -hex 32` (also done by `unitman.sh install`).
- **Rotate:** replace the value, restart the backend.
- **Blast radius:** in-flight OAuth logins (state issued with the old key) fail
  and must be restarted. No existing sessions are affected.
- **Order:** generate → update `.env` → restart backend; safe at any time.

## JWT_PASSPHRASE

- **Purpose:** passphrase that encrypts the Lexik JWT private key at rest.
- **Consumers:** `lexik/jwt-authentication-bundle` and `unitman.sh install`, which uses
  it to create `secrets/jwt/private.pem`.
- **Generate:** `openssl rand -hex 32` (also done by `unitman.sh install`).
- **Rotate:** rotating the passphrase alone requires re-encrypting the existing
  private key; regenerating the key pair is simpler:
  `openssl genpkey …` + `openssl pkey …`, then restart.
- **Blast radius:** changing the passphrase without keeping the same key pair
  breaks JWT signing/verification. Regenerating the key pair invalidates **all**
  access and refresh tokens — every user must log in again.
- **Order:** announce a maintenance window → generate keys with the new
  passphrase → update `.env` and key files → restart backend/auth workers.

## RUNNER_SECRET_MASTER_KEY

- **Purpose:** root key for deterministic per-runner secrets:
  `secret = HMAC-SHA256(runnerId, RUNNER_SECRET_MASTER_KEY)`. The same
  per-runner secret derives the AES-256-GCM key for hidden unit variables
  through HKDF (`unitman-unit-variables-v1`); plaintext never enters Temporal.
- **Consumers:** PHP `RunnerSecretGenerator` (registration, callbacks) and the
  Go edge `progress` gateway (signature verification). The same value must be
  present in both environments.
- **Generate:** `openssl rand -hex 32` (also done by `unitman.sh install`).
- **Fail-closed:** the Go edge service refuses to start without an explicit
  key. The APP_SECRET fallback is disabled unless
  `EDGE_ALLOW_RUNNER_SECRET_FROM_APP_SECRET=true` **and** `APP_ENV` is one of
  `dev`, `development`, `local`, `test`; that path logs a name-only WARN.
- **Rotate:** replace the value, restart backend and edge, then re-initialise
  every runner (`runner init`) so it receives its new secret.
- **Blast radius:** all per-runner secrets change; existing runner configs stop
  authenticating (401/403) until re-initialised. No user sessions or upload
  tokens are affected.
- **Order:** generate → update `.env` → restart backend + edge → re-init every
  runner. Until re-init, runners are offline.

## OPENCODE_CREDENTIALS_KEY

- **Purpose:** AES-256-GCM master key encrypting per-user OpenCode API
  credentials in the database. Must be base64 of 32 raw bytes.
- **Consumers:** `App\Account\Infra\Adapter\OpenSslShifr`, which receives it via
  the `Secrets` module (`KeyPurpose::OPENCODE_CREDENTIALS` →
  `EncryptionKeyProvider`), not via direct env access.
- **Health:** included in `app:secrets:health` required names.
- **Generate:** `openssl rand -base64 32` (also done by `unitman.sh install`).
- **Rotate:** there is no online re-encryption; generate a new key, update
  `.env`, restart backend, then users re-enter their API keys.
- **Blast radius:** previously stored encrypted credentials become
  undecryptable. Emptying the value disables credential management.
- **Order:** notify users → generate → update `.env` → restart backend →
  users re-enter credentials.

## LICHNIY_TOKEN_CREDENTIALS_KEY

- **Purpose:** AES-256-GCM master key encrypting personal GitLab/GitHub tokens.
  Must be base64 of 32 raw bytes.
- **Consumers:** Account personal-token encryption adapter (PHP backend).
- **Generate:** `openssl rand -base64 32` (also done by `unitman.sh install`).
- **Rotate:** replace the key, restart backend, then users re-add their tokens.
- **Blast radius:** all stored personal tokens become undecryptable; nothing
  else is affected.
- **Order:** notify users → generate → update `.env` → restart backend → users
  re-add tokens.

## MAIL_SETTINGS_KEY

> Configuration and runtime behavior of admin SMTP settings are documented in
> the «Настройка почты из административного интерфейса» section of
> `unitman/docs/email-verification-oauth.md`.

- **Purpose:** AES-256-GCM master key encrypting the SMTP password stored in
  the `system_mail_settings` singleton. Must be base64 of 32 raw bytes.
- **Consumers:** `App\Settings\Infra\Adapter\OpenSslShifrParolyaPochty`, which
  receives it through the `Secrets` module (`KeyPurpose::MAIL_SETTINGS` →
  `EncryptionKeyProvider`), never via direct env access.
- **Health:** included in `app:secrets:health` required names, so the command
  fails with `MISSING`/`INVALID` while the key is absent or malformed.
- **Generate:** `openssl rand -base64 32` (also done by `unitman.sh install`).
- **Format:** the ciphertext is `base64(nonce[12] || tag[16] || ciphertext)`.
  The AAD is fixed at `system_mail_settings:1:password`; changing it or the
  singleton row id makes stored passwords undecryptable.
- **Rotate:** there is no online re-encryption; generate a new key, update
  `.env`, restart backend, then re-enter the SMTP password in `/admin/mail`.
- **Blast radius:** the stored DB SMTP password becomes undecryptable. Emptying
  the value disables saving/using DB mail settings; `MAILER_DSN` remains the
  fallback transport.
- **Order:** generate → update `.env` → restart backend → re-enter the SMTP
  password or reset DB mail settings.

## CENTRIFUGO_API_KEY

- **Purpose:** server-to-server HTTP API key used by the backend/edge to publish
  progress messages to Centrifugo.
- **Consumers:** PHP backend, Go edge `progress`, and the Centrifugo container.
- **Generate:** `openssl rand -hex 32` (also done by `unitman.sh install`).
- **Rotate:** update the key in both `.env` and the Centrifugo config, then
  restart Centrifugo and the backend/edge services.
- **Blast radius:** publishing fails until every consumer uses the new key;
  real-time progress updates are dropped (stored progress is unaffected).
- **Order:** generate → update `.env` and Centrifugo config → restart Centrifugo
  → restart backend/edge.

## CENTRIFUGO_SECRET

- **Purpose:** secret used to sign JWT connection tokens for browser clients.
- **Consumers:** PHP backend (token minting) and the Centrifugo container
  (verification).
- **Generate:** `openssl rand -hex 32` (also done by `unitman.sh install`).
- **Rotate:** update the value in both `.env` and the Centrifugo config, then
  restart Centrifugo and the backend.
- **Blast radius:** existing WebSocket client tokens become invalid; clients
  reconnect and receive freshly minted tokens. No persistent data loss.
- **Order:** update both sides → restart Centrifugo → restart backend.

## VAPID_PUBLIC_KEY / VAPID_PRIVATE_KEY / VAPID_SUBJECT

- **Purpose:** asymmetric P-256 key pair for the browser Push API. The public
  key is served to the frontend by `GET /api/notifications/push/public-key` and
  passed to `PushManager.subscribe` as `applicationServerKey`; the private key
  signs outbound push requests. `VAPID_SUBJECT` must be a `mailto:` address or
  URL and is embedded in the signed VAPID JWT.
- **Consumers:** `Minishlink\WebPush\WebPush` in the PHP backend reads both keys
  and the subject. `NotificationController` exposes only the public key.
- **Generate:** automatically by `unitman.sh install` on fresh installs and by
  `unitman.sh update` for installations created before VAPID support. Generation runs
  once, only while either key is empty, using
  `Minishlink\WebPush\VAPID::createVapidKeys()` inside the backend image.
  Development alternative: `make vapid-keys` in `unitman/`.
- **Format:** base64url. The public key is 87 characters (65 bytes), the private
  key is 43 characters (32 bytes). `unitman.sh install`/`unitman.sh update` validate both
  lengths and the base64url alphabet before writing `.env`.
- **Rotation:** clear both keys in `.env` and re-run `unitman.sh install`/`unitman.sh update`,
  or write a new pair manually, then restart `web`, `web-worker`, and
  `web-temporal`. Re-running generation while only one key is present replaces
  both values, so a mismatched pair cannot be persisted.
- **Blast radius:** every existing browser push subscription was created for the
  old public key. Push delivery fails until users re-enable push in the UI; the
  backend prunes endpoints that answer 404/410. Stored inbox notifications and
  delivery history are unaffected.
- **Order:** generate a new pair → update `.env` → restart backend roles →
  users re-enable push in the UI.

## Relation to `APP_SECRET` in the PHP runner fallback

The PHP `APP_SECRET` fallback has been removed. `RunnerSecretGenerator` reads
`RUNNER_SECRET_MASTER_KEY` through `EncryptionKeyProvider` and fails closed when
it is blank. Always set an explicit `RUNNER_SECRET_MASTER_KEY`.
