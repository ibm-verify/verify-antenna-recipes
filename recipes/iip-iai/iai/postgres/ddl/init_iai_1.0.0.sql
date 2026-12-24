-- ============================================================
-- Source: containers/ais/postgres/ddl/metering.sql
-- ============================================================
/* IBM Confidential
* PID 5900-CC2
* PID 5725-V90
* Copyright IBM Corp. 2026
*/

-- Usage metering for licensing.

CREATE SCHEMA IF NOT EXISTS nhi;

-- One row per (UTC day, metered entity type, metered entity). A row means the
-- entity was seen on that day. No counts are kept.
-- LIST-partitioned by "year mod 2" prefixed to the month number: 24 fixed
-- partitions, ids 1-12 for even years and 101-112 for odd years. A partition is
-- reused every 24 months. 22 months of data are kept: the two partitions after
-- the current month are emptied by the maintenance goroutine.
CREATE TABLE IF NOT EXISTS nhi.metered_usage (
    -- (year mod 2) * 100 + month of activity_date.
    partition_id         SMALLINT    NOT NULL,
    activity_date        DATE        NOT NULL,
    metered_entity_type  TEXT        NOT NULL,
    metered_entity_id    TEXT        NOT NULL,

    CONSTRAINT pk_metered_usage PRIMARY KEY (partition_id, activity_date, metered_entity_type, metered_entity_id)
) PARTITION BY LIST (partition_id);

-- Rows are only inserted, never updated, so the pages are filled completely.
DO $$
BEGIN
    FOR p IN 0..1 LOOP
        FOR m IN 1..12 LOOP
            EXECUTE format(
                'CREATE TABLE IF NOT EXISTS nhi.metered_usage_m%s PARTITION OF nhi.metered_usage FOR VALUES IN (%s) WITH (fillfactor = 100);',
                lpad((p * 100 + m)::text, 3, '0'), p * 100 + m
            );
        END LOOP;
    END LOOP;
END $$;

-- Supports per-entity range scans by the external reader (created on every partition).
CREATE INDEX IF NOT EXISTS ix_metered_usage_entity ON nhi.metered_usage (metered_entity_id, activity_date);

COMMENT ON TABLE nhi.metered_usage IS
    'Unique metered entities for licensing, one row per UTC day and entity. Retained for the current and previous 21 UTC calendar months.';
COMMENT ON COLUMN nhi.metered_usage.partition_id IS
    '(year mod 2) * 100 + month number of activity_date, 1-12 or 101-112. Partition key.';
COMMENT ON COLUMN nhi.metered_usage.metered_entity_type IS
    'The type of the metered entity, agent by default.';
COMMENT ON COLUMN nhi.metered_usage.metered_entity_id IS
    'The entity that is metered.';

-- Periodic background jobs that must run on one instance at a time. A job takes
-- a row lock on its row (SELECT ... FOR UPDATE SKIP LOCKED) while it runs, and
-- does not run again until its interval has passed since last_run. The table is
-- generic: state that is specific to a job is kept in the metadata JSON.
CREATE TABLE IF NOT EXISTS nhi.jobs (
    job_name  TEXT        NOT NULL,
    last_run  TIMESTAMPTZ NOT NULL DEFAULT TIMESTAMPTZ 'epoch',
    metadata  JSONB       NOT NULL DEFAULT '{}'::jsonb,

    CONSTRAINT pk_jobs PRIMARY KEY (job_name)
);

COMMENT ON TABLE nhi.jobs IS
    'Background jobs that run on one instance at a time. One row per job.';
COMMENT ON COLUMN nhi.jobs.last_run IS
    'When the job last ran successfully. The job does not run again before its interval has passed.';
COMMENT ON COLUMN nhi.jobs.metadata IS
    'State that is specific to the job, as JSON. The ILMT job keeps the month it reported on and the unique users and agents already reported for it.';


-- ============================================================
-- Source: containers/ais/postgres/ddl/oauth-runtime.sql
-- ============================================================
-- OAuth/OIDC Runtime Schema
-- ============================================================================
-- Architecture:
--   grants             -> stores OAuth grants information
--   refresh_tokens     -> stores refresh tokens information
--   jtis               -> stores incoming JTIs to detect replay-attack
--   compromised_events -> stores events that affect validity of tokens
-- ============================================================================
CREATE SCHEMA IF NOT EXISTS nhi;

-- ============================================================================
-- Main Table: grants
-- ============================================================================
-- Stores OAuth grant for grant management
-- Grant will be created only if refresh token is generated
-- It is possible that auth_details may exceed the 8 KB page size and are expected to use PostgreSQL **TOAST** (The Oversized-Attribute Storage Technique).
-- The grant expiry will not change after creation
-- Only INSERT and DELETE will be performed on this table, no UPDATE.
-- Use case 1: Grant is revoked, DELETE FROM nhi.grants WHERE id = ? (often)
-- Use case 2: Subject leaving the company, DELETE FROM nhi.grants WHERE subject = ? (medium)
-- Use case 3: Client is deleted, FROM nhi.grants WHERE client_id = ? (rare)
CREATE TABLE IF NOT EXISTS nhi.grants (
    partition_id       INTEGER      NOT NULL,
    grant_id           UUID         NOT NULL,
    client_id          TEXT         NOT NULL,
    "subject"          TEXT         NULL,
    created_at         TIMESTAMPTZ  NULL,
    expired_at         TIMESTAMPTZ  NULL,
    session_id         TEXT         NULL,
    ua_session_id      TEXT         NULL,
    device_name        TEXT         NULL,
	entity_type        TEXT         NULL,
    scope              TEXT         NULL,
	auth_details       TEXT         NULL,
    client_name        TEXT         NULL,
    "name"             TEXT         NULL,
    origin_ip          TEXT         NULL,
    CONSTRAINT pk_grants PRIMARY KEY(partition_id, grant_id)
) PARTITION BY LIST (partition_id);

CREATE INDEX IF NOT EXISTS ix_grants_hash_expiry ON nhi.grants USING HASH (expired_at);
CREATE INDEX IF NOT EXISTS ix_grants_hash_subject ON nhi.grants USING HASH (subject);
CREATE INDEX IF NOT EXISTS ix_grants_client ON nhi.grants (client_id);

CREATE TABLE IF NOT EXISTS nhi.grants_1 PARTITION OF nhi.grants FOR VALUES IN (1) WITH (fillfactor = 100);

COMMENT ON TABLE nhi.grants IS 'Grant table. Each row represents an authorization grant.';
COMMENT ON COLUMN nhi.grants.partition_id IS 'The calculated partition ID of the grant.';
COMMENT ON COLUMN nhi.grants.grant_id IS 'The grant identifier.';
COMMENT ON COLUMN nhi.grants.client_id IS 'The client ID associated with the grant.';
COMMENT ON COLUMN nhi.grants.subject IS 'The user associated with the grant.';
COMMENT ON COLUMN nhi.grants.created_at IS 'The creation time of the grant.';
COMMENT ON COLUMN nhi.grants.expired_at IS 'The expiry time of the grant.';
COMMENT ON COLUMN nhi.grants.session_id IS 'The session ID associated with the grant.';
COMMENT ON COLUMN nhi.grants.ua_session_id IS 'The user agent session ID associated with the grant.';
COMMENT ON COLUMN nhi.grants.device_name IS 'The device name associated with the grant.';
COMMENT ON COLUMN nhi.grants.entity_type IS 'The entity type of the grant.';
COMMENT ON COLUMN nhi.grants.scope IS 'The scope associated with the grant.';
COMMENT ON COLUMN nhi.grants.auth_details IS 'The authorization details associated with the grant.';
COMMENT ON COLUMN nhi.grants.client_name IS 'The client name associated with the grant.';
COMMENT ON COLUMN nhi.grants.name IS 'The subject name associated with the grant.';
COMMENT ON COLUMN nhi.grants.origin_ip IS 'The origin IP associated with the grant.';

