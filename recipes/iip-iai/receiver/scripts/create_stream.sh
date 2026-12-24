#!/bin/bash
set -euo pipefail

# -----------------------------------------------------------------------------
# create_stream.sh
#
# Registers an SSF stream with the Antenna Receiver and Transmitter.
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
else
  echo "Warning: .env file not found. Using environment variables."
fi

# Stream name parameter (defaults to "stream1" if not provided)
STREAM_NAME="${1:-stream1}"

# Configuration with defaults / fallback from .env
CLIENT_ID="${AIS_IDP_CLIENT_ID:-${CLIENT_ID:-}}"
CLIENT_SECRET="${AIS_IDP_CLIENT_SECRET:-${CLIENT_SECRET:-}}"
OIDC_METADATA_URL="${AIS_IDP_DISCOVERY_URI:-${OIDC_METADATA_URL:-}}"
RECEIVER_HOSTNAME="${RECEIVER_HOSTNAME:-localhost}"
RECEIVER_PORT="${RECEIVER_PORT:-9043}"
TRANSMITTER_METADATA_URL="${TRANSMITTER_METADATA_URL:-https://antenna-transmitter:9044/.well-known/ssf-configuration}"

# Validation
if [ -z "${CLIENT_ID}" ] || [ -z "${CLIENT_SECRET}" ]; then
  echo "Error: AIS_IDP_CLIENT_ID (or CLIENT_ID) and AIS_IDP_CLIENT_SECRET (or CLIENT_SECRET) must be set in .env or environment."
  exit 1
fi

if [ -z "${OIDC_METADATA_URL}" ]; then
  echo "Error: AIS_IDP_DISCOVERY_URI (or OIDC_METADATA_URL) must be set in .env or environment."
  exit 1
fi

payload=$(cat <<EOF
{
	"name": "$STREAM_NAME",
	"metadataUrl": "$TRANSMITTER_METADATA_URL",
	"authorizationScheme": {
		"type": "urn:ietf:rfc:6749",
		"attributes": {
			"grantType": "client_credentials",
			"clientId": "$CLIENT_ID",
			"clientSecret": "$CLIENT_SECRET",
			"clientAuthenticationMethod": "client_secret_post",
			"discoveryURI": "$OIDC_METADATA_URL"
		}
	},
	"ssfStream": {
		"delivery": {
			"method": "urn:ietf:rfc:8936"
		},
		"events_requested": [
			"urn:ibm:agent:unregistered_agent",
			"urn:ibm:agent:anomalous_access",
			"urn:ibm:agent:invalid_owner",
			"https://schemas.openid.net/secevent/risc/event-type/credential-compromise",
			"https://schemas.openid.net/secevent/caep/event-type/risk-level-change"
		]
	}
}
EOF
)

echo "Registering stream '${STREAM_NAME}' with receiver at https://${RECEIVER_HOSTNAME}:${RECEIVER_PORT}..."
echo "Executing:"
echo "curl -k --request POST \\"
echo "  --url \"https://${RECEIVER_HOSTNAME}:${RECEIVER_PORT}/mgmt/v2.0/receivers/config\" \\"
echo "  --header 'Content-Type: application/json' \\"
echo "  --data '${payload}'"
echo ""

curl -k --request POST \
  --url "https://${RECEIVER_HOSTNAME}:${RECEIVER_PORT}/mgmt/v2.0/receivers/config" \
  --header 'Content-Type: application/json' \
  --data "$payload"

echo ""
echo "Stream registration request completed."
