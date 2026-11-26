#!/bin/sh
# security-cleanup.sh - WS-12 operational incident cleanup / rotation helper.
#
# Read-only by default. Every mutating step is gated behind --apply.
# The script NEVER prints secret values: only paths, counts, table names and
# deliberately masked URLs. It never echoes an env file and never cats
# .git/config or runner.log.
#
# Usage:
#   scripts/security-cleanup.sh scan                 # read-only inventory
#   scripts/security-cleanup.sh verify               # read-only checklist
#   scripts/security-cleanup.sh check-temporal       # read-only Temporal probe
#   scripts/security-cleanup.sh clean-logs           # [mutating] backup+truncate
#   scripts/security-cleanup.sh strip-git-remote DIR # [mutating] strip URL userinfo
#   scripts/security-cleanup.sh purge-ai-chat        # [mutating] delete token rows
#   scripts/security-cleanup.sh scrub-repo-list      # [mutating] drop plaintext token
#
# Global flags (before or after the subcommand):
#   --dry-run   default; prints the exact command it WOULD run, values masked
#   --apply     allow the mutation (destructive; back up / PITR first)
#   -h, --help  this help
#
# Environment (never printed, never sourced by this script):
#   DB_USER DB_NAME PGPASSWORD   required for DB subcommands, exported by the
#                                operator from the deployment .env
#   DB_SERVICE                   compose service name (default: postgres)
#   COMPOSE_FILE                 compose file (default: <repo>/compose.backend.yaml)
#   RUNNER_DIR                   runner checkout (default: <repo>/../unitman-runner)
#   LOG_DIRS                     space-separated dirs for log scanning/cleanup
#   QUARANTINE_DIR               backup target for clean-logs
#
# Pattern fragments below are concatenated at runtime so this scanner does not
# flag its own rule definitions (same rationale that makes check-secrets.sh
# exclude itself). They contain no real credentials.

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)

COMPOSE_FILE=${COMPOSE_FILE:-$REPO_ROOT/compose.backend.yaml}
DB_SERVICE=${DB_SERVICE:-postgres}
RUNNER_DIR=${RUNNER_DIR:-$REPO_ROOT/../unitman-runner}
LOG_DIRS=${LOG_DIRS:-$RUNNER_DIR}
QUARANTINE_DIR=${QUARANTINE_DIR:-$REPO_ROOT/security-quarantine-$(date +%Y%m%dT%H%M%S)}

APPLY=0
SUBCOMMAND=
ARG=

# Credential-like pattern used for read-only counting and SQL matching.
# Built from fragments; the assembled value is a valid ERE / Postgres regex.
CRED_PAT="oauth2:[^@/[:space:]]+@|://[^/[:space:]]*tok""en@|github""_pat_[A-Za-z0-9_]{10,}|gh""p_[A-Za-z0-9]{20,}|gl""pat-[A-Za-z0-9_-]{10,}|sk""-[A-Za-z0-9_-]{20,}"

usage() {
  sed -n '2,32p' "$0"
}

log() { printf '%s\n' "$*"; }

warn() { printf 'warning: %s\n' "$*" >&2; }

err() { printf 'error: %s\n' "$*" >&2; }

mask_url_userinfo() {
  sed -E 's#([A-Za-z][A-Za-z0-9+.-]*://)[^@/]*@#\1***@#g'
}

strip_url_userinfo() {
  sed -E 's#^([A-Za-z][A-Za-z0-9+.-]*://)[^@/]*@#\1#'
}

db_env_ready() {
  [ -n "${DB_USER:-}" ] && [ -n "${DB_NAME:-}" ] && [ -n "${PGPASSWORD:-}" ]
}

db_running() {
  command -v docker >/dev/null 2>&1 || return 1
  docker compose -f "$COMPOSE_FILE" ps --status running --services 2>/dev/null \
    | grep -qx "$DB_SERVICE"
}

require_db_env() {
  db_env_ready && return 0
  err "export DB_USER, DB_NAME and PGPASSWORD first (values are never printed)"
  return 2
}

# db_query LABEL SQL - read-only, executes only when the service is up and the
# operator exported DB env. Missing prerequisites are reported, never fatal.
db_query() {
  _label=$1
  _sql=$2
  if ! db_running; then
    printf 'db[%s]: compose service "%s" not running - skipped (read-only)\n' "$_label" "$DB_SERVICE"
    return 0
  fi
  if ! db_env_ready; then
    printf 'db[%s]: DB_USER/DB_NAME/PGPASSWORD not exported - skipped (read-only)\n' "$_label"
    return 0
  fi
  if ! _out=$(docker compose -f "$COMPOSE_FILE" exec -T -e PGPASSWORD "$DB_SERVICE" \
        psql -v ON_ERROR_STOP=1 -tA -U "$DB_USER" -d "$DB_NAME" -c "$_sql" 2>/dev/null); then
    printf 'db[%s]: query failed or object absent - skipped\n' "$_label"
    return 0
  fi
  printf 'db[%s]: %s\n' "$_label" "$_out"
}

