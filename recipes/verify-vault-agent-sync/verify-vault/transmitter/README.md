# Step 1 — IBM Verify Agent Identity transmitter recipe

**Back:** [Preparation](../docs/00_PREPARE.md) · **Next:** [Vault receiver](../vault-receiver/README.md)

## Purpose

The Verify tenant emits successful `ai_agent` management notifications. The Antenna HTTP push source passes these to [verify_agent_registry_mapper.js](configs/js/verify_agent_registry_mapper.js), producing SCIM `create:full` or `patch:full` events. A signed SSF polling stream subsequently delivers them to the receiver.

## Prerequisites

- Complete [Step 0 — Preparation](../docs/00_PREPARE.md), including the IBM Verify API credentials, Vault OAuth profile and software prerequisites.
- Ensure Docker with Compose and ngrok are available. ngrok provides HTTPS connectivity from the cloud Verify tenant to the local Antenna transmitter.
- Ensure the Verify API client has read access to `/v1.0/Agents` (confirm the path for your tenant) and that you have administrative access to configure notification webhooks.
- This recipe uses the Docker deployment supplied in `../lab`. For an alternative deployment, see the [official Antenna transmitter container deployment](https://github.com/ibm-verify/verify-antenna-recipes/tree/main/deploying/transmitter/container-runtime).

Unless stated otherwise, execute the lab commands in Terminal 2 from `recipes/verify-vault-agent-sync/verify-vault/lab/`, as described in Step 0. If you are already in the `lab/` directory, continue from there.

## Transmitter mapping and configuration

- Source ID: `push_src_1`, `http_push`, mapper: `@js/verify_agent_registry_mapper.js`.
- Event types: `urn:ietf:params:scim:event:prov:create:full` and `urn:ietf:params:scim:event:prov:patch:full`.
- The transmitter configuration template is `../lab/configs/transmitter/configs/transmitter.yml.template` and custom events are in `../lab/configs/transmitter/configs/custom_events.yml.template`.
- Configure the lab environment and run the supplied scripts to generate the active `deploying/transmitter` configuration and certificates. The rendering step prepares the JavaScript mapper with the configured environment values.

## Start HTTPS tunnel and deploy Antenna

### 1. Start ngrok

Create a public HTTPS endpoint so that the IBM Verify cloud tenant can deliver notifications to the local Antenna transmitter. The ngrok tunnel forwards requests to the transmitter on port 9044; Vault is not the tunnel destination.

Obtain your ngrok account authtoken and execute the following commands in **Terminal 3** to configure ngrok and start the tunnel:

```bash
ngrok config add-authtoken '<your-ngrok-authtoken>'
ngrok http https://localhost:9044
```

Keep the tunnel running throughout the lab. The ngrok output displays the public HTTPS forwarding URL, for example:

```text
Forwarding  https://example.ngrok-free.app -> https://localhost:9044
```

Use the public HTTPS URL shown on the left of the forwarding line (for example, `https://example.ngrok-free.app`) as the base URL for the integration environment, without any additional path. Upstream errors may occur until Antenna starts.

### 2. Configure integration environment

In Terminal 2, open `scripts/00_env.sh` using your preferred text editor. For example, if you use nano:

```bash
nano scripts/00_env.sh
```

Update the ngrok URL and review the IBM Verify and Vault settings using the configuration and outputs from the preceding steps. Retain the values already configured during preparation where they match the settings below.

| Setting | Enter |
|---|---|
| `NGROK_URL` | Public HTTPS URL from Terminal 3, no trailing slash |
| `VERIFY_TENANT_HOST` | Tenant hostname only |
| `VERIFY_CLIENT_ID` / `VERIFY_CLIENT_SECRET` | API credential from Step 5 |
| `VERIFY_AGENT_API_PATH` | Confirmed path, initially `/v1.0/Agents` |
| `VAULT_ADDR_HOST` | `http://127.0.0.1:8200` |
| `VAULT_ADDR_FROM_ANTENNA` | `http://host.docker.internal:8200` for this lab |
| `VAULT_TOKEN` | `root` |
| `VAULT_NAMESPACE` | Empty string |
| `VAULT_POLICY` | `verify-agent-ceiling` |
| `VAULT_OAUTH_PROFILE` | `verify` |
| `VAULT_CONFIG_ID` | `config_id` returned by the live Vault profile read |
| `VAULT_MOUNT_ACCESSOR` | Exact accessor derived in Step 6 |
| `VAULT_AGENT_REGISTRY_CEILING_FIELD` | `ceiling_policies` (confirm against the installed Vault API) |

For this Antenna 26.03.0 lab, use **`SUBJECT_FORMAT="opaque"`** consistently in both handlers and the stream configuration throughout testing. This compatibility mode is required for the lab configuration; validate the standards-based SCIM format independently before switching.

Retain the supplied values for `PATCH_EVENT`, `CREATE_EVENT`, container names and ports. Use valid shell quoting for literal credential values; the renderer applies the required JavaScript escaping.

Save the environment file and execute the following commands to set its permissions, load the configuration and display the selected integration values:

```bash
chmod 600 scripts/00_env.sh
source scripts/00_env.sh
export TENANT="https://$VERIFY_TENANT_HOST"
printf '%s\n' "$NGROK_URL" "$VAULT_ADDR" "$VAULT_MOUNT_ACCESSOR"
```

**Expected result:** The output displays the configured ngrok URL, Vault address and mount accessor, with no `CHANGEME` placeholders.

### 3. Generate certificates and start Antenna

Generate the TLS and signing certificates, render the configuration templates, and deploy the dedicated Antenna transmitter and receiver containers.

Before deploying, ensure that the required ports and container names are available. The following command can be used to check for existing containers and their port mappings:

```bash
docker ps -a --filter name=verify-vault-agent-registry \
 --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
```

If a stopped container already uses one of the required names, rename it before deploying. For example, to rename an existing stopped transmitter container:

```bash
docker rename verify-vault-agent-registry-transmitter \
 "verify-vault-agent-registry-transmitter-backup-$(date +%Y%m%d%H%M%S)"
```

Apply the equivalent rename to an existing stopped receiver container if required. For a fresh deployment without conflicting containers, proceed directly to the deployment commands.

From the `recipes/verify-vault-agent-sync/verify-vault/lab/` directory in Terminal 2, execute the following commands to prepare the storage directories, generate certificates, render and validate the Docker Compose configuration, retrieve the images, and start Antenna. The final commands allow time for initialization and display service status and recent logs:

```bash
mkdir -p db-tx db-rx
bash scripts/02_generate_san_certs.sh
bash scripts/03_render_templates.sh
docker compose config --quiet
docker compose pull
docker compose up -d
sleep 60
docker compose ps
docker compose logs --tail=100 antenna-transmitter antenna-receiver
```

**Expected result:** Both services are running and have completed initialization without configuration or initialization errors.

Generate certificates once for this environment and reuse the existing signing keys when retrying event delivery. The renderer creates `docker-compose.yml` and the active `deploying/` configurations, including **`custom_events.yml` for both services**, from the supplied templates. Each custom-event file includes `version: "26.03"`. Antenna requires the SCIM event URIs to be registered in its local catalogue before advertising or handling them. Schema registration does not add SCIM subject support.

The renderer also prepares the active JavaScript files automatically.

**Startup troubleshooting:** If initialization takes longer than expected, review the container logs from the preceding commands.

- On ARM hosts, check for actual image or emulation failures; an architecture warning alone does not indicate a container failure.
- The local SQLite configuration uses one worker per single-partition processing stage to avoid an idle second worker repeatedly reporting no available partition. Partition assignment can take time during startup. If the logs report `partitioner not ready`, allow initialization to finish while preserving the existing state. Look for `is ready` and successful event processing before considering a restart.

## Configure IBM Verify notification webhook

### 4. Create webhook

Configure a notification webhook in the IBM Verify Admin Console to deliver successful agent management events to the Antenna HTTP push source:

1. Open **Integrations → Notification webhooks**.
2. Create/open a dedicated webhook named `Agent_Sync`.
3. Under **Connection details → URLs and authentication**, enter the full destination:

```text
https://<your-ngrok-host>/sources/push_src_1/events
```

4. Add custom header `Content-Type: application/json`.
5. Keep outgoing/incoming transformations unset for this mapper.
6. Select successful agent management notifications for creation and modification. The mapper's modification filter is:

```text
 event_type = management
 data.resource = ai_agent
 data.action = modified
 data.result = success
```

7. Configure webhook authentication consistently with what the transmitter ingress enforces, save and test the connection.

**Before proceeding:** Confirm that the selected notification categories are available in your tenant and that the webhook authentication mechanism matches the Antenna HTTP ingress configuration. Webhook ingress authentication is separate from SSF polling-stream OAuth, which does not protect the webhook ingress. If agent notifications are not yet available, complete the synthetic test in the lifecycle guide, followed by a real notification test.

Open the ngrok inspection interface at `http://localhost:4040/inspect/http` on the host system to confirm that the request reaches `/sources/push_src_1/events`. A connection-test payload such as `{"test":true}` verifies connectivity only; agent provisioning requires a supported management event containing the agent identity.

## Transmitter verification

Verify that the SSF configuration is accessible through both the local transmitter endpoint and the public ngrok URL, and inspect the transmitter logs for initialization or configuration errors. In Terminal 2, execute:

```bash
curl --fail-with-body -sk https://localhost:9044/.well-known/ssf-configuration | jq .
curl --fail-with-body -sS "$NGROK_URL/.well-known/ssf-configuration" | jq .
docker compose logs --tail=100 antenna-transmitter
```

**Expected result:** Both endpoints return SSF metadata advertising the two SCIM event types. The receiver can poll the transmitter after the stream is registered in Step 2. A successful webhook connection test confirms connectivity; validate end-to-end synchronization using the lifecycle tests in the subsequent guide.

IBM webhook help: https://www.ibm.com/docs/en/security-verify?topic=interface-creating-notification-webhook

**Continue to:** [Step 2 — receiver](../vault-receiver/README.md).
