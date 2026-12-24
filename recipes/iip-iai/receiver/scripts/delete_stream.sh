#!/bin/bash
set -euo pipefail

# -----------------------------------------------------------------------------
# delete_stream.sh
#
# Usage: delete_stream.sh <stream_id>
#
# Deletes a registered SSF stream from the Antenna Receiver configuration API.
# Reads configuration from .env in iai or current/parent directory.
# -----------------------------------------------------------------------------

STREAM_ID="${1:-}"

if [ -z "${STREAM_ID}" ]; then
  echo "Usage: $0 <stream_id>"
  echo "Error: Stream ID is required."
  exit 1
fi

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

echo "Deleting stream '${STREAM_ID}' from https://${RECEIVER_HOSTNAME}:${RECEIVER_PORT}/mgmt/v2.0/receivers/config/${STREAM_ID}..."

RESPONSE=$(curl -k -s --request DELETE \
  --url "https://${RECEIVER_HOSTNAME}:${RECEIVER_PORT}/mgmt/v2.0/receivers/config/${STREAM_ID}" \
  --header 'Accept: application/json')

if [ -n "${RESPONSE}" ]; then
  if command -v jq >/dev/null 2>&1 && echo "${RESPONSE}" | jq . >/dev/null 2>&1; then
    echo "${RESPONSE}" | jq .
  else
    echo "${RESPONSE}"
  fi
fi

echo ""
echo "Stream deletion request completed."