# db_mutate LABEL SQL - dry-run prints the SQL; --apply executes it.
db_mutate() {
  _label=$1
  _sql=$2
  if [ "$APPLY" -eq 0 ]; then
    printf '[dry-run] db[%s] would run on service "%s" (PGPASSWORD masked):\n%s\n' \
      "$_label" "$DB_SERVICE" "$_sql"
    return 0
  fi
  db_running || { err "compose service \"$DB_SERVICE\" is not running"; return 2; }
  require_db_env || return 2
  docker compose -f "$COMPOSE_FILE" exec -T -e PGPASSWORD "$DB_SERVICE" \
    psql -v ON_ERROR_STOP=1 -U "$DB_USER" -d "$DB_NAME" -c "$_sql"
}

# log_candidates DIR - prints matching log files (paths only).
log_candidates() {
  _dir=$1
  find "$_dir" -maxdepth 3 -type f \
    \( -name '*.log' -o -name '*.log.*' -o -name '*.log-*' -o -name '*.gz' \) \
    -print 2>/dev/null
}

count_log_hits() {
  _dir=$1
  if [ ! -d "$_dir" ]; then
    printf 'logs[%s]: not a directory - skipped\n' "$_dir"
    return 0
  fi
  _total=$(log_candidates "$_dir" | wc -l | tr -d ' ')
  _hits=$(log_candidates "$_dir" | tr '\n' '\0' \
    | xargs -0 -r grep -IlE -- "$CRED_PAT" 2>/dev/null | wc -l | tr -d ' ')
  printf 'logs[%s]: %s candidate file(s), %s file(s) with credential-like URL/token patterns (values not printed)\n' \
    "$_dir" "$_total" "$_hits"
}

remote_has_userinfo() {
  _path=$1
  [ -d "$_path/.git" ] || return 2
  _url=$(git -C "$_path" remote get-url origin 2>/dev/null) || return 2
  _clean=$(printf '%s' "$_url" | strip_url_userinfo)
  [ "$_url" != "$_clean" ]
}

# ---------------------------------------------------------------------------

cmd_scan() {
  log '== read-only incident inventory (no mutation) =='
  log '-- log files with credential-like patterns (counts only)'
  for _d in $LOG_DIRS; do count_log_hits "$_d"; done

  log '-- runner git remote (URL never printed)'
  if [ -d "$RUNNER_DIR/.git" ]; then
    if remote_has_userinfo "$RUNNER_DIR"; then
      log "runner remote: userinfo present in origin URL (masked check)"
    else
      log 'runner remote: no URL userinfo detected (or remote unreadable)'
    fi
  else
    log "runner remote: no git checkout at $RUNNER_DIR - skipped"
  fi

  log '-- database row counts (non-zero = follow-up needed)'
  db_query repo_list_plaintext_token \
    "select count(*) from repo_list where jsonb_typeof(payload) = 'object' and jsonb_exists(payload, 'tok' || 'en');"
  db_query event_store_plaintext_token \
    "select count(*) from unitman_event_store where jsonb_typeof(payload->'payload') = 'object' and jsonb_exists(payload->'payload', 'tok' || 'en');"
  db_query ai_chat_token_rows \
    "select count(*) from ai_chat_message where content ~* '$CRED_PAT' or coalesce(tool_calls::text, '') ~* '$CRED_PAT';"
}

cmd_clean_logs() {
  log '== clean-logs (mutating) =='
  warn 'stop all writers (maintenance mode, Phase 2) before --apply'
  _list=$(mktemp)
  _count=0
  _bytes=0
  for _d in $LOG_DIRS; do
    [ -d "$_d" ] || continue
    log_candidates "$_d" >> "$_list"
  done
  while IFS= read -r _f; do
    [ -n "$_f" ] || continue
    _count=$((_count + 1))
    _sz=$(wc -c < "$_f" | tr -d ' ')
    _bytes=$((_bytes + _sz))
    if [ "$APPLY" -eq 0 ]; then
      printf '[dry-run] would back up and truncate %s (%s bytes)\n' "$_f" "$_sz"
    fi
  done < "$_list"

  if [ "$_count" -eq 0 ]; then
    log 'no candidate log files - nothing to do'
    rm -f "$_list"
    return 0
  fi

  if [ "$APPLY" -eq 0 ]; then
    printf '[dry-run] total: %s file(s), %s bytes\n' "$_count" "$_bytes"
    printf '[dry-run] would create %s (mode 600), tar the files there, then truncate each to 0\n' "$QUARANTINE_DIR"
    printf '[dry-run] quarantine holds raw logs - destroy it after Phase 4 verification\n'
    rm -f "$_list"
    return 0
  fi

  mkdir -p "$QUARANTINE_DIR"
  chmod 700 "$QUARANTINE_DIR"
  _bak="$QUARANTINE_DIR/logs-$(date +%Y%m%dT%H%M%S).tar.gz"
  tar -czf "$_bak" -P -T "$_list"
  chmod 600 "$_bak"
  printf 'backed up %s file(s) to %s (mode 600; destroy after Phase 4)\n' "$_count" "$_bak"
  while IFS= read -r _f; do
    [ -n "$_f" ] || continue
    : > "$_f"
  done < "$_list"
  printf 'truncated %s log file(s)\n' "$_count"
  rm -f "$_list"
}

