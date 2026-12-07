# Step 3 — Test Verify → Vault synchronization end to end

**Back:** [Receiver setup](../vault-receiver/README.md) · **Start:** [Recipe README](../README.md)

In Terminal 2, work from `recipes/verify-vault-agent-sync/verify-vault/lab` and load the environment by sourcing `scripts/00_env.sh`. Begin with a **synthetic notification** to validate event processing independently of the webhook subscription. Then validate the **real Verify webhook** without synthetic calls to confirm automatic end-to-end synchronization.

## Validate Vault synchronization from the CLI

Validate synchronization using a **targeted lookup by Vault entity UUID**. Broad listing commands such as `vault list agent-registry` are optional diagnostics; an empty list may indicate that the path returns no enumerable keys.

For a read-only validation of the entity and its registration, run the following command from `lab/` once the agent has been synchronized:

```bash
bash scripts/validate_vault_sync.sh '<Verify-Agent-ID>'
```

This prints the matched entity and the registration by its **Vault entity UUID**, or exits with a failure. It does not create, update or delete Vault objects.

To inspect the synchronized objects individually, use the IBM Verify Agent ID (`AGENT_ID`) and run the following commands from `lab/`:

```bash
source scripts/00_env.sh
: "${AGENT_ID:?Set AGENT_ID to the IBM Verify agent UUID}"
vault read -format=json "identity/entity/name/verify-agent-$AGENT_ID" > synced-entity.json
export VAULT_ENTITY_ID="$(jq -er '.data.id' synced-entity.json)"
jq '.data | {id,name,disabled,metadata,aliases}' synced-entity.json
vault read -format=json "agent-registry/registration/entity-id/$VAULT_ENTITY_ID" > synced-registration.json
jq '.data' synced-registration.json
```

**Pass criteria:** the entity is named `verify-agent-$AGENT_ID`; its UUID is captured in `VAULT_ENTITY_ID`; its alias uses the expected Verify OAuth client and accessor; and the registration lookup succeeds with matching `entity_id` and ceiling policy. The Vault entity UUID is distinct from the Verify Agent ID. Verify both the entity and its registration.

The following commands are **optional** listing diagnostics:

```bash
vault list identity/entity/id
vault list agent-registry/registration/id
vault list agent-registry/registration/display-name
```

If `vault list agent-registry/...` prints `No value found`, use the **targeted registration lookup** above. A direct registration lookup returning 404 indicates that the registration was not found; inspect the receiver registration API call and recent logs. For a 403 response, check token permissions. Use the entity-ID registration endpoint for validation rather than an arbitrary `agent-registry/registration/<name>` path.

For additional troubleshooting, use the following command to inspect the raw HTTP response body and status:

```bash
curl -sS -w '\nHTTP %{http_code}\n' \
  -H "X-Vault-Token: $VAULT_TOKEN" \
  "$VAULT_ADDR/v1/agent-registry/registration/entity-id/$VAULT_ENTITY_ID"
```

After suspension, the same entity UUID should be `disabled=true` and registration lookup should return not-found. After reactivation, the entity UUID should remain unchanged, `disabled=false`, and registration lookup should succeed again.


## Create/select an agent with an eligible OAuth association

### 14. Create a dedicated agent and actor client

In Terminal 2, confirm that the access token obtained in Step 5 of the [preparation guide](00_PREPARE.md) is still valid. Create a dedicated agent using the following commands. If the intended agent and client already exist, follow the existing-agent route below instead.

```bash
cat > agent-create.json <<'JSON'
{"schemas":["urn:ietf:params:scim:schemas:core:ibm:2.0:Agent"],"displayName":"Course Assistant Sync Lab","description":"Dedicated Verify to Vault synchronization lab","tags":["vault-sync-lab"]}
JSON
curl --fail-with-body -sS -X POST \
 "$TENANT$VERIFY_AGENT_API_PATH" \
 -H "Authorization: Bearer $ADMIN_ACCESS_TOKEN" \
 -H 'Accept: application/scim+json' -H 'Content-Type: application/scim+json' \
 --data-binary @agent-create.json -o agent-created.json &&
AGENT_ID=$(jq -er '.id | select(type=="string" and length>0)' agent-created.json) &&
export AGENT_ID
jq '{id,displayName,status}' agent-created.json
```

Create the OAuth actor application using dynamic client registration (DCR). The administrative credential must be authorized to use DCR.