-- ============================================================================
-- Refresh tokens table
-- ============================================================================
-- Stores opaque refresh tokens
-- The "session" only store minimal claims, but depend on the enrichment that customer do
-- It is possible that "session" and auth_details may exceed the 8 KB page size and are expected to use PostgreSQL **TOAST** (The Oversized-Attribute Storage Technique).
-- Use case 1: DELETE FROM nhi.refresh_tokens WHERE partition_id = ? AND grant_id = ? (refresh token flow)
-- Use case 2: SELECT FROM nhi.refresh_tokens WHERE partition_id = ? AND hash_token_id = ? (refresh token flow)
-- Use case 3: DELETE FROM nhi.refresh_tokens WHERE partition_id = ? AND hash_token_id = ? (refresh token revoked)
-- Use case 4: DELETE FROM nhi.refresh_tokens WHERE subject = ? (user deleted - medium occurance)
-- Use case 5: DELETE FROM nhi.refresh_tokens WHERE client_id = ? (client deleted - rare)
CREATE TABLE IF NOT EXISTS nhi.refresh_tokens (
    partition_id  INTEGER      NOT NULL,
	hash_token_id TEXT         NOT NULL,
	grant_id      UUID         NULL,
	client_id     TEXT         NULL,
	"subject"     TEXT         NULL,
	created_at    TIMESTAMPTZ  NULL,
	expired_at    TIMESTAMPTZ  NULL,
	form          TEXT         NULL,
	"session"     BYTEA        NULL,
	scopes        TEXT         NULL,
	auth_details  TEXT         NULL,
	audiences     TEXT         NULL,
	CONSTRAINT pk_refresh_tokens PRIMARY KEY (partition_id, hash_token_id)
) PARTITION BY LIST (partition_id);

CREATE INDEX IF NOT EXISTS ix_refresh_tokens_grant_id ON nhi.refresh_tokens (partition_id, grant_id);
CREATE INDEX IF NOT EXISTS ix_refresh_tokens_hash_expiry ON nhi.refresh_tokens USING HASH (expired_at);
CREATE INDEX IF NOT EXISTS ix_refresh_tokens_hash_subject ON nhi.refresh_tokens USING HASH (subject);
CREATE INDEX IF NOT EXISTS ix_refresh_tokens_client_id ON nhi.refresh_tokens (client_id);

CREATE TABLE IF NOT EXISTS nhi.refresh_tokens_1 PARTITION OF nhi.refresh_tokens FOR VALUES IN (1) WITH (fillfactor = 100);

COMMENT ON TABLE nhi.refresh_tokens IS 'Refresh token table. Each row represents a refresh token.';
COMMENT ON COLUMN nhi.refresh_tokens.partition_id IS 'The calculate partition ID of the refresh token.';
COMMENT ON COLUMN nhi.refresh_tokens.hash_token_id IS 'The hashed signature of the refresh token.';
COMMENT ON COLUMN nhi.refresh_tokens.grant_id IS 'The grant ID associated with the refresh token.';
COMMENT ON COLUMN nhi.refresh_tokens.client_id IS 'The client ID associated with the refresh token.';
COMMENT ON COLUMN nhi.refresh_tokens.subject IS 'The user associated with the refresh token.';
COMMENT ON COLUMN nhi.refresh_tokens.created_at IS 'The creation time of the refresh token.';
COMMENT ON COLUMN nhi.refresh_tokens.expired_at IS 'The expiry time of the refresh token.';
COMMENT ON COLUMN nhi.refresh_tokens.form IS 'The original request parameters that still trackable.';
COMMENT ON COLUMN nhi.refresh_tokens.session IS 'The session object of the refresh token.';
COMMENT ON COLUMN nhi.refresh_tokens.scopes IS 'The scope associated with the refresh token.';
COMMENT ON COLUMN nhi.refresh_tokens.auth_details IS 'The authorization details associated with the refresh token.';
COMMENT ON COLUMN nhi.refresh_tokens.audiences IS 'The audiences associated with the refresh token.';

-- ============================================================================
-- JTI table
-- ============================================================================
-- Stores JWT identifier (JTI) of incoming JWT to the system to prevent replay attack
-- The partition_id is calculated based on expired_at
-- Each partition store data for one day, cleanup can be done using TRUNCATE
-- Runtime Insert: INSERT INTO nhi.jtis VALUES (?, ?, ?, ?)
-- Janitor: TRUNCATE a particular partition
CREATE TABLE IF NOT EXISTS nhi.jtis (
    partition_id INTEGER      NOT NULL,
    jwt_type     INTEGER      NOT NULL,
    jwt_id       TEXT         NOT NULL,
    expired_at   TIMESTAMPTZ  NOT NULL,
    CONSTRAINT pk_jtis PRIMARY KEY (partition_id, jwt_type, jwt_id)
) PARTITION BY LIST (partition_id);

CREATE TABLE IF NOT EXISTS nhi.jtis_0 PARTITION OF nhi.jtis FOR VALUES IN (0) WITH (fillfactor = 100);
CREATE TABLE IF NOT EXISTS nhi.jtis_1 PARTITION OF nhi.jtis FOR VALUES IN (1) WITH (fillfactor = 100);
CREATE TABLE IF NOT EXISTS nhi.jtis_2 PARTITION OF nhi.jtis FOR VALUES IN (2) WITH (fillfactor = 100);

COMMENT ON TABLE nhi.jtis IS 'JTIs table. Each row represents incoming JWT that has been seen.';
COMMENT ON COLUMN nhi.jtis.partition_id IS 'The calculated partition ID based on expired time.';
COMMENT ON COLUMN nhi.jtis.jwt_type IS 'The type of JWT identifier that is recently used.';
COMMENT ON COLUMN nhi.jtis.jwt_id IS 'The JWT identifier that is recently used.';
COMMENT ON COLUMN nhi.jtis.expired_at IS 'The time that this JWT identifier expired and can be reused.';

-- ============================================================================
-- Compromised events table
-- ============================================================================
-- Stores events that may affect token validity
-- Event: 'client_id.<id>' indicates the associated client has been deleted (very rare)
-- Event: 'sub.<id>' indicates the associated subject (user or agent) has been deleted (rare)
-- Event: 'grant_id.<id>' indicates the associated grant has been revoked/deleted (possible to be more often)
-- Event: 'jti.<id>' indicates the access token has been revoked (rare, usually access token short live and let to be expired)
-- This table will be checked to determine whether access token still valid.
-- Since access token maximum lifetime is 24 hours, the table can be partition using same approach as jtis.
-- The partition_id is calculated based on event_time
-- Each partition store data for one day, so cleanup can be done using TRUNCATE
-- Runtime insert: INSERT INTO nhi.compromised_events VALUES (?, ?, ?)
-- Runtime query: SELECT event_time FROM nhi.compromised_events WHERE event_id IN ('client_id.myclient', 'grant_id.2392-5493-34abedf-02de') 
-- Janitor: TRUNCATE a particular partition
CREATE TABLE IF NOT EXISTS nhi.compromised_events (
    partition_id INTEGER      NOT NULL,
	event_id     TEXT         NOT NULL,
	event_time   TIMESTAMPTZ  NOT NULL,
	CONSTRAINT pk_compromised_events PRIMARY KEY(partition_id, event_id)
) PARTITION BY LIST (partition_id);

