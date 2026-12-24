# Protecting agent identities in IBM Agent Identity with IBM Identity Protection

## Introduction

This recipe takes you through setting up IBM Verify Antenna to facilitate the sharing of security events between IBM Identity Protection and IBM Agent Identity.

## Demo Architecture

```mermaid
flowchart LR
    Sim["Simulator"] --> (1) --> AntTx["Antenna Transmitter"]
    AntTx["Antenna Transmitter"] -- (2) --> AntRx["Antenna Receiver"]
    AntRx -- (3) --> IAI["Agent Identity"]
```

- (1) The simulator generates security events in the same format as IBM Identity Protection. Security event is pushed to the Antenna Transmitter's ingestion endpoint. This is converted to a SSF event and put into a signed Security Event Token (SET).

- (2) Security Event Token (SET) pushed to the Antenna Receiver.

- (3) Execute automated risk actions. The Javascript action calls APIs on IBM Agent Identity to suspend the agent, onboard an agent, disable a client, etc...

## Setup instructions

### Step 1: Set up IBM Verify Antenna (Transmitter)

Follow the instructions in [Security Events Simulator for OpenID SSF](../antenna-simulator) recipe to set up the simulator and transmitter. Skip the steps in [Built-in SSF Receiver and Playbook configurations](../antenna-simulator#-built-in-ssf-receiver-and-playbook-configurations) as we will be deploying an Antenna Reciever to sit beside IBM Agent Identity instead.

Stop before [Getting Started (UI Setup)](../antenna-simulator/README.md#️-getting-started-ui-setup), so that we can complete the rest of the set up before running the simulator.

### Step 2: Set up IBM Agent Identity

This step will set up the PostgresDB and IBM Agent Identity containers. The following instructions will run the container with docker compose or podman. For other methods of deployment, see [IBM Agent Identity documentation](https://www.ibm.com/docs/en/agent-identity/1.0.0?topic=deploying).

1. Go to the `iai` directory. e.g. `cd iai`
2. Make a copy of and rename the `dotenv` file to `.env`. e.g. `cp dotenv .env`
3. Open the `.env` file in a text editor and fill in the following:
    - `IAI_ACTIVATION_CODE`: Activation code for IBM Agent Identity.
    - `AIS_IDP_DISCOVERY_URI`: The OIDC discovery endpoint of the identity provider. In this case, you can use the Antenna transmitter's authorization scheme.
    - `AIS_IDP_CLIENT_ID`: The OAuth client ID. Follow the same steps to create another API client in your tenant instead of using the same one as the Antenna transmitter.
    - `AIS_IDP_CLIENT_SECRET`: The OAuth client secret.
4. Start the container with `docker compose up` or `podman compose up`.

Onboard your first AI agent by running the `create_agent` script.

```bash
./scripts/create_agent.sh agent1
```

This script would:
1. Get an access token.
2. Create the agent.
3. Update the agent status to "ACTIVE"

It should return the following message:

```bash
Successfully created and activated agent '<agent-name>'. Agent ID: <agent-id>
```

To retrieve a list of all agents, run the following script:

```bash
./scripts/get_agents.sh
```

You can also retrieve a single agent by providing the agent ID to the `get_agents.sh` script. e.g.

```bash
./scripts/get_agents.sh <agent_id>
```

### Step 3: Set up IBM Verify Antenna (Receiver)

The setup for "Security Events Simulator" uses IBM Verify SaaS as a receiver. For this integration with IBM Agent Identity, you could also use IBM Verify SaaS receiver if your IBM Agent Identity instance is accessible from the public internet. In most cases, IBM Agent Identity will be running on an internal network so we are going to deploy IBM Verify Antenna (receiver) beside it instead.

For the purpose of this recipe we will be following the container runtime deployment using docker/podman, but you can map similar instructions to the other deployment methods as well.

To set up the receiver, follow the instructions in [IBM Verify Antenna Receiver on a Container Runtime](../../deploying/receiver/container-runtime) but stop before `Running the Receiver`.

**While following those instructions, note the following:**

- In the `Configuring TLS for Transmitter Connections` step, use the following openssl commands to generate the `ca-bundle.pem` file.

```bash
openssl s_client -connect localhost:9044 -servername localhost -showcerts </dev/null 2>/dev/null \
  | openssl x509 > configs/keys/ca-bundle.pem

openssl s_client -connect localhost:8436 -servername localhost -showcerts </dev/null 2>/dev/null \
  | openssl x509 >> configs/keys/ca-bundle.pem
```

Run the following command to verify both the Antenna Transmitter and IBM Agent Identity certificates are in the ca-bundle.pem file.

```bash
openssl crl2pkcs7 -nocrl -certfile configs/keys/ca-bundle.pem | openssl pkcs7 -print_certs -noout
```

**After completing the steps and before `Running the Receiver`**

1. Create a new API client in IBM Verify using the instructions provided in the [IBM Verify documentation](https://www.ibm.com/docs/en/security-verify?topic=access-creating-api-clients). This API client will be used to call IBM Agent Identity APIs.

2. Copy the Javascript files in `receiver/js/` to `/deploying/receiver/container-runtime/configs/js/`.

3. Modify the following properties in the Javascript files:
    - TENANT: Your IBM Verify tenant hostname.
    - CLIENT_ID: The API client ID created in the previous step.
    - CLIENT_SECRET: The API client secret created in the previous step.
    - DEFAULT_OWNER: For the `update_agent_owner.js` javascript, update this value to the default user that will own the agent.

4. Open `/deploying/antenna-receiver/configs/receiver.yml` and add or modify the configuration for the risk level change event type under receiver.runtime.action_rules:

```yaml
receiver:
  runtime:
    action_rules:
      - event_type: "https://schemas.openid.net/secevent/caep/event-type/risk-level-change"
        type: javascript
        content: "@js/suspend_agent.js"
      - event_type: "urn:ibm:agent:anomalous_access"
        type: javascript
        content: "@js/suspend_agent.js"
      - event_type: "urn:ibm:agent:unregistered_agent"
        type: javascript
        content: "@js/onboard_agent.js"
      - event_type: "urn:ibm:agent:invalid_owner"
        type: javascript
        content: "@js/update_agent_owner.js"
```

### Step 4: Create stream

To register your receiver with the Antenna Transmitter and establish an SSF event stream:

1. Ensure the `.env` file in the `iai/` directory (or your environment) is configured with your API client credentials (`AIS_IDP_CLIENT_ID`, `AIS_IDP_CLIENT_SECRET`) and OIDC discovery endpoint (`AIS_IDP_DISCOVERY_URI`).

2. Run the [`create_stream.sh`](receiver/scripts/create_stream.sh) script (optionally provide a stream name, which defaults to `stream1`):

```bash
./receiver/scripts/create_stream.sh stream1
```

This script reads your OAuth credentials and endpoints from the `.env` file and sends the stream configuration request to the receiver for the following event types:
- `urn:ibm:agent:unregistered_agent`
- `urn:ibm:agent:anomalous_access`
- `urn:ibm:agent:invalid_owner`
- `https://schemas.openid.net/secevent/risc/event-type/credential-compromise`
- `https://schemas.openid.net/secevent/caep/event-type/risk-level-change`

To retrieve the list of registered streams and verify the receiver configuration, run the [`get_streams.sh`](receiver/scripts/get_streams.sh) script:

```bash
./receiver/scripts/get_streams.sh
```

### Step 5: Run the Security Events Simulator

At this point, all configurations should be done and you are ready to start the Security Events Simulator. Follow the instructions in [Getting Started (UI Setup)](../antenna-simulator/README.md#️-getting-started-ui-setup) to get it up and running.

In the simulator's UI, select a scenario to run. Note that this is a polling setup, so the security event generated by this simulator might take up to 30 seconds to arrive at the Antenna receiver.

## Scenarios

```mermaid
flowchart LR
    RiskDetect["IBM Identity Protection (w/ SSF transmitter)"] -- (1) --> AntRx["Antenna Receiver"]
    AntRx -- (2) --> IAI["Agent Identity"]
```

- (1) Security Event Token (SET) pushed to the Receiver or polled by the Receiver. The polling endpoint on the Transmitter requires an OAuth token. If the Transmitter is Antenna Transmitter and scope validation is enabled, polling requires `ssf.manage` scope (any POST method requires the "manage" scope).

- (2) Execute automated risk actions. The Javascript action calls APIs on IBM Agent Identity to suspend the agent, onboard an agent, disable a client, etc...

### Scenario 1: Shadow agent detected

- Detection: Unregistered agent detected.
- SSF event type: `urn:ibm:agent:unregistered_agent`
- Action: Onboard the agent (`onboard_agent.js`).

From the simulator UI, select the "Shadow agent detected" scenario. Input a new unique display name of the agent to be created. After executing the scenario, use the `get_agents.sh` script to check the latest status of the agent. The agent should exist in the agent registry now and the staus should be "ACTIVE".

### Scenario 2: Anomalous Asset Access

- Detection: Agent accessing (or attempting to access) an asset that it should not be doing.
- SSF event type: `urn:ibm:agent:anomalous_access`
- Action: Update the agent status to "suspended" (`suspend_agent.js`).

From the simulator UI, select the "Anomalous Asset Access" scenario. Input the ID of that agent created earlier or use the `create_agent.sh` script to create one first. After executing the scenario, use the `get_agents.sh` script to check the latest status of the agent.

### Scenario 3: Agent with Invalid Owner

- Detection: Agent detected with no owner, owner that has been deleted, or inappropriate owner.
- SSF event type: `urn:ibm:agent:invalid_owner`
- Action: Update the agent with new default owner (`update_agent_owner.js`).

From the simulator UI, select the "Agent with Invalid Owner" scenario. Input the ID of that agent created earlier or use the `create_agent.sh` script to create one first. After executing the scenario, use the `get_agents.sh` script to check the list of owners of the agent.

### Scenario 4: Geo-Anomaly Detected

- Detection: Agent access from an unexpected geolocation.
- SSF event type: `https://schemas.openid.net/secevent/caep/event-type/risk-level-change`
- Action: Update the agent status to "suspended" (`suspend_agent.js`).

From the simulator UI, select the "Geo-Anomaly Detected" scenario. Input the ID of that agent created earlier or use the `create_agent.sh` script to create one first. After executing the scenario, use the `get_agents.sh` script to check the latest status of the agent.
