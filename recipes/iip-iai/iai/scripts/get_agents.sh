#!/bin/bash
set -euo pipefail

# -----------------------------------------------------------------------------
# get_agents.sh
#
# Usage: get_agents.sh [agent_id]
#
# 1. Generates an OAuth2 access token using client credentials.
# 2. Makes a GET API call to IBM Agent Identity (IAI / AIS) to retrieve all
#    agents, or a single agent if an agent ID is provided.
#
# Reads configuration from .env in the parent directory (../.env).
# -----------------------------------------------------------------------------

AGENT_ID="${1:-}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/../.env"

if [ -f "${ENV_FILE}" ]; then
  # Load environment variables from .env
  set -a
  # shellcheck source=/dev/null
  source "${ENV_FILE}"
  set +a
else
  echo "Warning: .env file not found at ${ENV_FILE}. Using environment variables."
fi

# Configuration with defaults / fallback
CLIENT_ID="${AIS_IDP_CLIENT_ID:-${CLIENT_ID:-}}"
CLIENT_SECRET="${AIS_IDP_CLIENT_SECRET:-${CLIENT_SECRET:-}}"
SCOPE="${SCOPE:-ibm.iai.manage_all}"
AIS_URL="https://localhost:8436"

# Derive Token URL from TOKEN_URL or AIS_IDP_DISCOVERY_URI
if [ -n "${TOKEN_URL:-}" ]; then
  OAUTH_TOKEN_URL="${TOKEN_URL}"
elif [ -n "${AIS_IDP_DISCOVERY_URI:-}" ]; then
  if [[ "${AIS_IDP_DISCOVERY_URI}" == *"/.well-known/openid-configuration"* ]]; then
    OAUTH_TOKEN_URL="${AIS_IDP_DISCOVERY_URI%/.well-known/openid-configuration}/token"
  elif [[ "${AIS_IDP_DISCOVERY_URI}" == *"/.well-known/"* ]]; then
    OAUTH_TOKEN_URL="${AIS_IDP_DISCOVERY_URI%/.well-known/*}/token"
  else
    OAUTH_TOKEN_URL="${AIS_IDP_DISCOVERY_URI%/}/oauth2/token"
  fi
else
  OAUTH_TOKEN_URL=""
fi

# Validation
if [ -z "${CLIENT_ID}" ] || [ -z "${CLIENT_SECRET}" ]; then
  echo "Error: AIS_IDP_CLIENT_ID and AIS_IDP_CLIENT_SECRET must be set in ${ENV_FILE} or environment."
  exit 1
fi

if [ -z "${OAUTH_TOKEN_URL}" ]; then
  echo "Error: AIS_IDP_DISCOVERY_URI or TOKEN_URL must be set in ${ENV_FILE} or environment."
  exit 1
fi

echo "1. Generating OAuth access token from ${OAUTH_TOKEN_URL}..."
TOKEN_RESPONSE=$(curl -k -s --location "${OAUTH_TOKEN_URL}" \
  --header 'Content-Type: application/x-www-form-urlencoded' \
  --data-urlencode "client_id=${CLIENT_ID}" \
  --data-urlencode "client_secret=${CLIENT_SECRET}" \
  --data-urlencode 'grant_type=client_credentials' \
  --data-urlencode "scope=${SCOPE}")

if command -v jq >/dev/null 2>&1; then
  ACCESS_TOKEN=$(echo "${TOKEN_RESPONSE}" | jq -r '.access_token // empty')
else
  ACCESS_TOKEN=$(echo "${TOKEN_RESPONSE}" | grep -o '"access_token"[ ]*:[ ]*"[^"]*"' | sed -E 's/"access_token"[ ]*:[ ]*"([^"]*)"/\1/')
fi

if [ -z "${ACCESS_TOKEN}" ]; then
  echo "Error: Failed to obtain access token."
  echo "Response: ${TOKEN_RESPONSE}"
  exit 1
fi

echo "Access token generated successfully."
echo ""
if [ -n "${AGENT_ID}" ]; then
  AGENTS_URL="${AIS_URL}/v1.0/Agents/${AGENT_ID}"
  echo "2. Retrieving agent ${AGENT_ID} from ${AGENTS_URL}..."
else
  AGENTS_URL="${AIS_URL}/v1.0/Agents"
  echo "2. Retrieving list of all agents from ${AGENTS_URL}..."
fi

if command -v jq >/dev/null 2>&1; then
  curl -k -s --request GET \
    --url "${AGENTS_URL}" \
    --compressed \
    --header 'Accept: application/scim+json' \
    --header "Authorization: Bearer ${ACCESS_TOKEN}" | jq .
else
  curl -k -s --request GET \
    --url "${AGENTS_URL}" \
    --compressed \
    --header 'Accept: application/scim+json' \
    --header "Authorization: Bearer ${ACCESS_TOKEN}"
fi

echo ""