CREATE INDEX IF NOT EXISTS ix_hash_event_id ON nhi.compromised_events USING HASH (event_id);

CREATE TABLE IF NOT EXISTS nhi.compromised_events_0 PARTITION OF nhi.compromised_events FOR VALUES IN (0) WITH (fillfactor = 100);
CREATE TABLE IF NOT EXISTS nhi.compromised_events_1 PARTITION OF nhi.compromised_events FOR VALUES IN (1) WITH (fillfactor = 100);
CREATE TABLE IF NOT EXISTS nhi.compromised_events_2 PARTITION OF nhi.compromised_events FOR VALUES IN (2) WITH (fillfactor = 100);

COMMENT ON TABLE nhi.compromised_events IS 'Compromized event table. Each row represents event that may affect token validity.';
COMMENT ON COLUMN nhi.compromised_events.partition_id IS 'The calculated partition ID based on event time.';
COMMENT ON COLUMN nhi.compromised_events.event_id IS 'Concatenation of claim name and claim identifier.';
COMMENT ON COLUMN nhi.compromised_events.event_time IS 'The timestamp when the event occurs.';

-- ============================================================================
-- Key value store table
-- ============================================================================
-- This table stores short-live data based on a given key
-- The table is partitioned based on expire hour. The normal TTL is 30 minutes, maximum 1 hour.
-- Insertion: INSERT INTO nhi.kv_store (key, expire_hour, value, expires_at) VALUES (?, ?, ?, ?)
--            ON CONFLICT (key, expire_hour) DO UPDATE SET value = EXCLUDED.value, expires_at = EXCLUDED.expires_at;
-- Select: SELECT * FROM nhi.kv_store WHERE key = ? AND expire_hour = ? AND expires_at > NOW()
-- Delete and Return: DELETE FROM nhi.kv_store WHERE key = ? AND expire_hour = ? AND expires_at > NOW() RETURNING value;
-- Janitor: TRUNCATE a particular partition
CREATE UNLOGGED TABLE IF NOT EXISTS nhi.kv_store (
	expire_hour  SMALLINT     NOT NULL, -- 0 to 23 (UTC)
	key          TEXT         NOT NULL,
	value        BYTEA        NOT NULL,
	expires_at   TIMESTAMPTZ  NOT NULL,
	PRIMARY KEY (key, expire_hour)
) PARTITION BY LIST (expire_hour);

-- Pre-create 24 static hourly partitions
DO $$
BEGIN
    FOR h IN 0..23 LOOP
        EXECUTE format(
            'CREATE UNLOGGED TABLE IF NOT EXISTS nhi.kv_store_h%s PARTITION OF nhi.kv_store FOR VALUES IN (%s) WITH (fillfactor = 70);',
            h, h
        );
    END LOOP;
END $$;

COMMENT ON TABLE nhi.kv_store IS 'Key-value storage table. Each row represents a key-value entry that need to be stored temporarily.';
COMMENT ON COLUMN nhi.kv_store.expire_hour IS 'The expires at UTC hour (0-23).';
COMMENT ON COLUMN nhi.kv_store.key IS 'The key that identify the object value.';
COMMENT ON COLUMN nhi.kv_store.value IS 'The object that need to be temporarily stored.';
COMMENT ON COLUMN nhi.kv_store.expires_at IS 'The timestamp when the entry expires.';

-- ============================================================
-- Source: containers/ais/postgres/ddl/oauth.sql
-- ============================================================
/*
 * IBM Confidential
 * PID 5725-V89 5725-V90 5737-F02
 *
 * Copyright IBM Corp. 2026
 */

-- NOTE: Only partition_id 1 is used for now (see resolveTenantPartition in the pgstore package).

CREATE SCHEMA IF NOT EXISTS nhi;

CREATE TABLE IF NOT EXISTS nhi.oauth20_client (
    partition_id    INTEGER      NOT NULL,
    tenant_id       UUID         NOT NULL,
    client_id       TEXT         NOT NULL,
    definition_name TEXT         NOT NULL DEFAULT 'default',
    owner_username  TEXT,
    entity_id       TEXT,
    tags            JSONB,
    entity_type     TEXT,
    client_data     TEXT         NOT NULL,
    created_at      TIMESTAMPTZ  NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at      TIMESTAMPTZ  NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_oauth20_client PRIMARY KEY (partition_id, tenant_id, client_id)
) PARTITION BY LIST (partition_id);

CREATE INDEX IF NOT EXISTS idx_oauth20_client_def_name  ON nhi.oauth20_client (partition_id, tenant_id, definition_name);
CREATE INDEX IF NOT EXISTS idx_oauth20_client_entity_id ON nhi.oauth20_client (partition_id, tenant_id, entity_id);

CREATE INDEX IF NOT EXISTS idx_oauth20_client_tags      ON nhi.oauth20_client USING GIN (tags);


CREATE TABLE IF NOT EXISTS nhi.oauth20_client_part_1 PARTITION OF nhi.oauth20_client FOR VALUES IN (1);

CREATE TABLE IF NOT EXISTS nhi.oauth20_provider (
    partition_id                   INTEGER      NOT NULL,
    tenant_id                      UUID         NOT NULL,
    definition_name                TEXT         NOT NULL,
    issuer                         TEXT         NOT NULL,
    jwks_sig_keystore              TEXT,
    jwks_enc_keystore              TEXT,
    token_settings                 TEXT,
    dcr_settings                   TEXT,
    version                        INTEGER      NOT NULL DEFAULT 1,
    created_at                     TIMESTAMPTZ  NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at                     TIMESTAMPTZ  NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_oauth20_provider PRIMARY KEY (partition_id, tenant_id, definition_name)
) PARTITION BY LIST (partition_id);

CREATE UNIQUE INDEX IF NOT EXISTS uq_oauth20_provider_issuer ON nhi.oauth20_provider (partition_id, issuer);

CREATE TABLE IF NOT EXISTS nhi.oauth20_provider_part_1 PARTITION OF nhi.oauth20_provider FOR VALUES IN (1);

CREATE TABLE IF NOT EXISTS nhi.oauth20_rule (
    partition_id          INTEGER      NOT NULL,
    tenant_id             UUID         NOT NULL,
    rule_name             VARCHAR(256) NOT NULL,
    rule_class            VARCHAR(64)  NOT NULL,
    rule_type             VARCHAR(32)  NOT NULL,
    rule_source           TEXT         NOT NULL,
    import_script_names   TEXT         NOT NULL,
    import_binding_names  TEXT         NOT NULL,
    rule_bytecode         BYTEA,
    v8_compiler_version   VARCHAR(128),
    created_at            TIMESTAMPTZ  NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at            TIMESTAMPTZ  NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_oauth20_rule    PRIMARY KEY (partition_id, tenant_id, rule_name),
    CONSTRAINT ck_oauth20_rule_bc CHECK ((rule_bytecode IS NULL) = (v8_compiler_version IS NULL))
) PARTITION BY LIST (partition_id);

CREATE TABLE IF NOT EXISTS nhi.oauth20_rule_part_1 PARTITION OF nhi.oauth20_rule FOR VALUES IN (1);

CREATE TABLE IF NOT EXISTS nhi.oauth20_keystore (
    partition_id      INTEGER      NOT NULL,
    tenant_id         UUID         NOT NULL,
    keystore_name     VARCHAR(256) NOT NULL,
    keystore_type     VARCHAR(64)  NOT NULL,
    keystore_data     TEXT         NOT NULL,
    keystore_password TEXT,
    created_at        TIMESTAMPTZ  NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at        TIMESTAMPTZ  NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_oauth20_keystore PRIMARY KEY (partition_id, tenant_id, keystore_name)
) PARTITION BY LIST (partition_id);

