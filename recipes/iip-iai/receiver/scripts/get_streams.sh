#!/bin/bash
set -euo pipefail

# -----------------------------------------------------------------------------
# get_streams.sh
#
# Retrieves registered SSF streams from the Antenna Receiver configuration API.
# Reads configuration from .env in iai or current/parent directory.
# -----------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Search for .env in likely locations
if [ -n "${ENV_FILE:-}" ] && [ -f "${ENV_FILE}" ]; then
  LOAD_ENV="${ENV_FILE}"
elif [ -f "${SCRIPT_DIR}/../../iai/.env" ]; then
  LOAD_ENV="${SCRIPT_DIR}/../../iai/.env"
elif [ -f "${SCRIPT_DIR}/../iai/.env" ]; then
  LOAD_ENV="${SCRIPT_DIR}/../iai/.env"
elif [ -f "${SCRIPT_DIR}/../.env" ]; then
  LOAD_ENV="${SCRIPT_DIR}/../.env"
elif [ -f "${PWD}/.env" ]; then
  LOAD_ENV="${PWD}/.env"
else
  LOAD_ENV=""
fi

if [ -n "${LOAD_ENV}" ]; then
  set -a
  # shellcheck source=/dev/null
  source "${LOAD_ENV}"
  set +a
fi

RECEIVER_HOSTNAME="${RECEIVER_HOSTNAME:-localhost}"
RECEIVER_PORT="${RECEIVER_PORT:-9043}"

echo "Retrieving registered streams from https://${RECEIVER_HOSTNAME}:${RECEIVER_PORT}/mgmt/v2.0/receivers/config..."

if command -v jq >/dev/null 2>&1; then
  curl -k -s --request GET \
    --url "https://${RECEIVER_HOSTNAME}:${RECEIVER_PORT}/mgmt/v2.0/receivers/config" \
    --header 'Accept: application/json' | jq .
else
  curl -k -s --request GET \
    --url "https://${RECEIVER_HOSTNAME}:${RECEIVER_PORT}/mgmt/v2.0/receivers/config" \
    --header 'Accept: application/json'
fi

echo ""