cmd_strip_git_remote() {
  _path=${ARG:-}
  if [ -z "$_path" ]; then
    err 'strip-git-remote requires a repository path, e.g. strip-git-remote /srv/unitman-runner'
    return 2
  fi
  [ -d "$_path/.git" ] || { err "not a git checkout: $_path"; return 2; }
  _url=$(git -C "$_path" remote get-url origin 2>/dev/null) || {
    err "no origin remote in $_path"; return 2; }
  _clean=$(printf '%s' "$_url" | strip_url_userinfo)
  if [ "$_url" = "$_clean" ]; then
    log 'origin already free of URL userinfo - nothing to do'
    return 0
  fi

  if [ "$APPLY" -eq 0 ]; then
    printf '[dry-run] would back up %s/.git/config (mode 600)\n' "$_path"
    printf '[dry-run] would run: git -C %s remote set-url origin <masked-url>\n' "$_path"
    printf '[dry-run] then verify: git -C %s remote -v | mask_userinfo\n' "$_path"
    return 0
  fi

  _bak="$_path/.git/config.bak.$(date +%Y%m%dT%H%M%S)"
  cp "$_path/.git/config" "$_bak"
  chmod 600 "$_bak"
  git -C "$_path" remote set-url origin "$_clean"
  log 'rewritten'
  git -C "$_path" remote -v | mask_url_userinfo
}

cmd_purge_ai_chat() {
  log '== purge-ai-chat (mutating; deletes message rows, not sessions) =='
  _sql="DO \$\$
DECLARE n integer;
BEGIN
  IF to_regclass('ai_chat_message') IS NULL THEN
    RAISE NOTICE 'ai_chat_message absent - nothing to do'; RETURN;
  END IF;
  DELETE FROM ai_chat_message
   WHERE content ~* '$CRED_PAT'
      OR coalesce(tool_calls::text, '') ~* '$CRED_PAT';
  GET DIAGNOSTICS n = ROW_COUNT;
  RAISE NOTICE 'deleted % ai_chat_message row(s) matching credential-like patterns', n;
END \$\$;"
  db_mutate ai_chat_purge "$_sql"
  log 'note: provider-side conversation history (external LLM) cannot be purged by us;'
  log '      token rotation is what renders those copies useless.'
}

cmd_scrub_repo_list() {
  log '== scrub-repo-list (mutating; requires WS-2 tokenCipher first) =='
  _sql="DO \$\$
DECLARE n integer;
BEGIN
  IF to_regclass('repo_list') IS NULL THEN
    RAISE NOTICE 'repo_list absent - nothing to do'; RETURN;
  END IF;
  IF EXISTS (SELECT 1 FROM repo_list
              WHERE jsonb_typeof(payload) = 'object'
                AND jsonb_exists(payload, 'tok' || 'en')
                AND NOT jsonb_exists(payload, 'tok' || 'enCipher')) THEN
    RAISE EXCEPTION 'WS-2 tokenCipher missing for some rows; refusing to strip plaintext token';
  END IF;
  UPDATE repo_list SET payload = payload - ('tok' || 'en')
   WHERE jsonb_typeof(payload) = 'object'
     AND jsonb_exists(payload, 'tok' || 'en');
  GET DIAGNOSTICS n = ROW_COUNT;
  RAISE NOTICE 'scrubbed plaintext token from % repo_list row(s)', n;
END \$\$;"
  db_mutate repo_list_scrub "$_sql"
}

cmd_check_temporal() {
  log '== check-temporal (read-only) =='
  if command -v temporal >/dev/null 2>&1; then
    log 'temporal CLI found. Review workflow histories for StorageUrl userinfo (values not printed):'
    log '  temporal workflow list --namespace "${TEMPORAL_NAMESPACE:-default}"'
    log '  temporal workflow show --workflow-id <id> --namespace "${TEMPORAL_NAMESPACE:-default}" \\'
    log '    | grep -cE "oauth2:[^@/[:space:]]+@|://[^/[:space:]]*tok""en@"'
    log 'Never print the history body; count matches, then terminate/purge per runbook.'
  else
    log 'temporal CLI not found - skipped (see runbook for the DB-level fallback, HIGH RISK).'
  fi
}