CREATE INDEX IF NOT EXISTS idx_oauth20_keystore_type ON nhi.oauth20_keystore (partition_id, tenant_id, keystore_type);

CREATE TABLE IF NOT EXISTS nhi.oauth20_keystore_part_1 PARTITION OF nhi.oauth20_keystore FOR VALUES IN (1);

CREATE TABLE IF NOT EXISTS nhi.oauth20_auth_detail_type (
    partition_id      INTEGER      NOT NULL,
    tenant_id         UUID         NOT NULL,
    definition_name   TEXT         NOT NULL DEFAULT 'default',
    auth_detail_type  TEXT         NOT NULL,
    auth_detail_json  TEXT         NOT NULL DEFAULT '{}',
    created_at        TIMESTAMPTZ  NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at        TIMESTAMPTZ  NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_oauth20_auth_detail_type PRIMARY KEY (partition_id, tenant_id, auth_detail_type)
) PARTITION BY LIST (partition_id);

CREATE INDEX IF NOT EXISTS idx_oauth20_auth_detail_type_def_name ON nhi.oauth20_auth_detail_type (partition_id, tenant_id, definition_name);

CREATE TABLE IF NOT EXISTS nhi.oauth20_auth_detail_type_part_1 PARTITION OF nhi.oauth20_auth_detail_type FOR VALUES IN (1);

CREATE TABLE IF NOT EXISTS nhi.oauth20_custom_token_type (
    partition_id  INTEGER      NOT NULL,
    tenant_id     UUID         NOT NULL,
    name          VARCHAR(256) NOT NULL,
    token_type    VARCHAR(256) NOT NULL,
    token_data    TEXT         NOT NULL,
    created_at    TIMESTAMPTZ  NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at    TIMESTAMPTZ  NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_oauth20_custom_token_type PRIMARY KEY (partition_id, tenant_id, name)
) PARTITION BY LIST (partition_id);

CREATE INDEX IF NOT EXISTS idx_oauth20_custom_token_type_type ON nhi.oauth20_custom_token_type (partition_id, tenant_id, token_type);

CREATE TABLE IF NOT EXISTS nhi.oauth20_custom_token_type_part_1 PARTITION OF nhi.oauth20_custom_token_type FOR VALUES IN (1);
-- ============================================================
-- Source: containers/ais/postgres/ddl/registry-0.sql
-- ============================================================
-- NHI Registry - SCIM 2.0 Compliant Schema
-- ============================================================================
-- Architecture:
--   ai_agent                → live agents only, no lifecycle date columns
--   agent_lifecycle         → activation_date + expiration_date per agent
--   agent_pending           → agents staging before activation_date
--   child tables            → unchanged, written immediately on creation
-- ============================================================================
CREATE SCHEMA IF NOT EXISTS nhi;

-- ============================================================================
-- Main Table: ai_agent
-- ============================================================================
-- Stores live agents only. Agents with a future activation_date live in
-- agent_pending until the scheduler moves them here.
-- No lifecycle date columns — activation_date and expiration_date are managed
-- exclusively in agent_lifecycle to avoid HOT update issues on indexed columns.
-- Schema: urn:ietf:params:scim:schemas:core:ibm:2.0:Agent
CREATE TABLE IF NOT EXISTS nhi.ai_agent (
    partition_id      INTEGER     NOT NULL DEFAULT 1,
    tenant_id         UUID        NOT NULL,
    agent_id          UUID        NOT NULL,
    organization_id   TEXT,
    display_name      TEXT        NOT NULL,
    agent_description TEXT,
    status            TEXT        DEFAULT 'DEFAULT',
    created_by        TEXT        NOT NULL,
    created_at        TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_by        TEXT        NOT NULL,
    updated_at        TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    location_uri      TEXT,
    version           TEXT,
    PRIMARY KEY (partition_id, tenant_id, agent_id)
        WITH (FILLFACTOR = 90)
) PARTITION BY LIST (partition_id);

-- ============================================================================
-- Child Table 1: agent_owner
-- ============================================================================
-- Stores owner references with extensible $ref support
-- Supports multi-valued owner attribute from SCIM schema
CREATE TABLE IF NOT EXISTS nhi.agent_owner (
    partition_id INTEGER     NOT NULL DEFAULT 1,
    tenant_id    UUID        NOT NULL,
    agent_id     UUID        NOT NULL,
    owner_id     TEXT        NOT NULL,
    owner_type   TEXT        NOT NULL,
    ref_uri      TEXT        NOT NULL,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (partition_id, tenant_id, agent_id, owner_id, owner_type)
        WITH (FILLFACTOR = 100)
) PARTITION BY LIST (partition_id);

-- ============================================================================
-- Child Table 2: agent_auth_method
-- ============================================================================
-- Stores authentication methods for the agent
-- Maps to authenticationMethods multi-valued attribute
CREATE TABLE IF NOT EXISTS nhi.agent_auth_method (
    partition_id    INTEGER     NOT NULL DEFAULT 1,
    tenant_id       UUID        NOT NULL,
    agent_id        UUID        NOT NULL,
    auth_type       TEXT        NOT NULL,
    auth_name       TEXT        NOT NULL,
    auth_attributes TEXT[],
    activated_on    TIMESTAMPTZ,
    expiry          TIMESTAMPTZ,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (partition_id, tenant_id, agent_id, auth_type, auth_name)
        WITH (FILLFACTOR = 100)
) PARTITION BY LIST (partition_id);

-- ============================================================================
-- Child Table 3: agent_oauth_client
-- ============================================================================
-- Stores OAuth client references
-- Maps to oauthClients multi-valued attribute
CREATE TABLE IF NOT EXISTS nhi.agent_oauth_client (
    partition_id INTEGER     NOT NULL DEFAULT 1,
    tenant_id    UUID        NOT NULL,
    agent_id     UUID        NOT NULL,
    issuer_uri   TEXT        NOT NULL,
    client_id    TEXT        NOT NULL,
    purposes     TEXT[],
    created_at   TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (partition_id, tenant_id, agent_id, client_id)
        WITH (FILLFACTOR = 100)
) PARTITION BY LIST (partition_id);

-- ============================================================================
-- Child Table 4: agent_permission
-- ============================================================================
-- Stores permissions granted to the agent
-- Maps to permissions multi-valued attribute
CREATE TABLE IF NOT EXISTS nhi.agent_permission (
    partition_id    INTEGER     NOT NULL DEFAULT 1,
    tenant_id       UUID        NOT NULL,
    agent_id        UUID        NOT NULL,
    value           TEXT        NOT NULL,
    permission_type TEXT        NOT NULL,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (partition_id, tenant_id, agent_id, value)
        WITH (FILLFACTOR = 100)
) PARTITION BY LIST (partition_id);

-- ============================================================================
-- Child Table 5: agent_group
-- ============================================================================
-- Stores group memberships for the agent
-- Maps to groups multi-valued attribute
CREATE TABLE IF NOT EXISTS nhi.agent_group (
    partition_id INTEGER     NOT NULL DEFAULT 1,
    tenant_id    UUID        NOT NULL,
    agent_id     UUID        NOT NULL,
    group_id     UUID        NOT NULL,
    group_type   TEXT        NOT NULL,
    ref_uri      TEXT        NOT NULL,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (partition_id, tenant_id, agent_id, group_id)
        WITH (FILLFACTOR = 100)
) PARTITION BY LIST (partition_id);

