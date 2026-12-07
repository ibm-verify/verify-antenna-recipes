# Step 0 — Prepare IBM Verify, Vault and Docker

## Objective

Prepare an IBM Verify tenant and an appropriately licensed HashiCorp Vault installation for agent lifecycle synchronization. At the end of this step, Vault is running, Verify API credentials are available, the Vault OAuth profile exists, an agent ceiling policy is defined, and the local lab environment file is ready for the transmitter.

**Next:** [Step 1 — Transmitter](../transmitter/README.md). For installation and API concepts, see [official documentation URLs](OFFICIAL_LINKS.md).

## 1. Set up the local directory

Use a local copy of the complete recipe, either from the cloned repository or an extracted copy.

From the repository root, navigate to the Verify–Vault recipe directory. Adjust the path if you extracted the recipe to a different location:

```bash
cd recipes/verify-vault-agent-sync/verify-vault
```

If you want to confirm your current working directory, use:

```bash
pwd
```

From the recipe directory, enter `lab/` and set restrictive default permissions for files created in this terminal:

```bash
cd lab
umask 077
```

Use separate terminals for the Vault server (Terminal 1), lab commands (Terminal 2), and ngrok (Terminal 3, during transmitter setup). Unless stated otherwise, execute the remaining commands from `recipes/verify-vault-agent-sync/verify-vault/lab/` in Terminal 2. If you are already in the `lab/` directory, continue from there.

## 2. Install and verify prerequisites

- Licensed Vault Enterprise with the OAuth resource-server and Agent Registry APIs available on the deployed build. Confirm entitlement/version with your Vault administrator. See https://developer.hashicorp.com/vault/install/enterprise
- IBM Verify tenant with an API client allowed to read the agent information (`readAgents` entitlement); agent creation/status changes and notification webhook setup may require additional administrative privileges. See https://www.ibm.com/docs/en/security-verify?topic=access-creating-api-clients
- Docker Engine/Compose, Python 3, `jq`, OpenSSL, `envsubst` (from `gettext`), `curl`, and ngrok. Node.js is optional for unit tests. See [official links](OFFICIAL_LINKS.md).

Ensure that the required software is installed and available in your environment. Use an installation method appropriate for your operating system. The following Homebrew commands are an optional installation example for macOS users who need these dependencies:

```bash
brew install jq openssl@3 gettext ngrok
```

If needed, add the Homebrew-installed OpenSSL and gettext executables to your `PATH`:

```bash
export PATH="$(brew --prefix openssl@3)/bin:$(brew --prefix gettext)/bin:$PATH"
```

Verify that Python 3, jq, OpenSSL, envsubst, Docker, Docker Compose, curl and ngrok are available. You can use the following commands, or equivalent checks appropriate for your environment. These checks confirm availability rather than prescribe specific software versions.

```bash
python3 --version
jq --version
openssl version
envsubst --version
docker --version
```

Ensure that the Docker engine is running and accessible. If you need to check connectivity to the Docker engine, use:

```bash
docker info
```

Check that Docker Compose is available:

```bash
docker compose version
```

If you need to troubleshoot Docker connectivity or verify the selected context, use:

```bash
docker context ls
```

On macOS, `open -a Docker` is one way to start Docker Desktop if it is installed. Existing Antenna 26.03.0 images can be reused.

## 3. Start and check Vault

Install Vault Enterprise, obtain your licensed `vault.hclic`, and add the Vault executable directory to `PATH`. You can reuse an existing compatible Vault instance. If you need to start a new local development instance and no Vault server is running, execute the following commands in Terminal 1:

```bash
cd "/path/to/vault-enterprise-directory"
export VAULT_LICENSE_PATH="$PWD/vault.hclic"
./vault server -dev -dev-root-token-id=root -dev-listen-address=0.0.0.0:8200
```

**Local isolated lab only.** Development mode uses in-memory (`inmem`) storage and a root token; data is lost when the process restarts. The in-memory storage warning is expected for this lab. Keep Vault port 8200 accessible only within the intended private environment. For non-lab deployments, use persistent Raft or Consul storage, TLS and scoped credentials.

