importClass(logger);
importClass(http);

// General
let debugLog = logger.info;

// Verify tenant variables
const TENANT        = "abc.verify.ibm.com"
const CLIENT_ID     = "api-client-id"
const CLIENT_SECRET = "api-client-secret"
const DEFAULT_OWNER = "default-owner"

// Extract the SET
const SETPayload = JSON.parse(eventStr).claimsJson;

// Debug logs to trace whatever is received
debugLog("----- update_agent_owner action execution -----");
debugLog("EventStr: " + eventStr);

function getToken() {
    let opt = {
        "headers": {
            "content-type": "application/x-www-form-urlencoded"
        },
        "timeout": 10
    };

    let payload = `client_id=${CLIENT_ID}&client_secret=${CLIENT_SECRET}&grant_type=client_credentials&scope=ibm.iai.manage_all`;
    
    debugLog("[getToken] preparing call to " + `https://${TENANT}/oauth2/token`);
    
    result = http.post(opt, `https://${TENANT}/oauth2/token`, payload);

    let tokenResponse;
    try {
        tokenResponse = JSON.parse(result.body);
        if (tokenResponse.error && tokenResponse.error != "") {
            logger.error(`Failed to get a token with error: ${tokenResponse.error_description}`);
            return null;
        }
    } catch (err) {
        const correlationId = result.headers && result.headers["x-correlation-id"];
        logger.error(`Failed to parse response to JSON: ${result.body}${correlationId ? `, x-correlation-id: ${correlationId}` : ""}`);
        return null;
    }
    
    debugLog(`[getToken] Token: ${tokenResponse.access_token}`);
    return tokenResponse.access_token;
}

function updateAgentOwner(token) {
    let agentId = SETPayload.sub_id.id;
    let userId = DEFAULT_OWNER;
    let url = `https://ais-local:8436/v1.0/Agents/${agentId}`;
    debugLog(`[updateAgentOwner] url: ${url}`);

    opts = {
        "headers": {
            "Authorization": `Bearer ${token}`,
            "Accept": "application/scim+json",
            "Content-Type": "application/scim+json"
        }
    };

    payload = {
        "schemas": ["urn:ietf:params:scim:api:messages:2.0:PatchOp"],
        "Operations": [
            {
                "op": "replace",
                "path": "owners",
                "value": {
                    "value": userId,
                    "type": "User",
                    "display": userId
                }
            }
        ]
    };

    result = http.patch(opts, url, payload);
    debugLog(`[updateAgentOwner] status=${result.statusCode}, body=${result.body}`)
    return;
}

function main() {
    // Get a valid token to call IAI APIs
    let token = getToken();
    if (!token) {
        return;
    }

    //Update agent owner
    updateAgentOwner(token);

}

main();