-- ============================================================================
-- Child Table 6: agent_tag
-- ============================================================================
-- Stores tags for categorization and filtering
-- Maps to tags multi-valued attribute
CREATE TABLE IF NOT EXISTS nhi.agent_tag (
    partition_id INTEGER     NOT NULL DEFAULT 1,
    tenant_id    UUID        NOT NULL,
    agent_id     UUID        NOT NULL,
    tag          TEXT        NOT NULL,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (partition_id, tenant_id, agent_id, tag)
        WITH (FILLFACTOR = 100)
) PARTITION BY LIST (partition_id);

-- ============================================================================
-- Child Table 7: agent_protocol
-- ============================================================================
-- Stores protocol specifications supported by the agent
-- Maps to protocols multi-valued attribute
CREATE TABLE IF NOT EXISTS nhi.agent_protocol (
    partition_id  INTEGER     NOT NULL DEFAULT 1,
    tenant_id     UUID        NOT NULL,
    agent_id      UUID        NOT NULL,
    protocol_type TEXT        NOT NULL,
    spec_uri      TEXT,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (partition_id, tenant_id, agent_id, protocol_type)
        WITH (FILLFACTOR = 100)
) PARTITION BY LIST (partition_id);

-- ============================================================================
-- Child Table 8: agent_external_id
-- ============================================================================
-- Stores external identifiers for cross-system references
-- Maps to externalIds multi-valued attribute
CREATE TABLE IF NOT EXISTS nhi.agent_external_id (
    partition_id INTEGER     NOT NULL DEFAULT 1,
    tenant_id    UUID        NOT NULL,
    agent_id     UUID        NOT NULL,
    external_id  TEXT        NOT NULL,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (partition_id, tenant_id, agent_id, external_id)
        WITH (FILLFACTOR = 100)
) PARTITION BY LIST (partition_id);

-- ============================================================================
-- Lifecycle Table 1: agent_lifecycle
-- ============================================================================
-- Manages expiration_date for agents .
-- activation_date is managed exclusively in agent_pending.
-- Kept separate from ai_agent to isolate scheduler writes
-- from the read path.
-- FILLFACTOR = 90: expiration_date may be updated via PUT (index update
-- is unavoidable on an indexed column; fillfactor helps updated_at HOT updates).
CREATE TABLE IF NOT EXISTS nhi.agent_lifecycle (
    partition_id    INTEGER     NOT NULL DEFAULT 1,
    tenant_id       UUID        NOT NULL,
    agent_id        UUID        NOT NULL,
    expiration_date TIMESTAMPTZ,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (partition_id, tenant_id, agent_id)
        WITH (FILLFACTOR = 90)
) PARTITION BY LIST (partition_id);

-- ============================================================================
-- Staging Table 1: agent_pending
-- ============================================================================
-- Holds agents created with a future activation_date.
-- Agent is not visible in ai_agent until scheduler activates it.
-- Child rows (agent_owner, agent_tag, agent_permission etc.) are written to the
-- normal child tables immediately on creation using the pre-assigned agent_id.
-- No child migration is needed on activation.
-- On activation scheduler runs in one transaction:
--   1. INSERT into ai_agent
--   2. INSERT into agent_lifecycle (if expiration_date present)
--   3. DELETE from agent_pending
-- FILLFACTOR = 100: insert-once, never updated, deleted on activation.
CREATE TABLE IF NOT EXISTS nhi.agent_pending (
    partition_id      INTEGER     NOT NULL DEFAULT 1,
    tenant_id         UUID        NOT NULL,
    agent_id          UUID        NOT NULL,
    organization_id   TEXT,
    display_name      TEXT        NOT NULL,
    agent_description TEXT,
    activation_date   TIMESTAMPTZ NOT NULL,
    expiration_date   TIMESTAMPTZ,
    created_by        TEXT        NOT NULL,
    created_at        TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_by        TEXT        NOT NULL,
    location_uri      TEXT,
    version           TEXT,
    PRIMARY KEY (partition_id, tenant_id, agent_id)
        WITH (FILLFACTOR = 100)
) PARTITION BY LIST (partition_id);

-- ============================================================================
-- Helper Procedures for Partition and Index Creation
-- ============================================================================

CREATE OR REPLACE PROCEDURE nhi.create_partition(table_name TEXT, partition_id INTEGER)
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format(
        'CREATE TABLE IF NOT EXISTS nhi.%1$s_p%2$s PARTITION OF nhi.%1$s FOR VALUES IN (%2$s);',
        table_name, partition_id
    );
END $$;

CREATE OR REPLACE PROCEDURE nhi.create_index_on_partition(
    idx_name TEXT, idx_suffix TEXT, table_name TEXT, columns TEXT, partition_id INTEGER
)
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format(
        'CREATE INDEX IF NOT EXISTS %1$s_p%5$s_%2$s ON nhi.%3$s_p%5$s (%4$s) WITH (fillfactor=90);',
        idx_name, idx_suffix, table_name, columns, partition_id
    );
END $$;

-- ============================================================================
-- Create 1 Partition and Indexes
-- ============================================================================
DO $$
DECLARE
    num_partitions CONSTANT INTEGER := 1;
    i INTEGER;