If port 8200 is already in use, identify the existing listener before attempting to start another instance. The following is an optional troubleshooting command:

```bash
lsof -nP -iTCP:8200 -sTCP:LISTEN
```

Confirm that the listener belongs to the intended Vault instance before stopping any process. In Terminal 2, from `lab/`, configure the Vault connection and validate its health:

```bash
export VAULT_ADDR="http://127.0.0.1:8200"
export VAULT_TOKEN="<your-lab-Vault-token>"
export VAULT_NAMESPACE=""  # root namespace
vault status
curl --fail-with-body -sS "$VAULT_ADDR/v1/sys/health" | jq '{initialized,sealed,version}'
```

**Expected result:** `initialized=true` and `sealed=false`.

If you check namespaces and `vault namespace list` reports `No namespaces found`, no child namespaces were listed. The root namespace remains available.

## 4. Configure the shared environment file

Open `scripts/00_env.sh` using your preferred text editor. For example, if you use nano:

```bash
nano scripts/00_env.sh
```

Replace the placeholders for `VERIFY_TENANT_HOST` (hostname only), `VERIFY_CLIENT_ID`, `VERIFY_CLIENT_SECRET` and `VAULT_TOKEN` with the values for your environment. Configure `NGROK_URL`, `VAULT_CONFIG_ID` and `VAULT_MOUNT_ACCESSOR` as they become available in the subsequent steps. For the disposable development Vault instance, use `root` as the token only if the server was started with the explicit `-dev-root-token-id=root` option shown above.

`VAULT_ADDR_HOST="http://127.0.0.1:8200"` is used by commands running on the host system; `VAULT_ADDR_FROM_ANTENNA="http://host.docker.internal:8200"` is the Docker receiver's route to host Vault. `VAULT_NAMESPACE=""` targets the root namespace. `VAULT_OAUTH_PROFILE="verify"` is the single profile used throughout. `SUBJECT_FORMAT="opaque"` is the Antenna 26.03.0 compatibility setting for this recipe. Use `scim` only if its compatibility has been separately verified on the actual runtime.

After saving the file, restrict its permissions and load the environment variables into your current shell from `lab/`:

```bash
chmod 600 scripts/00_env.sh
source scripts/00_env.sh
```

Source the file again after making changes or opening a new terminal: use `source scripts/00_env.sh` from `lab/` or `source ./00_env.sh` from `lab/scripts/`.

If you use development-mode Vault, obtain the current `VAULT_CONFIG_ID` by completing Steps 5–6 before updating the file. Restarting Vault resets its in-memory profile and changes the ID. Use the accessor derived from the current Vault profile.

## 5. Obtain IBM Verify metadata and test API credentials

Retrieve the IBM Verify OpenID Connect metadata to obtain the issuer, JWKS URI and token endpoint. Then use the configured API client credentials to request an access token.

From `lab/`, after sourcing the environment file, execute:

```bash
export TENANT="https://$VERIFY_TENANT_HOST"
curl --fail-with-body -sS "$TENANT/oauth2/.well-known/openid-configuration" -o verify-metadata.json
jq -e '.issuer and .jwks_uri and .token_endpoint' verify-metadata.json
export VERIFY_ISSUER="$(jq -er '.issuer' verify-metadata.json)"
export VERIFY_JWKS_URI="$(jq -er '.jwks_uri' verify-metadata.json)"
TOKEN_ENDPOINT="$(jq -er '.token_endpoint' verify-metadata.json)"
curl --fail-with-body -sS "$TOKEN_ENDPOINT" \
  -H 'Content-Type: application/x-www-form-urlencoded' \
  --data-urlencode grant_type=client_credentials \
  --data-urlencode "client_id=$VERIFY_CLIENT_ID" \
  --data-urlencode "client_secret=$VERIFY_CLIENT_SECRET" -o admin-token.json
export ADMIN_ACCESS_TOKEN="$(jq -er '.access_token | select(type=="string" and length>0)' admin-token.json)"
```