```bash
cat > actor-create.json <<'JSON'
{"client_name":"Course Assistant Sync Lab Actor","grant_types":["client_credentials"],"response_types":[],"token_endpoint_auth_method":"client_secret_post"}
JSON
curl --fail-with-body -sS -X POST "$TENANT/oauth2/register" \
 -H "Authorization: Bearer $ADMIN_ACCESS_TOKEN" -H 'Content-Type: application/json' \
 --data-binary @actor-create.json -o actor-created.json &&
ACTOR_CLIENT_ID=$(jq -er '.client_id | select(type=="string" and length>0)' actor-created.json) &&
export ACTOR_CLIENT_ID
chmod 600 actor-created.json
```

In Verify Admin Console:

1. Open **Identities → AI agents → Course Assistant Sync Lab**.
2. Edit the agent and open **Identity & authentication**.
3. Select `Course Assistant Sync Lab Actor` as its OAuth identity application and save.
4. Reopen and confirm the association.

If the UI labels differ in your tenant, use the corresponding agent/application association view. Configure `oauthClients` through the supported association mechanism; it is a computed property rather than an agent creation input.

Retrieve the agent and confirm that the selected OAuth client has the required `agent_id` purpose:

```bash
curl --fail-with-body -sS \
 "$TENANT$VERIFY_AGENT_API_PATH/$AGENT_ID" \
 -H "Authorization: Bearer $ADMIN_ACCESS_TOKEN" \
 -H 'Accept: application/scim+json' -o agent-current.json
jq '{id,status,oauthClients}' agent-current.json
jq -e --arg client "$ACTOR_CLIENT_ID" \
 'any(.oauthClients[]?; .clientId==$client and ((.purposes // []) | index("agent_id") != null))' \
 agent-current.json
```

**Expected result:** `true`. The response must include `purposes:["agent_id"]` on the selected client. If purposes are absent, configure the association using the supported Verify mechanism and retrieve the agent again. Provisioning requires purpose metadata to be available through the Verify API.

Proceed only after the association check succeeds. For an ACTIVE agent with omitted purposes, the receiver reports `Association purpose unavailable` before making Vault changes; it does not deprovision the agent based on missing purpose data. Exactly one eligible association is supported. Confirm the purpose using the agent response, as raw client strings in audit feedback do not establish eligibility. Check the current agent status and complete any required review before activation.

**Existing-agent route:** skip POST creation and DCR if the intended agent and client already exist. A 409 conflict response does not contain the existing ID; obtain the IDs from the existing resources instead of running `export AGENT_ID=$(jq ...)` against the error response. Set both IDs using your existing resources:

```bash
export AGENT_ID="<YOUR_VERIFY_AGENT_ID>"
export ACTOR_CLIENT_ID="<YOUR_ACTOR_CLIENT_ID>"
```

Retrieve the selected agent and confirm its display name and OAuth association using the same GET and association checks above. Select a dedicated agent whose Vault entity has no unrelated policy configuration, because the handler clears directly assigned entity policies and uses the registration ceiling policy instead.


## Activate, verify initial registration

### 15. Activate and test initial synchronization

Activate the dedicated agent through the authorized Verify UI or reviewer workflow. Retrieve the agent to confirm that its status is ACTIVE:

```bash
curl --fail-with-body -sS \
 "$TENANT$VERIFY_AGENT_API_PATH/$AGENT_ID" \
 -H "Authorization: Bearer $ADMIN_ACCESS_TOKEN" \
 -H 'Accept: application/scim+json' -o agent-current.json
jq -e '.status=="ACTIVE"' agent-current.json
```

To validate event processing independently of the webhook subscription, send a synthetic management notification:

```bash
bash scripts/send_test_modification.sh
```

The notification contains the actual Agent ID. The receiver retrieves the current agent state from Verify, so activation and OAuth association checks still apply. Successful HTTP ingestion confirms notification acceptance; use the Vault checks below to validate synchronization.

Allow at least one polling interval (start with 30 seconds), then inspect the Antenna logs and retrieve the synchronized Vault entity:

```bash
sleep 30
docker compose logs --since=5m antenna-transmitter antenna-receiver
vault read -format=json "identity/entity/name/verify-agent-$AGENT_ID" \
 > synced-entity.json
```

After the entity lookup succeeds, retrieve its Vault UUID and the corresponding Agent Registry registration:

```bash
export VAULT_ENTITY_ID=$(jq -er '.data.id' synced-entity.json)
jq '.data | {id,name,disabled,policies,metadata,aliases}' synced-entity.json
vault read -format=json \
 "agent-registry/registration/entity-id/$VAULT_ENTITY_ID" \
 > synced-registration.json
jq '.data' synced-registration.json
```