BEGIN
    FOR i IN 1..num_partitions LOOP

        -- ========================================
        -- ai_agent (5 indexes)
        -- ========================================
        CALL nhi.create_partition('ai_agent', i);

        -- Index 1: Get agent by ID
        CALL nhi.create_index_on_partition('idx_nhi', 'agent_id', 'ai_agent', 'tenant_id, agent_id', i);

        -- Index 2: List agents by status
        CALL nhi.create_index_on_partition('idx_nhi', 'tenant_status', 'ai_agent', 'tenant_id, status', i);

        -- Index 3: List agents by organization
        CALL nhi.create_index_on_partition('idx_nhi', 'tenant_org', 'ai_agent', 'tenant_id, organization_id', i);

        -- Index 4: Partial unique index on display_name among live agents
        -- Cross-table uniqueness with agent_pending enforced at application layer
        EXECUTE format(
            'CREATE UNIQUE INDEX IF NOT EXISTS idx_nhi_p%s_uniq_display_name
             ON nhi.ai_agent_p%s (partition_id, tenant_id, display_name)',
            i, i
        );

        -- Index 5: Combined status filter for LIST queries
        CALL nhi.create_index_on_partition('idx_nhi', 'tenant_status_id', 'ai_agent', 'tenant_id, status, agent_id', i);

        -- Cluster on agent_id lookup
        EXECUTE format('CLUSTER nhi.ai_agent_p%s USING idx_nhi_p%s_agent_id;', i, i);

        -- ========================================
        -- agent_owner (2 indexes)
        -- ========================================
        CALL nhi.create_partition('agent_owner', i);

        -- Index 1: Get owners for an agent (JOIN from agent side)
        CALL nhi.create_index_on_partition('idx_agent_owner', 'agent_id', 'agent_owner', 'agent_id', i);

        -- Index 2: Find all agents owned by a user/group (reverse lookup)
        CALL nhi.create_index_on_partition('idx_agent_owner', 'owner_lookup', 'agent_owner', 'tenant_id, owner_id, agent_id', i);

        EXECUTE format('CLUSTER nhi.agent_owner_p%s USING idx_agent_owner_p%s_agent_id;', i, i);

        -- ========================================
        -- agent_auth_method (1 index)
        -- ========================================
        CALL nhi.create_partition('agent_auth_method', i);

        -- Index 1: Get all auth methods for an agent
        -- NOTE: No index on auth_type needed - it's part of PK for uniqueness constraint
        CALL nhi.create_index_on_partition('idx_agent_authm', 'agent_id', 'agent_auth_method', 'agent_id', i);

        EXECUTE format('CLUSTER nhi.agent_auth_method_p%s USING idx_agent_authm_p%s_agent_id;', i, i);

        -- ========================================
        -- agent_oauth_client (1 index)
        -- ========================================
        CALL nhi.create_partition('agent_oauth_client', i);

        CALL nhi.create_index_on_partition('idx_agent_oauth', 'agent_id', 'agent_oauth_client', 'agent_id', i);

        EXECUTE format('CLUSTER nhi.agent_oauth_client_p%s USING idx_agent_oauth_p%s_agent_id;', i, i);

        -- ========================================
        -- agent_permission (0 indexes)
        -- ========================================
        -- PK includes agent_id — queries by agent are efficient via PK scan
        CALL nhi.create_partition('agent_permission', i);

        EXECUTE format('CLUSTER nhi.agent_permission_p%s USING agent_permission_p%s_pkey;', i, i);

        -- ========================================
        -- agent_group (2 indexes)
        -- ========================================
        CALL nhi.create_partition('agent_group', i);

        -- Index 1: Get groups for an agent
        CALL nhi.create_index_on_partition('idx_agent_group', 'agent_id', 'agent_group', 'agent_id', i);

        -- Index 2: Find all agents in a group (reverse lookup)
        CALL nhi.create_index_on_partition('idx_agent_group', 'group_lookup', 'agent_group', 'tenant_id, group_id, agent_id', i);

        EXECUTE format('CLUSTER nhi.agent_group_p%s USING idx_agent_group_p%s_agent_id;', i, i);

        -- ========================================
        -- agent_tag (2 indexes)
        -- ========================================
        CALL nhi.create_partition('agent_tag', i);

        -- Index 1: Get tags for an agent
        CALL nhi.create_index_on_partition('idx_agent_tag', 'agent_id', 'agent_tag', 'agent_id', i);

        -- Index 2: Find all agents with a specific tag
        CALL nhi.create_index_on_partition('idx_agent_tag', 'tag_lookup', 'agent_tag', 'tenant_id, tag, agent_id', i);

        EXECUTE format('CLUSTER nhi.agent_tag_p%s USING idx_agent_tag_p%s_agent_id;', i, i);

        -- ========================================
        -- agent_protocol (1 index)
        -- ========================================
        CALL nhi.create_partition('agent_protocol', i);

        CALL nhi.create_index_on_partition('idx_agent_prot', 'agent_id', 'agent_protocol', 'agent_id', i);

        EXECUTE format('CLUSTER nhi.agent_protocol_p%s USING idx_agent_prot_p%s_agent_id;', i, i);

        -- ========================================
        -- agent_external_id (1 index)
        -- ========================================
        CALL nhi.create_partition('agent_external_id', i);

        -- Unique per-tenant external_id — enforces uniqueness constraint
        -- AND serves reverse lookup (find agent by external_id within tenant)
        -- Forward JOIN (get all external IDs for agent) is covered by the PK
        EXECUTE format(
            'CREATE UNIQUE INDEX IF NOT EXISTS idx_agent_extid_p%s_tenant_uniq
             ON nhi.agent_external_id_p%s (partition_id, tenant_id, external_id)',
            i, i
        );

        EXECUTE format('CLUSTER nhi.agent_external_id_p%s USING idx_agent_extid_p%s_tenant_uniq;', i, i);

        -- ========================================
        -- agent_lifecycle (2 indexes)
        -- ========================================
        CALL nhi.create_partition('agent_lifecycle', i);

        -- Index 1: Expiry scan — scheduler range scan on expiration_date
        -- Full index required as CLUSTER target (partial indexes cannot be clustered)
        EXECUTE format(
            'CREATE INDEX IF NOT EXISTS idx_aglc_p%s_expiry_scan
             ON nhi.agent_lifecycle_p%s (expiration_date)
             WITH (fillfactor=90)',
            i, i
        );

        -- Index 2: Lookup by agent — used on PUT to update expiration_date
        EXECUTE format(
            'CREATE INDEX IF NOT EXISTS idx_aglc_p%s_agent_id
             ON nhi.agent_lifecycle_p%s (tenant_id, agent_id)
             WITH (fillfactor=90)',
            i, i
        );

        -- Cluster on expiry scan — sequential read through expiring agents in date order
        EXECUTE format('CLUSTER nhi.agent_lifecycle_p%s USING idx_aglc_p%s_expiry_scan;', i, i);

        -- ========================================
        -- agent_pending (3 indexes)
        -- ========================================
        CALL nhi.create_partition('agent_pending', i);

        -- Index 1: Activation scan — scheduler range scan on activation_date
        EXECUTE format(
            'CREATE INDEX IF NOT EXISTS idx_pend_p%s_activation_scan
             ON nhi.agent_pending_p%s (activation_date)
             WITH (fillfactor=90)',
            i, i
        );

        -- Index 2: Lookup by agent — GET, cancel, or update a pending agent
        EXECUTE format(
            'CREATE INDEX IF NOT EXISTS idx_pend_p%s_agent_id
             ON nhi.agent_pending_p%s (tenant_id, agent_id)
             WITH (fillfactor=90)',
            i, i
        );

        -- Index 3: Partial unique index on display_name among pending agents
        -- Cross-table uniqueness with ai_agent enforced at application layer
        EXECUTE format(
            'CREATE UNIQUE INDEX IF NOT EXISTS idx_pend_p%s_uniq_display_name
             ON nhi.agent_pending_p%s (partition_id, tenant_id, display_name)',
            i, i
        );

        EXECUTE format('CLUSTER nhi.agent_pending_p%s USING idx_pend_p%s_activation_scan;', i, i);

    END LOOP;
END $$;

-- ============================================================================
-- Table Comments
-- ============================================================================
COMMENT ON TABLE nhi.ai_agent IS 'Live agents only. No lifecycle date columns. Scheduler never reads this table for expiry or activation scans.';
COMMENT ON TABLE nhi.agent_owner IS 'Owner references for agents - supports multi-valued owner attribute';
COMMENT ON TABLE nhi.agent_auth_method IS 'Authentication methods for agents - supports multi-valued authenticationMethods. activated_on and expiry stored directly here.';
COMMENT ON TABLE nhi.agent_oauth_client IS 'OAuth client references - supports multi-valued oauthClients';
COMMENT ON TABLE nhi.agent_permission IS 'Permissions granted to agents - supports multi-valued permissions';
COMMENT ON TABLE nhi.agent_group IS 'Group memberships for agents - supports multi-valued groups';
COMMENT ON TABLE nhi.agent_tag IS 'Tags for categorization - supports multi-valued tags';
COMMENT ON TABLE nhi.agent_protocol IS 'Protocol specifications - supports multi-valued protocols';
COMMENT ON TABLE nhi.agent_external_id IS 'External identifiers for cross-system references - supports multi-valued externalIds';
COMMENT ON TABLE nhi.agent_lifecycle IS 'Expiration dates for agents. Scheduler reads this table for agent expiry scans.';
COMMENT ON TABLE nhi.agent_pending IS 'Staging table for agents with a future activation_date. Child rows are written to normal child tables immediately on creation.';