**Expected result:** The metadata contains the issuer, JWKS URI and token endpoint, and `ADMIN_ACCESS_TOKEN` contains the returned access token.

Verify separately that the API client has permission to read `/v1.0/Agents` in your tenant. A successful token request confirms authentication, not agent API authorization. Keep local token-response files accessible only to the intended user.

## 6. Configure the OAuth resource server and create or reuse the verify profile

The OAuth resource server activation requirement depends on the Vault Enterprise server version identified in Step 3.

- For Vault Enterprise 2.1.0 and later, skip the activation command and proceed to the OAuth profile configuration.
- For Vault Enterprise 2.0.3 and 2.0.4 (beta), run the following command if activation is required.

For more information, see the [Vault release notes](https://developer.hashicorp.com/vault/docs/updates/release-notes#vault-2-1-0-minor-release).

Activate the Vault OAuth resource server to enable configuration of the IBM Verify OAuth profile:

```bash
curl --fail-with-body -sS -X POST \
  -H "X-Vault-Token: $VAULT_TOKEN" \
  "$VAULT_ADDR/v1/sys/activation-flags/oauth-resource-server/activate"
```

Activation enables the resource server but does not create an OAuth profile. Check whether the `verify` profile already exists. The following request records the response and reports its HTTP status:

```bash
export VAULT_OAUTH_PROFILE="verify"
HTTP_CODE="$(curl -sS -o verify-profile-current.json -w '%{http_code}' \
  -H "X-Vault-Token: $VAULT_TOKEN" \
  "$VAULT_ADDR/v1/sys/config/oauth-resource-server/$VAULT_OAUTH_PROFILE")"
echo "Profile GET HTTP status: $HTTP_CODE"
```

Use the HTTP status to determine the next step:

- `200`: Confirm that `issuer_id` matches `$VERIFY_ISSUER` and proceed to the profile read-back commands.
- `404`: Create the `verify` profile using the following commands.
- Any other status: Investigate the response before proceeding.

An empty `LIST` response such as `{"errors":[]}` does not confirm that a profile exists; use the profile GET response to determine its availability.

```bash
# Run ONLY when the preceding GET returned HTTP 404.
jq -n --arg issuer "$VERIFY_ISSUER" --arg jwks "$VERIFY_JWKS_URI" \
  '{issuer_id:$issuer,use_jwks:true,jwks_uri:$jwks,user_claim:"sub", \
    supported_algorithms:["RS256"],jwt_type:"access_token", \
    optional_authorization_details:false,enabled:true}' > verify-oauth.json
curl --fail-with-body -sS -X POST \
  -H "X-Vault-Token: $VAULT_TOKEN" -H 'Content-Type: application/json' \
  --data-binary @verify-oauth.json \
  "$VAULT_ADDR/v1/sys/config/oauth-resource-server/verify"
```

If Vault reports `duplicate issuer_id ... found in profile ...`, locate the existing profile for the issuer and resolve the configuration before proceeding. Preserve the working profile and avoid creating another profile for the same issuer.

After creating or identifying the profile, retrieve its current configuration, verify the expected issuer and settings, and obtain the configuration ID and mount accessor:

```bash
curl --fail-with-body -sS -H "X-Vault-Token: $VAULT_TOKEN" \
  "$VAULT_ADDR/v1/sys/config/oauth-resource-server/verify" -o verify-profile-current.json
jq -e --arg issuer "$VERIFY_ISSUER" \
  '.data | select(.profile_name=="verify" and .issuer_id==$issuer and .enabled==true and .user_claim=="sub")' \
  verify-profile-current.json
export VAULT_CONFIG_ID="$(jq -er '.data.config_id | select(type=="string" and length>0)' verify-profile-current.json)"
export VAULT_MOUNT_ACCESSOR="oauth-resource-server_root_${VAULT_CONFIG_ID}"
printf 'OAuth profile: %s\nAccessor: %s\n' "$VAULT_OAUTH_PROFILE" "$VAULT_MOUNT_ACCESSOR"
```

**Expected result:** The `verify` profile is enabled, its issuer matches IBM Verify, and the user claim is `sub`. The commands return the current configuration ID and mount accessor. The accessor format shown assumes the root namespace.

Update `VAULT_CONFIG_ID` in `scripts/00_env.sh` using your preferred editor, source the file again, and confirm that the derived accessor matches the value returned above. The end-to-end alias creation test confirms that Vault accepts the accessor.

## 7. Create the agent ceiling policy

The ceiling policy limits an agent's maximum access at runtime; it **does not grant the Antenna receiver permission to provision identities**. Choose an example secret path and ceiling policy name that suit your deployment. This lab uses `verify-agent-ceiling` and the illustrative KV v2 path below; a real secret need not exist just to create the policy.

```bash
cat > ceiling.hcl <<'POLICY'
path "secret-v2/data/verify-agent/example" {
  capabilities = ["read"]
}
POLICY
jq -n --rawfile policy ceiling.hcl '{policy:$policy}' > ceiling.json
curl --fail-with-body -sS -X PUT \
  -H "X-Vault-Token: $VAULT_TOKEN" -H 'Content-Type: application/json' \
  --data-binary @ceiling.json \
  "$VAULT_ADDR/v1/sys/policies/acl/$VAULT_POLICY"
vault policy read "$VAULT_POLICY"
```

Expected: `vault policy read` prints the HCL policy. If it says `Error reading policy named :`, your `VAULT_POLICY` variable is empty: source `scripts/00_env.sh` from `lab/` and retry. For an existing lab that already uses a different ceiling policy, set `VAULT_POLICY` to that existing name consistently in the env file instead of creating a second policy.

## 8. Validate the Vault provisioning credential

The Antenna receiver needs a Vault **provisioning token** to create/update identity entities, identity aliases and Agent Registry registrations. This is different from the agent ceiling policy. A root token can be used in the isolated development lab. For production installations, use a least-privilege identity with suitable create/read/update/delete capabilities. See https://developer.hashicorp.com/vault/docs/concepts/policies and https://developer.hashicorp.com/vault/ai/iam/reference/agent-reg-summary.

Inspect the provisioning token and verify its capabilities for the identity and Agent Registry API paths used by the receiver:

```bash
vault token lookup -format=json | jq '.data | {display_name,policies,ttl,renewable,type}'
vault token capabilities identity/entity
vault token capabilities identity/entity-alias
vault token capabilities identity/entity/name/test-agent
vault token capabilities identity/entity/id/test-id
vault token capabilities agent-registry/register
vault token capabilities agent-registry/registration/entity-id/test-id
vault token capabilities agent-registry/registration/id/test-id
```

**Expected result:** The provisioning token has the capabilities required to manage the identity and Agent Registry resources. These checks inspect permissions; the lifecycle test validates actual resource creation and updates. Ensure that `VAULT_ADDR_FROM_ANTENNA` is reachable from the receiver container as well as validating Vault connectivity from the host.

## 9. Preparation checks

Reload the shared environment configuration and verify the Vault connection, ceiling policy, OAuth profile settings and mount accessor before configuring the transmitter:

```bash
source scripts/00_env.sh
printf 'Vault address: %s\nVault policy: %s\nOAuth profile: %s\nMount accessor: %s\nSubject format: %s\n' \
  "$VAULT_ADDR" "$VAULT_POLICY" "$VAULT_OAUTH_PROFILE" "$VAULT_MOUNT_ACCESSOR" "$SUBJECT_FORMAT"
vault policy read "$VAULT_POLICY"
curl --fail-with-body -sS "$VAULT_ADDR/v1/sys/health" | jq '{initialized,sealed,version}'
```

**Expected result:** All displayed configuration values are populated, the subject format is `opaque`, the ceiling policy is readable, and Vault is initialized and unsealed. Proceed after the OAuth profile retrieval in Step 6 and the preparation checks have completed successfully.

**Continue to:** [Step 1 — Configure the transmitter](../transmitter/README.md).