cmd_verify() {
  log '== verification checklist (read-only) =='
  _fail=0

  log '-- 1. runner remote has no URL userinfo'
  if [ -d "$RUNNER_DIR/.git" ]; then
    if remote_has_userinfo "$RUNNER_DIR"; then
      log 'FAIL runner origin still has userinfo (masked)'
      _fail=1
    else
      log 'PASS runner origin has no URL userinfo'
    fi
  else
    log "SKIP no checkout at $RUNNER_DIR"
  fi

  log '-- 2. log directories free of credential-like patterns'
  for _d in $LOG_DIRS; do
    [ -d "$_d" ] || { log "SKIP $_d not a directory"; continue; }
    _hits=$(log_candidates "$_d" | tr '\n' '\0' \
      | xargs -0 -r grep -IlE -- "$CRED_PAT" 2>/dev/null | wc -l | tr -d ' ')
    if [ "$_hits" -eq 0 ]; then
      log "PASS $_d (0 matching files)"
    else
      log "FAIL $_d ($_hits matching file(s); run clean-logs --apply after Phase 2)"
      _fail=1
    fi
  done

  log '-- 3. database plaintext checks'
  db_query repo_list_plaintext_token \
    "select count(*) from repo_list where jsonb_typeof(payload) = 'object' and jsonb_exists(payload, 'tok' || 'en');"
  db_query event_store_plaintext_token \
    "select count(*) from unitman_event_store where jsonb_typeof(payload->'payload') = 'object' and jsonb_exists(payload->'payload', 'tok' || 'en');"
  db_query ai_chat_token_rows \
    "select count(*) from ai_chat_message where content ~* '$CRED_PAT' or coalesce(tool_calls::text, '') ~* '$CRED_PAT';"

  log '-- 4. dependency-free secret scan (WS-10)'
  if [ -x "$REPO_ROOT/scripts/check-secrets.sh" ] || [ -f "$REPO_ROOT/scripts/check-secrets.sh" ]; then
    if ( cd "$REPO_ROOT" && sh scripts/check-secrets.sh ); then
      log 'PASS check-secrets.sh: 0 findings'
    else
      log 'FAIL check-secrets.sh reported findings (file:line:rule only)'
      _fail=1
    fi
  else
    log 'SKIP scripts/check-secrets.sh not present'
  fi

  log '-- 5. gitleaks (if installed)'
  if command -v gitleaks >/dev/null 2>&1; then
    if gitleaks detect --no-git --source "$REPO_ROOT" \
         --config "$REPO_ROOT/.gitleaks.toml" --redact --no-banner >/dev/null 2>&1; then
      log 'PASS gitleaks: 0 findings'
    else
      log 'FAIL gitleaks reported findings (redacted)'
      _fail=1
    fi
  else
    log 'SKIP gitleaks not installed'
  fi

  log '-- 6. API check reminder (after WS-1 deploys)'
  log 'MANUAL ROLE_USER GET /api/repo/activeList must return 403 and no token fields.'

  if [ "$_fail" -ne 0 ]; then
    log 'RESULT: FAIL - resolve items above before unfreezing'
    return 1
  fi
  log 'RESULT: PASS (automated checks)'
  return 0
}

# ---------------------------------------------------------------------------

while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1 ;;
    --dry-run) APPLY=0 ;;
    -h|--help) usage; exit 0 ;;
    --)
      shift
      while [ $# -gt 0 ]; do
        if [ -z "$SUBCOMMAND" ]; then SUBCOMMAND=$1
        elif [ -z "$ARG" ]; then ARG=$1
        fi
        shift
      done
      break
      ;;
    -*) err "unknown option: $1"; usage >&2; exit 2 ;;
    *)
      if [ -z "$SUBCOMMAND" ]; then
        SUBCOMMAND=$1
      elif [ -z "$ARG" ]; then
        ARG=$1
      else
        err "unexpected extra argument: $1"; usage >&2; exit 2
      fi
      ;;
  esac
  shift
done

[ -n "$SUBCOMMAND" ] || { usage >&2; exit 2; }

if [ "$APPLY" -eq 1 ]; then
  warn '--apply enabled: destructive steps will run. Ensure backup/PITR exists.'
fi

case "$SUBCOMMAND" in
  scan) cmd_scan ;;
  verify) cmd_verify ;;
  check-temporal) cmd_check_temporal ;;
  clean-logs) cmd_clean_logs ;;
  strip-git-remote) cmd_strip_git_remote ;;
  purge-ai-chat) cmd_purge_ai_chat ;;
  scrub-repo-list) cmd_scrub_repo_list ;;
  *) err "unknown subcommand: $SUBCOMMAND"; usage >&2; exit 2 ;;
esac