-- ============================================================================
-- Column Comments: ai_agent
-- ============================================================================
COMMENT ON COLUMN nhi.ai_agent.partition_id IS 'Partition identifier (1) for horizontal data distribution and query optimization';
COMMENT ON COLUMN nhi.ai_agent.tenant_id IS 'Tenant UUID for multi-tenancy isolation - maps to SCIM meta.tenantId';
COMMENT ON COLUMN nhi.ai_agent.agent_id IS 'Unique UUID identifier for the agent - maps to SCIM id attribute';
COMMENT ON COLUMN nhi.ai_agent.organization_id IS 'Organization identifier for hierarchical grouping - optional';
COMMENT ON COLUMN nhi.ai_agent.display_name IS 'Human-readable name for the agent. Must be unique per tenant across both ai_agent and agent_pending — cross-table uniqueness enforced at application layer.';
COMMENT ON COLUMN nhi.ai_agent.agent_description IS 'Detailed description of agent purpose, function, and usage context';
COMMENT ON COLUMN nhi.ai_agent.status IS 'Current operational state of the agent. Values: ACTIVE (operational), INACTIVE (disabled), SUSPENDED (temporarily blocked)';
COMMENT ON COLUMN nhi.ai_agent.created_by IS 'User ID or client ID who created the agent - maps to SCIM meta.createdBy';
COMMENT ON COLUMN nhi.ai_agent.created_at IS 'Timestamp when the agent was created - maps to SCIM meta.created';
COMMENT ON COLUMN nhi.ai_agent.updated_by IS 'User ID or client ID who last updated the agent - maps to SCIM meta.lastModifiedBy';
COMMENT ON COLUMN nhi.ai_agent.updated_at IS 'Timestamp of last modification - maps to SCIM meta.lastModified';
COMMENT ON COLUMN nhi.ai_agent.location_uri IS 'URI location of the agent resource - maps to SCIM meta.location';
COMMENT ON COLUMN nhi.ai_agent.version IS 'ETag version for optimistic concurrency control - maps to SCIM meta.version';

-- ============================================================================
-- Column Comments: agent_owner
-- ============================================================================
COMMENT ON COLUMN nhi.agent_owner.partition_id IS 'Partition identifier matching parent ai_agent';
COMMENT ON COLUMN nhi.agent_owner.tenant_id IS 'Tenant UUID for multi-tenancy isolation';
COMMENT ON COLUMN nhi.agent_owner.agent_id IS 'Foreign key to ai_agent.agent_id';
COMMENT ON COLUMN nhi.agent_owner.owner_id IS 'Identifier of the user or group who owns and is responsible for this agent';
COMMENT ON COLUMN nhi.agent_owner.owner_type IS 'Type of owner entity. Values: user, group';
COMMENT ON COLUMN nhi.agent_owner.ref_uri IS 'Full URI reference to the owner resource. Format: /Users/{id} or /Groups/{id}';

-- ============================================================================
-- Column Comments: agent_auth_method
-- ============================================================================
COMMENT ON COLUMN nhi.agent_auth_method.partition_id IS 'Partition identifier matching parent ai_agent';
COMMENT ON COLUMN nhi.agent_auth_method.tenant_id IS 'Tenant UUID for multi-tenancy isolation';
COMMENT ON COLUMN nhi.agent_auth_method.agent_id IS 'Foreign key to ai_agent.agent_id';
COMMENT ON COLUMN nhi.agent_auth_method.auth_type IS 'Type of authentication mechanism. Values: api_key, certificate, oauth2';
COMMENT ON COLUMN nhi.agent_auth_method.auth_name IS 'Unique identifier for this auth method within the agent. Example: prod-api-key-1, backup-cert';
COMMENT ON COLUMN nhi.agent_auth_method.auth_attributes IS 'Additional metadata specific to the auth method type. Format varies by auth_type';
COMMENT ON COLUMN nhi.agent_auth_method.activated_on IS 'Timestamp when this auth method was activated and became usable. Used for audit trails and tracking credential lifecycle';
COMMENT ON COLUMN nhi.agent_auth_method.expiry IS 'Expiration timestamp for this auth method. Used for credential rotation and compliance. NULL means no expiration';

-- ============================================================================
-- Column Comments: agent_oauth_client
-- ============================================================================
COMMENT ON COLUMN nhi.agent_oauth_client.partition_id IS 'Partition identifier matching parent ai_agent';
COMMENT ON COLUMN nhi.agent_oauth_client.tenant_id IS 'Tenant UUID for multi-tenancy isolation';
COMMENT ON COLUMN nhi.agent_oauth_client.agent_id IS 'Foreign key to ai_agent.agent_id';
COMMENT ON COLUMN nhi.agent_oauth_client.issuer_uri IS 'OAuth 2.0 authorization server issuer URI';
COMMENT ON COLUMN nhi.agent_oauth_client.client_id IS 'OAuth 2.0 client identifier assigned by the OAuth provider';
COMMENT ON COLUMN nhi.agent_oauth_client.purposes IS 'Business purposes for this OAuth client. Examples: api_access, service_integration';

-- ============================================================================
-- Column Comments: agent_permission
-- ============================================================================
COMMENT ON COLUMN nhi.agent_permission.partition_id IS 'Partition identifier matching parent ai_agent';
COMMENT ON COLUMN nhi.agent_permission.tenant_id IS 'Tenant UUID for multi-tenancy isolation';
COMMENT ON COLUMN nhi.agent_permission.agent_id IS 'Foreign key to ai_agent.agent_id';
COMMENT ON COLUMN nhi.agent_permission.value IS 'Permission identifier. Examples: role name, OAuth scope, entitlement ID';
COMMENT ON COLUMN nhi.agent_permission.permission_type IS 'Classification of permission. Values: role, scope, entitlement';

-- ============================================================================
-- Column Comments: agent_group
-- ============================================================================
COMMENT ON COLUMN nhi.agent_group.partition_id IS 'Partition identifier matching parent ai_agent';
COMMENT ON COLUMN nhi.agent_group.tenant_id IS 'Tenant UUID for multi-tenancy isolation';
COMMENT ON COLUMN nhi.agent_group.agent_id IS 'Foreign key to ai_agent.agent_id';
COMMENT ON COLUMN nhi.agent_group.group_id IS 'UUID of the group this agent belongs to';
COMMENT ON COLUMN nhi.agent_group.group_type IS 'Type of group membership. Affects permission evaluation';
COMMENT ON COLUMN nhi.agent_group.ref_uri IS 'Full URI reference to the group resource. Format: /Groups/{group_id}';

-- ============================================================================
-- Column Comments: agent_tag
-- ============================================================================
COMMENT ON COLUMN nhi.agent_tag.partition_id IS 'Partition identifier matching parent ai_agent';
COMMENT ON COLUMN nhi.agent_tag.tenant_id IS 'Tenant UUID for multi-tenancy isolation';
COMMENT ON COLUMN nhi.agent_tag.agent_id IS 'Foreign key to ai_agent.agent_id';
COMMENT ON COLUMN nhi.agent_tag.tag IS 'Tag value for categorization and filtering - maps to SCIM tags array element';

-- ============================================================================
-- Column Comments: agent_protocol
-- ============================================================================
COMMENT ON COLUMN nhi.agent_protocol.partition_id IS 'Partition identifier matching parent ai_agent';
COMMENT ON COLUMN nhi.agent_protocol.tenant_id IS 'Tenant UUID for multi-tenancy isolation';
COMMENT ON COLUMN nhi.agent_protocol.agent_id IS 'Foreign key to ai_agent.agent_id';
COMMENT ON COLUMN nhi.agent_protocol.protocol_type IS 'Protocol type identifier. Examples: SAML, OIDC, WS-Fed';
COMMENT ON COLUMN nhi.agent_protocol.spec_uri IS 'URI to the protocol specification - maps to SCIM protocols.specUri';

