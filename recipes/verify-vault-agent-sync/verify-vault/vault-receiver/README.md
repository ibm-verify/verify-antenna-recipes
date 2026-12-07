# Step 2 — HashiCorp Vault receiver recipe

**Back:** [Transmitter](../transmitter/README.md) · **Next:** [Lifecycle test](../docs/03_TEST_AND_TROUBLESHOOT.md)

## Purpose

The Antenna receiver subscribes to the transmitter's polling stream for SCIM create and patch notifications and invokes [vault_agent_registry_action.js](configs/js/vault_agent_registry_action.js). The handler retrieves the current agent information from IBM Verify and uses it to reconcile the corresponding Vault identity and registration, including when notification payloads contain incomplete information.

| Verify state | Vault action |
|---|---|
| ACTIVE + exactly one OAuth association with `agent_id` purpose | Create/update entity, OAuth alias and registry record |
| SUSPENDED / other non-ACTIVE or no eligible association | Disable existing entity, delete registration; keep alias |
| ACTIVE again with same eligible client | Re-enable same entity and re-register |
| ACTIVE but purpose metadata missing | **Error; no deprovisioning based on missing data** |

The synchronization uses three distinct identifiers: the entity name (`verify-agent-<Verify Agent ID>`), the alias (**associated OAuth client ID** bound to the actual Vault OAuth profile accessor), and the Vault entity UUID used for registration. The recipe supports one eligible OAuth association per agent. Changes to the associated client ID require additional reconciliation design.

## Required Vault access

- Correct licensed Vault build, feature activation and OAuth profile: https://developer.hashicorp.com/vault/ai/iam/setup-agent
- Agent Registry endpoints: https://developer.hashicorp.com/vault/ai/iam/reference/agent-reg-summary
- ACL policy design: https://developer.hashicorp.com/vault/docs/concepts/policies
- Entity API: https://developer.hashicorp.com/vault/api-docs/secret/identity/entity
- Alias API: https://developer.hashicorp.com/vault/api-docs/secret/identity/entity-alias

**Production permission design:** Use a dedicated provisioning identity with short-lived or securely managed credentials, scoped to identity entity and alias operations, `agent-registry` operations, and the relevant Vault namespace. The supplied `VAULT_TOKEN=root` configuration is for local development mode only. The registration ceiling policy defines a separate permission boundary and does not grant permissions to the synchronization writer.

## Receiver configuration

The receiver configuration is generated during [Step 1 — Transmitter](../transmitter/README.md) using the following files:

- `../lab/configs/receiver/configs/receiver.yml.template` defines the subscription to both event types and invokes `@js/vault_agent_registry_action.js`.
- `../lab/configs/receiver/configs/custom_events.yml.template` registers the custom events.
- `../lab/scripts/00_env.sh` supplies the Verify API client, Vault address, token, namespace, accessor, policy and subject format.

The receiver uses the rendered configuration in `../lab/deploying/receiver`.

## Configure receiver connectivity and stream

### 1. Verify local, public and Vault connectivity

Execute the lab commands in Terminal 2 from `recipes/verify-vault-agent-sync/verify-vault/lab/`, using the environment configured in the preceding steps. If you are already in the `lab/` directory, continue from there.

Verify that the transmitter's SSF configuration is accessible through both its local endpoint and the public ngrok URL.

```bash
curl --fail-with-body -sk --max-time 20 \
 https://localhost:9044/.well-known/ssf-configuration \
 -o antenna-local-metadata.json
jq . antenna-local-metadata.json
curl --fail-with-body -sS --max-time 20 \
 "$NGROK_URL/.well-known/ssf-configuration" \
 -o antenna-public-metadata.json
jq . antenna-public-metadata.json
```

**Expected result:** Both endpoints return metadata JSON using the public URL and advertising the two SCIM event types. If the local request fails, check the Antenna startup and configuration. If only the public request fails, check the ngrok tunnel and routing.

Verify that the receiver container can reach Vault by requesting the Vault health endpoint:

```bash
docker compose exec antenna-receiver sh -c \
 'curl -sS --max-time 10 http://host.docker.internal:8200/v1/sys/health'
```

**Expected result:** The health response indicates that Vault is initialized and unsealed. If the container image does not provide a shell or curl, use the result of the receiver's Vault request in Step 15 of the [lifecycle test](../docs/03_TEST_AND_TROUBLESHOOT.md) to verify connectivity. For DNS errors, timeouts or connection refusals, check the container-to-host routing and Vault listener before proceeding. A successful `vault status` on the host verifies host connectivity only.

The `-k` option is used only for the local Antenna listeners with self-signed certificates. The public ngrok HTTPS endpoint uses its public certificate.

### 2. Create receiver subscription

Create the polling subscription for both SCIM event types and inspect the receiver logs. If a subscription already exists, verify its requested event types and use the supported receiver-management API to update it if required. For a new subscription, execute the following commands from `lab/`:

```bash
bash scripts/create_scim_stream.sh
docker compose logs --tail=100 antenna-receiver
```

**Expected result:** The management request succeeds and polling is established. The script saves `receiver-stream-scim.json` and requests:

```text
urn:ietf:params:scim:event:prov:create:full
urn:ietf:params:scim:event:prov:patch:full
```

Maintain a single subscription requesting both SCIM event types. Keep the receiver-management endpoint local to the lab and outside the ngrok tunnel.

## Verification checkpoint

Check the service status and receiver logs to confirm that the polling subscription is established.

```bash
docker compose ps
docker compose logs --tail=100 antenna-receiver
```

**Expected result:** The receiver is configured to receive signed SETs through the polling subscription. Keep `https://localhost:9043/mgmt/v2.0/receivers/config` accessible only within the local lab, not on the public internet. Stream registration confirms delivery readiness; verify successful Vault identity and registration changes using the lifecycle test in the next guide.

**Continue to:** [Step 3 — lifecycle test](../docs/03_TEST_AND_TROUBLESHOOT.md).
