#!/bin/sh
# Hardened Centrifugo v5 entrypoint.
#
# `allowed_origins` is statically `["*"]` in /centrifugo/config.json: runners
# can appear dynamically with arbitrary origins. WebSocket connections still
# require a connection-JWT (`allow_anonymous_connect_without_token: false`).
# Secrets are supplied through Centrifugo's own environment variables and are
# never written to disk or logged.
set -eu

: "${UNITMAN_CENTRIFUGO_SECRET:?CENTRIFUGO_SECRET is required (run ./unitman.sh install or set it in .env)}"
: "${UNITMAN_CENTRIFUGO_API_KEY:?CENTRIFUGO_API_KEY is required (run ./unitman.sh install or set it in .env)}"

export CENTRIFUGO_TOKEN_HMAC_SECRET_KEY="$UNITMAN_CENTRIFUGO_SECRET"
export CENTRIFUGO_API_KEY="$UNITMAN_CENTRIFUGO_API_KEY"

exec centrifugo "$@"