-- ============================================================================
-- Column Comments: agent_external_id
-- ============================================================================
COMMENT ON COLUMN nhi.agent_external_id.partition_id IS 'Partition identifier matching parent ai_agent';
COMMENT ON COLUMN nhi.agent_external_id.tenant_id IS 'Tenant UUID for multi-tenancy isolation';
COMMENT ON COLUMN nhi.agent_external_id.agent_id IS 'Foreign key to ai_agent.agent_id';
COMMENT ON COLUMN nhi.agent_external_id.external_id IS 'External system identifier. Must be unique within a tenant across all agents. Same external_id may exist in different tenants.';

-- ============================================================================
-- Column Comments: agent_lifecycle
-- ============================================================================
COMMENT ON COLUMN nhi.agent_lifecycle.partition_id IS 'Partition identifier (1) matching the parent ai_agent partition';
COMMENT ON COLUMN nhi.agent_lifecycle.tenant_id IS 'Tenant UUID for multi-tenancy isolation';
COMMENT ON COLUMN nhi.agent_lifecycle.agent_id IS 'UUID of the agent — FK to ai_agent.agent_id';
COMMENT ON COLUMN nhi.agent_lifecycle.expiration_date IS 'Timestamp when the agent expires. Scheduler hard deletes the agent when expiration_date < NOW(). NULL means the agent does not expire.';
COMMENT ON COLUMN nhi.agent_lifecycle.updated_at IS 'Timestamp of last modification. Updated when expiration_date is changed via PUT.';

-- ============================================================================
-- Column Comments: agent_pending
-- ============================================================================
COMMENT ON COLUMN nhi.agent_pending.partition_id IS 'Partition identifier (1) — must match the target partition in ai_agent on activation';
COMMENT ON COLUMN nhi.agent_pending.tenant_id IS 'Tenant UUID for multi-tenancy isolation';
COMMENT ON COLUMN nhi.agent_pending.agent_id IS 'UUID pre-assigned at creation. Used as FK by child tables immediately. Becomes the PK in ai_agent on activation.';
COMMENT ON COLUMN nhi.agent_pending.display_name IS 'Human-readable agent name. Unique within tenant across both agent_pending and ai_agent — cross-table uniqueness enforced at application layer.';
COMMENT ON COLUMN nhi.agent_pending.activation_date IS 'Future timestamp when this agent goes live. Always set for pending agents. Scheduler inserts into ai_agent when activation_date <= NOW().';
COMMENT ON COLUMN nhi.agent_pending.expiration_date IS 'Carried forward to agent_lifecycle on activation. NULL means no expiry.';
COMMENT ON COLUMN nhi.agent_pending.created_by IS 'User ID or client ID who created the agent - maps to SCIM meta.createdBy';
COMMENT ON COLUMN nhi.agent_pending.created_at IS 'Timestamp when the pending agent was created - maps to SCIM meta.created';
COMMENT ON COLUMN nhi.agent_pending.version IS 'ETag version for optimistic concurrency control - maps to SCIM meta.version';
-- ============================================================
-- Source: containers/ais/postgres/ddl/registry_config.sql
-- ============================================================
/*
 * IBM Confidential
 * PID 5725-V89 5725-V90 5737-F02
 *
 * Copyright IBM Corp. 2026
 */

-- Agent Registry component configuration (/v1.0/config/registry).
-- One JSON document per (tenant, realm). Only partition_id 1 is used for now.

CREATE SCHEMA IF NOT EXISTS nhi;

CREATE TABLE IF NOT EXISTS nhi.registry_config (
    partition_id   INTEGER      NOT NULL,
    tenant_id      UUID         NOT NULL,
    realm_id       TEXT         NOT NULL DEFAULT 'default',
    config_data    JSONB        NOT NULL,
    created_at     TIMESTAMPTZ  NOT NULL DEFAULT now(),
    updated_at     TIMESTAMPTZ  NOT NULL DEFAULT now(),
    CONSTRAINT pk_registry_config PRIMARY KEY (partition_id, tenant_id, realm_id)
) PARTITION BY LIST (partition_id);

CREATE TABLE IF NOT EXISTS nhi.registry_config_1
    PARTITION OF nhi.registry_config FOR VALUES IN (1) WITH (fillfactor = 90);

COMMENT ON TABLE  nhi.registry_config IS
    'Agent Registry configuration document, one per tenant and realm.';
COMMENT ON COLUMN nhi.registry_config.partition_id IS
    'Partition discriminator. Currently always 1.';
COMMENT ON COLUMN nhi.registry_config.tenant_id IS
    'UUID of the owning tenant.';
COMMENT ON COLUMN nhi.registry_config.realm_id IS
    'Realm the configuration applies to. Only "default" is used for now.';
COMMENT ON COLUMN nhi.registry_config.config_data IS
    'Registry configuration document. Each top-level key is an independent section (e.g. ownerValidation).';
COMMENT ON COLUMN nhi.registry_config.created_at IS
    'Timestamp when the configuration was first stored.';
COMMENT ON COLUMN nhi.registry_config.updated_at IS
    'Timestamp when the configuration was last modified.';

-- ============================================================
-- Source: containers/ais/postgres/ddl/server_connections.sql
-- ============================================================
/*
 * IBM Confidential
 * PID 5725-V89 5725-V90 5737-F02
 *
 * Copyright IBM Corp. 2026
 */

-- Server connection definitions (HTTP and LDAP), managed by the core-go
-- pkg/server_connections package (v0.0.11+). Connections are identified by
-- name; there is no id column. Only partition_id 1 is used for now.
--
-- NOTE: CREATE TABLE IF NOT EXISTS does not alter an existing table. Dev
-- databases created from the previous layout (with an id column) must be
-- reset: DROP TABLE nhi.server_connections CASCADE; then re-run this file.
-- To keep existing rows instead, run ../migration/server_connections_name_key.sql.

CREATE SCHEMA IF NOT EXISTS nhi;

CREATE TABLE IF NOT EXISTS nhi.server_connections (
    partition_id   INTEGER      NOT NULL,
    tenant_id      UUID         NOT NULL,
    name           TEXT         NOT NULL,
    type           TEXT         NOT NULL,   -- 'http' | 'ldap' | 'consent_provider'
    config_data    TEXT        NOT NULL,   -- HTTPConnectionConfig or LDAPConnectionConfig
    created_at     TIMESTAMPTZ  NOT NULL DEFAULT now(),
    updated_at     TIMESTAMPTZ  NOT NULL DEFAULT now(),
    CONSTRAINT pk_server_connections PRIMARY KEY (partition_id, tenant_id, name)
) PARTITION BY LIST (partition_id);

CREATE INDEX IF NOT EXISTS ix_server_connections_tenant
    ON nhi.server_connections (tenant_id);

CREATE TABLE IF NOT EXISTS nhi.server_connections_1
    PARTITION OF nhi.server_connections FOR VALUES IN (1) WITH (fillfactor = 90);

COMMENT ON TABLE  nhi.server_connections IS
    'Reusable outbound server connection definitions (HTTP and LDAP).';
COMMENT ON COLUMN nhi.server_connections.partition_id IS
    'Partition discriminator. Currently always 1.';
COMMENT ON COLUMN nhi.server_connections.tenant_id IS
    'UUID of the owning tenant.';
COMMENT ON COLUMN nhi.server_connections.name IS
    'Connection name; primary key component with (partition_id, tenant_id).';
COMMENT ON COLUMN nhi.server_connections.type IS
    'Connection type discriminator: http or ldap.';
COMMENT ON COLUMN nhi.server_connections.config_data IS
    'Type-specific configuration stored as JSON text. Shape is determined by the type column.';
COMMENT ON COLUMN nhi.server_connections.created_at IS
    'Timestamp when the connection was created.';
COMMENT ON COLUMN nhi.server_connections.updated_at IS
    'Timestamp when the connection was last modified.';