**Pass criteria:**

- Entity name `verify-agent-<Verify Agent ID>`, with `disabled=false`.
- Alias name equals `ACTOR_CLIENT_ID`; mount accessor equals `VAULT_MOUNT_ACCESSOR`.
- Registration `entity_id` equals the **Vault entity UUID**, not the Verify UUID.
- Registration has the expected ceiling policy and `optional_authorization_details=false`.
- Direct entity policies are empty; the ceiling lives on the registration.

Optional registry listing for diagnostics (use the targeted registration lookup for the synchronization result):

```bash
vault list agent-registry/registration/display-name
```

If aliases are empty or the registration is missing, resolve the issue before proceeding. Inspect receiver HTTP errors, the profile accessor and the purpose-aware association. Confirm both the entity and its registration.


## Modification → suspension → reactivation

### 16. Test the agent modification notification

Edit the agent description in Verify, for example to `Updated Verify Vault lab description`, and save. For synthetic-only testing, run the synthetic script again after the real change. For automatic webhook testing, rely on the Verify notification without running the synthetic script. Use the following commands to validate the resulting registration and entity:

```bash
sleep 30
vault read -format=json \
 "agent-registry/registration/entity-id/$VAULT_ENTITY_ID" \
 > modified-registration.json
jq '.data | {entity_id,display_name,description}' modified-registration.json
vault read -format=json "identity/entity/name/verify-agent-$AGENT_ID" \
 | jq '.data | {id,disabled}'
```

**Expected result:** The description is updated and the Vault entity UUID is unchanged. A display-name change updates the registration without renaming the stable entity.

For the **real webhook** event, inspect the notification received by ngrok. The following example shows `data.modified` as a JSON string containing attribute-keyed objects:

```json
"modified":"[{\"status\":{\"new\":\"ACTIVE\",\"old\":\"SUSPENDED\"}},{\"oauthClients\":{\"new\":[\"<client-ID>\"],\"old\":null}}]"
```

The transmitter mapper parses the string and emits replace operations using each new value. It also accepts an already parsed attribute-keyed object or a supported array form. The resource ID is obtained from data.id/data.agentId/data.agentid, and txn from the source txn or audit ID. Confirm that the target tenant sends a supported notification format.

The expected transformed modification contains:

```json
{
  "txn":"<source-transaction-or-audit-ID>",
  "sub_id":{"format":"opaque","id":"<Verify-Agent-ID>","uri":"/Agents/<Verify-Agent-ID>"},
  "events":{
    "urn:ietf:params:scim:event:prov:patch:full":{
      "data":{
        "schemas":["urn:ietf:params:scim:api:messages:2.0:PatchOp"],
        "Operations":[{"op":"replace","path":"description","value":"Updated Verify Vault lab description"}]
      }
    }
  }
}
```

Use the available Antenna diagnostics to inspect the decoded, signature-verified SET and confirm that the image accepts the SCIM subject and preserves `txn`. Antenna adds the signed envelope fields. Transport validation is separate from the offline mock tests.


### 17. Suspend and verify entity disablement and registration removal

Set the agent to **SUSPENDED** through the authorized Verify UI. Confirm its status using the GET from Step 15, changing the jq check to `.status=="SUSPENDED"`.

For synthetic-only testing, send the notification after changing the agent status:

```bash
bash scripts/send_test_modification.sh
```

For automatic webhook testing, rely on the Verify notification instead. After one polling interval, verify the entity and registration:

```bash
sleep 30
vault read -format=json "identity/entity/id/$VAULT_ENTITY_ID" \
 | jq '.data | {id,disabled,metadata,aliases}'
curl -sS --max-time 20 -o registration-after-suspend.json \
 -w '%{http_code}\n' -H "X-Vault-Token: $VAULT_TOKEN" \
 "$VAULT_ADDR/v1/agent-registry/registration/entity-id/$VAULT_ENTITY_ID"
```

**Expected result:** The entity retains the same UUID and alias, with `disabled=true`. The registration lookup returns an explicit not-found response, normally 404. Treat a 401/403, timeout or 5xx response as a failed validation.

The receiver disables the entity before deleting the registration. Recover or retry if either operation fails. This test validates the Vault entity and registration lifecycle; revocation of previously issued runtime tokens or external sessions is outside its scope.


### 18. Reactivate and test repeat delivery

Reactivate the same agent with the same associated client. For synthetic-only testing, run the script once more. Allow time for processing, then verify the entity and registration:

```bash
vault read -format=json "identity/entity/id/$VAULT_ENTITY_ID" \
 | jq '.data | {id,disabled,aliases}'
vault read "agent-registry/registration/entity-id/$VAULT_ENTITY_ID"
```

**Expected result:** The entity retains the same UUID, with `disabled=false`, and the registration is recreated. The registration ID may change because the registration was removed during suspension.

To validate repeat reconciliation, send another synthetic notification without changing Verify state and retrieve the objects again. Confirm that no additional entity or registration is created. To test duplicate delivery, replay the same captured management request in the isolated lab and confirm the same result; the synthetic script generates a new transaction on each run.


## 19. Complete automatic end-to-end testing

To validate automatic end-to-end delivery, repeat the following actions in Verify without sending any synthetic notifications:

| Verify action | Check |
|---|---|
| Description or name update | Real webhook, patch transformation and updated registration |
| Suspension | Real webhook, disabled entity and absent registration |
| Reactivation | Real webhook, same entity enabled and registration recreated |

Correlate the agent ID and transaction/event ID across Verify webhook delivery, transmitter processing, receiver processing and the final Vault reads. A successful webhook connection test or synthetic smoke test validates only part of this flow.

**Known limitations:** UI-only OAuth association changes may call appAccess APIs without emitting an agent modified event. Configure the association before initial activation. Validate association-only edits separately; if no notification is emitted, automatic synchronization for that change is not covered. Hard deletion, multiple eligible clients, alias rotation, guaranteed ordering and reconciliation after missed events are outside the scope of this recipe.


## 20. Troubleshooting, restart and cleanup

| Symptom | Next check |
|---|---|
| Vault license error | License file, valid Enterprise build and `VAULT_LICENSE_PATH` |
| OAuth/Agent Registry API 404 | Build/feature entitlement and correct API path |
| Local metadata fails | Antenna configuration and startup logs |
| Public metadata fails only | ngrok forwarding and unchanged public URL |
| Verify GET 401/403 | Token expiry and agent-read permission |
| Verify GET 404/406 | Agent endpoint, Agent ID and SCIM Accept header |
| Receiver cannot reach Vault | Host listener, `host.docker.internal`, container-to-host routing and port 8200 |
| No SCIM event | Audit filter, actual `data.modified`/ID shape and webhook selection |
| No polling/delivery | Existing stream configuration and subscription to both SCIM event types |
| Multiple eligible clients/stale alias error | Dedicated one-client agent; rotation requires reconciliation |

To investigate a processing or delivery issue, inspect recent transmitter and receiver logs:

```bash
docker compose logs --since=10m antenna-transmitter antenna-receiver
```

After updating handler templates or environment settings using your preferred text editor, render the configuration and recreate the containers:

```bash
bash scripts/03_render_templates.sh
docker compose up -d --force-recreate
```

Retain the existing certificates for ordinary retries. If the ngrok URL changes, render the Antenna configuration again, update the webhook and migrate or recreate the stream using supported management operations with the new metadata URL. If development Vault restarts, repeat Steps 6–7 of the preparation guide, update the accessor, render the configuration again and reconcile the agent.

To stop the Antenna services for this lab:

```bash
docker compose down
```

Retain the database and key directories while troubleshooting. When testing is complete, disable the lab webhook, retire the test stream using supported management operations, and stop ngrok in Terminal 3. Stop development Vault when its in-memory state is no longer required.

## Record test results

Record the installed Vault and Antenna versions, configured subject format, Verify webhook delivery result, receiver stream status and Vault API results for each lifecycle test. Confirm the actual OAuth association purpose and ingress authentication before completing deployment validation.


## Deployment validation checklist

- [ ] Vault API/license/feature compatibility established on installed build.
- [ ] Verify GET shows `status=ACTIVE` and eligible `oauthClients[].purposes` containing `agent_id`.
- [ ] Transmitter receives **real** webhook; receiver receives event via signed poll stream.
- [ ] Entity ID stable, alias is expected client ID, registry refers to Vault UUID, ceiling policy matches.
- [ ] Real modification updates registry; suspend disables entity/removes registration; reactivate keeps Vault UUID.
- [ ] Document exact Antenna version and whether SCIM subjects work without lab-only opaque mode.
- [ ] Security reviewed: no public Vault/receiver management endpoints or root credential in production.

**Operating scope:** The handler processes lifecycle notifications for agents with one eligible OAuth association. Bulk backfill, alias rotation and runtime secret access require separate workflows.
