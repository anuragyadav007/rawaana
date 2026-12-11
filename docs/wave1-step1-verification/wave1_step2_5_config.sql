\set ON_ERROR_STOP on
-- Step 2.5: approved, versioned business configuration. Apply after Step 2 v2.
CREATE ROLE owner_platform NOLOGIN;
CREATE SCHEMA platform AUTHORIZATION owner_platform;
REVOKE ALL ON SCHEMA platform FROM PUBLIC;
ALTER DEFAULT PRIVILEGES FOR ROLE owner_platform IN SCHEMA platform REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
GRANT USAGE ON SCHEMA platform TO owner_identity, owner_custody, owner_finance, owner_telemetry, owner_order, svc_identity;
GRANT USAGE ON SCHEMA identity TO owner_platform;
GRANT USAGE ON SCHEMA finance TO owner_platform;
GRANT EXECUTE ON FUNCTION identity.verify_session(UUID) TO owner_platform;
GRANT SELECT ON identity.positions, identity.user_positions TO owner_platform;
GRANT REFERENCES ON identity.users TO owner_platform;
GRANT SELECT (id, status) ON identity.users TO owner_platform;
GRANT SELECT (id, type, currency_code) ON finance.ledger_accounts TO owner_platform;

SET ROLE owner_platform;
CREATE TABLE platform.config_definitions (
    config_key TEXT PRIMARY KEY,
    value_type TEXT NOT NULL CHECK (value_type IN ('INTEGER','TEXT','TEXT_ARRAY','UUID')),
    min_integer BIGINT,
    max_integer BIGINT,
    proposer_department TEXT NOT NULL,
    approver_department TEXT NOT NULL,
    CHECK (min_integer IS NULL OR max_integer IS NULL OR min_integer <= max_integer)
);
CREATE TABLE platform.config_versions (
    config_key TEXT NOT NULL REFERENCES platform.config_definitions(config_key),
    scope_code TEXT NOT NULL DEFAULT 'GLOBAL',
    version INTEGER NOT NULL CHECK (version > 0),
    value JSONB NOT NULL,
    effective_from TIMESTAMPTZ NOT NULL,
    status TEXT NOT NULL CHECK (status IN ('PENDING_APPROVAL','APPROVED','REJECTED')),
    proposed_by UUID REFERENCES identity.users(id),
    proposed_reason TEXT NOT NULL CHECK (length(btrim(proposed_reason)) >= 20),
    approved_by UUID REFERENCES identity.users(id),
    approved_at TIMESTAMPTZ,
    PRIMARY KEY (config_key, scope_code, version),
    CHECK (scope_code = 'GLOBAL' OR scope_code ~ '^[A-Z]{2}$'),
    CHECK ((status = 'APPROVED') = (approved_at IS NOT NULL)),
    CHECK (approved_by IS NULL OR proposed_by IS DISTINCT FROM approved_by)
);
CREATE INDEX config_effective_lookup ON platform.config_versions
    (config_key, scope_code, effective_from DESC, version DESC) WHERE status = 'APPROVED';
CREATE TABLE platform.config_events (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    config_key TEXT NOT NULL,
    scope_code TEXT NOT NULL,
    version INTEGER NOT NULL,
    actor_user_id UUID REFERENCES identity.users(id),
    action TEXT NOT NULL CHECK (action IN ('PROPOSED','APPROVED','REJECTED')),
    reason TEXT NOT NULL CHECK (length(btrim(reason)) >= 20),
    recorded_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);
CREATE FUNCTION platform.reject_event_edit() RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = pg_temp AS $$
BEGIN RAISE EXCEPTION 'config_audit_is_append_only'; END;
$$;
CREATE TRIGGER config_events_append_only BEFORE UPDATE OR DELETE ON platform.config_events
    FOR EACH ROW EXECUTE FUNCTION platform.reject_event_edit();

CREATE FUNCTION platform.valid_value(p_type TEXT, p_value JSONB, p_min BIGINT, p_max BIGINT)
RETURNS BOOLEAN LANGUAGE plpgsql IMMUTABLE SET search_path = pg_temp AS $$
DECLARE v_number BIGINT;
BEGIN
    IF p_type = 'INTEGER' THEN
        IF jsonb_typeof(p_value) <> 'number' OR p_value::text !~ '^-?[0-9]+$' THEN RETURN FALSE; END IF;
        BEGIN v_number := (p_value::text)::bigint; EXCEPTION WHEN numeric_value_out_of_range THEN RETURN FALSE; END;
        RETURN (p_min IS NULL OR v_number >= p_min) AND (p_max IS NULL OR v_number <= p_max);
    ELSIF p_type = 'TEXT' THEN
        RETURN jsonb_typeof(p_value) = 'string' AND length(btrim(p_value #>> '{}')) > 0;
    ELSIF p_type = 'UUID' THEN
        RETURN jsonb_typeof(p_value) = 'string' AND (p_value #>> '{}') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
    ELSIF p_type = 'TEXT_ARRAY' THEN
        IF jsonb_typeof(p_value) <> 'array' OR jsonb_array_length(p_value) = 0 THEN RETURN FALSE; END IF;
        RETURN NOT EXISTS (SELECT FROM jsonb_array_elements(p_value) AS e(v) WHERE jsonb_typeof(e.v) <> 'string' OR length(btrim(e.v #>> '{}')) = 0);
    END IF;
    RETURN FALSE;
END;
$$;

CREATE FUNCTION platform.value(p_key TEXT, p_scope TEXT DEFAULT 'GLOBAL') RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = platform, pg_temp AS $$
DECLARE v_value JSONB;
BEGIN
    SELECT cv.value INTO v_value FROM platform.config_versions cv
    WHERE cv.config_key = p_key AND cv.scope_code IN (COALESCE(p_scope,'GLOBAL'), 'GLOBAL')
      AND cv.status = 'APPROVED' AND cv.effective_from <= now()
    ORDER BY (cv.scope_code = COALESCE(p_scope,'GLOBAL')) DESC, cv.effective_from DESC, cv.version DESC LIMIT 1;
    IF NOT FOUND THEN RAISE EXCEPTION 'required_config_missing: % / %', p_key, p_scope; END IF;
    RETURN v_value;
END;
$$;

CREATE FUNCTION platform.int_value(p_key TEXT, p_scope TEXT DEFAULT 'GLOBAL') RETURNS BIGINT
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = platform, pg_temp AS $$
    SELECT (platform.value(p_key, p_scope)::text)::bigint;
$$;
CREATE FUNCTION platform.text_value(p_key TEXT, p_scope TEXT DEFAULT 'GLOBAL') RETURNS TEXT
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = platform, pg_temp AS $$
    SELECT platform.value(p_key, p_scope) #>> '{}';
$$;

CREATE FUNCTION platform.has_position(p_user UUID, p_department TEXT) RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = platform, pg_temp AS $$
    SELECT EXISTS (SELECT FROM identity.user_positions up JOIN identity.positions p ON p.id = up.position_id
       WHERE up.user_id = p_user AND up.revoked_at IS NULL AND p.department = p_department
         AND p.scope_geo->>'type' = 'GLOBAL');
$$;

CREATE FUNCTION platform.propose_config(p_key TEXT, p_scope TEXT, p_value JSONB,
    p_effective_from TIMESTAMPTZ, p_reason TEXT, p_session UUID) RETURNS INTEGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = platform, pg_temp AS $$
DECLARE v_actor UUID; v_def RECORD; v_version INTEGER;
BEGIN
    SELECT s.user_id INTO v_actor FROM identity.verify_session(p_session) s
    JOIN identity.users u ON u.id=s.user_id WHERE u.status='ACTIVE';
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    SELECT * INTO v_def FROM platform.config_definitions WHERE config_key = p_key FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown_config_key'; END IF;
    IF NOT platform.has_position(v_actor, v_def.proposer_department) THEN RAISE EXCEPTION 'config_proposer_forbidden'; END IF;
    IF p_scope IS NULL OR (p_scope <> 'GLOBAL' AND p_scope !~ '^[A-Z]{2}$') THEN RAISE EXCEPTION 'invalid_config_scope'; END IF;
    IF p_effective_from IS NULL OR p_effective_from < now() - interval '1 minute' THEN RAISE EXCEPTION 'invalid_effective_time'; END IF;
    IF p_reason IS NULL OR length(btrim(p_reason)) < 20 THEN RAISE EXCEPTION 'config_reason_required'; END IF;
    IF NOT platform.valid_value(v_def.value_type, p_value, v_def.min_integer, v_def.max_integer) THEN RAISE EXCEPTION 'invalid_config_value'; END IF;
    IF p_key = 'labels.base_url' AND (p_value #>> '{}') !~ '^https://[^/?#]+/' THEN RAISE EXCEPTION 'invalid_label_url'; END IF;
    IF p_key IN ('finance.booking_revenue_account','finance.cash_account') AND NOT EXISTS (
       SELECT FROM finance.ledger_accounts a WHERE a.id = (p_value #>> '{}')::uuid
         AND a.type = CASE WHEN p_key='finance.booking_revenue_account' THEN 'REVENUE' ELSE 'ASSET' END
    ) THEN RAISE EXCEPTION 'invalid_finance_account_role'; END IF;
    SELECT coalesce(max(version),0)+1 INTO v_version FROM platform.config_versions WHERE config_key=p_key AND scope_code=p_scope;
    INSERT INTO platform.config_versions VALUES (p_key,p_scope,v_version,p_value,p_effective_from,'PENDING_APPROVAL',v_actor,p_reason,NULL,NULL);
    INSERT INTO platform.config_events(config_key,scope_code,version,actor_user_id,action,reason)
      VALUES(p_key,p_scope,v_version,v_actor,'PROPOSED',p_reason);
    RETURN v_version;
END;
$$;

CREATE FUNCTION platform.review_config(p_key TEXT, p_scope TEXT, p_version INTEGER,
    p_approve BOOLEAN, p_reason TEXT, p_session UUID) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = platform, pg_temp AS $$
DECLARE v_actor UUID; v_def RECORD; v_proposal RECORD;
BEGIN
    SELECT s.user_id INTO v_actor FROM identity.verify_session(p_session) s
    JOIN identity.users u ON u.id=s.user_id WHERE u.status='ACTIVE';
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid_session'; END IF;
    SELECT * INTO v_def FROM platform.config_definitions WHERE config_key=p_key;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown_config_key'; END IF;
    IF NOT platform.has_position(v_actor,v_def.approver_department) THEN RAISE EXCEPTION 'config_approver_forbidden'; END IF;
    IF p_reason IS NULL OR length(btrim(p_reason)) < 20 THEN RAISE EXCEPTION 'config_reason_required'; END IF;
    SELECT * INTO v_proposal FROM platform.config_versions WHERE config_key=p_key AND scope_code=p_scope AND version=p_version FOR UPDATE;
    IF NOT FOUND OR v_proposal.status <> 'PENDING_APPROVAL' THEN RAISE EXCEPTION 'proposal_not_pending'; END IF;
    IF v_proposal.proposed_by = v_actor THEN RAISE EXCEPTION 'maker_checker_conflict'; END IF;
    IF p_approve AND p_key = 'tracking.fuzz_radius_min_meters' AND EXISTS (
       SELECT FROM platform.config_versions c WHERE c.config_key='tracking.fuzz_radius_max_meters'
         AND c.status='APPROVED' AND c.scope_code IN (p_scope,'GLOBAL')
         AND (c.value::text)::bigint < (v_proposal.value::text)::bigint
    ) THEN RAISE EXCEPTION 'invalid_fuzz_radius_pair'; END IF;
    IF p_approve AND p_key = 'tracking.fuzz_radius_max_meters' AND EXISTS (
       SELECT FROM platform.config_versions c WHERE c.config_key='tracking.fuzz_radius_min_meters'
         AND c.status='APPROVED' AND c.scope_code IN (p_scope,'GLOBAL')
         AND (c.value::text)::bigint > (v_proposal.value::text)::bigint
    ) THEN RAISE EXCEPTION 'invalid_fuzz_radius_pair'; END IF;
    UPDATE platform.config_versions SET status=CASE WHEN p_approve THEN 'APPROVED' ELSE 'REJECTED' END,
      approved_by=v_actor, approved_at=CASE WHEN p_approve THEN now() ELSE NULL END
      WHERE config_key=p_key AND scope_code=p_scope AND version=p_version;
    INSERT INTO platform.config_events(config_key,scope_code,version,actor_user_id,action,reason)
      VALUES(p_key,p_scope,p_version,v_actor,CASE WHEN p_approve THEN 'APPROVED' ELSE 'REJECTED' END,p_reason);
END;
$$;

-- Baseline values preserve Step 1/2 behaviour. Production changes require proposal and approval.
INSERT INTO platform.config_definitions VALUES
 ('otp.max_attempts','INTEGER',1,20,'TRUST','TRUST'),
 ('session.merchant_api_ttl_minutes','INTEGER',1,1440,'TRUST','TRUST'),
 ('api.hmac_max_skew_seconds','INTEGER',1,3600,'TRUST','TRUST'),
 ('payment.intent_ttl_minutes','INTEGER',1,1440,'FINANCE','FINANCE'),
 ('billing.volumetric_divisor','INTEGER',1000,20000,'GROWTH','FINANCE'),
 ('tracking.fuzz_radius_min_meters','INTEGER',100,10000,'OPS','TRUST'),
 ('tracking.fuzz_radius_max_meters','INTEGER',100,20000,'OPS','TRUST'),
 ('tracking.observation_event_types','TEXT_ARRAY',NULL,NULL,'OPS','TRUST'),
 ('branding.waybill_prefix','TEXT',NULL,NULL,'GROWTH','OPS'),
 ('labels.base_url','TEXT',NULL,NULL,'OPS','OPS'),
 ('payment.provider','TEXT',NULL,NULL,'FINANCE','FINANCE'),
 ('finance.booking_revenue_account','UUID',NULL,NULL,'FINANCE','FINANCE'),
 ('finance.cash_account','UUID',NULL,NULL,'FINANCE','FINANCE'),
 ('app.bind_clients','TEXT_ARRAY',NULL,NULL,'OPS','TRUST'),
 ('app.allocate_clients','TEXT_ARRAY',NULL,NULL,'OPS','TRUST');
INSERT INTO platform.config_versions(config_key,scope_code,version,value,effective_from,status,proposed_reason,approved_at)
VALUES
 ('otp.max_attempts','GLOBAL',1,'5','2000-01-01','APPROVED','Initial signed-off Step 1 baseline',now()),
 ('session.merchant_api_ttl_minutes','GLOBAL',1,'15','2000-01-01','APPROVED','Initial signed-off Step 2 baseline',now()),
 ('api.hmac_max_skew_seconds','GLOBAL',1,'300','2000-01-01','APPROVED','Initial signed-off Step 2 baseline',now()),
 ('payment.intent_ttl_minutes','GLOBAL',1,'15','2000-01-01','APPROVED','Initial signed-off Step 2 baseline',now()),
 ('billing.volumetric_divisor','GLOBAL',1,'5000','2000-01-01','APPROVED','Initial signed-off Step 2 baseline',now()),
 ('tracking.fuzz_radius_min_meters','GLOBAL',1,'1000','2000-01-01','APPROVED','Initial signed-off Step 1 baseline',now()),
 ('tracking.fuzz_radius_max_meters','GLOBAL',1,'2000','2000-01-01','APPROVED','Initial signed-off Step 1 baseline',now()),
 ('tracking.observation_event_types','GLOBAL',1,'["SCAN_BIND","HUB_INTAKE","LOAD_VEHICLE","UNLOAD_VEHICLE","HANDOVER_TO_RIDER","DELIVERY_ATTEMPT"]','2000-01-01','APPROVED','Initial signed-off Step 1 baseline',now()),
 ('branding.waybill_prefix','GLOBAL',1,'"RW-"','2000-01-01','APPROVED','Initial signed-off Step 2 baseline',now()),
 ('labels.base_url','GLOBAL',1,'"https://labels.rawaana.in/v1/"','2000-01-01','APPROVED','Initial signed-off Step 2 baseline',now()),
 ('payment.provider','GLOBAL',1,'"RAZORPAY"','2000-01-01','APPROVED','Initial signed-off Step 2 baseline',now()),
 ('finance.booking_revenue_account','GLOBAL',1,'"00000000-0000-0000-0000-00000000e001"','2000-01-01','APPROVED','Initial signed-off Step 2 baseline',now()),
 ('finance.cash_account','GLOBAL',1,'"00000000-0000-0000-0000-00000000e002"','2000-01-01','APPROVED','Initial signed-off Step 2 baseline',now()),
 ('app.bind_clients','GLOBAL',1,'["RAWAANA_RIDER","RAWAANA_HUB","RAWAANA_FRANCHISE"]','2000-01-01','APPROVED','Initial signed-off Step 1 baseline',now()),
 ('app.allocate_clients','GLOBAL',1,'["RAWAANA_CUSTOMER","RAWAANA_HUB","RAWAANA_FRANCHISE","RAWAANA_ADMIN"]','2000-01-01','APPROVED','Initial signed-off Step 1 baseline',now());
RESET ROLE;

REVOKE ALL ON ALL TABLES IN SCHEMA platform FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA platform FROM PUBLIC;
GRANT EXECUTE ON FUNCTION platform.value(TEXT,TEXT), platform.int_value(TEXT,TEXT), platform.text_value(TEXT,TEXT)
  TO owner_identity, owner_custody, owner_finance, owner_telemetry, owner_order, svc_identity;
GRANT EXECUTE ON FUNCTION platform.has_position(UUID,TEXT), platform.valid_value(TEXT,JSONB,BIGINT,BIGINT) TO owner_platform;
GRANT EXECUTE ON FUNCTION platform.propose_config(TEXT,TEXT,JSONB,TIMESTAMPTZ,TEXT,UUID),
  platform.review_config(TEXT,TEXT,INTEGER,BOOLEAN,TEXT,UUID) TO svc_identity;
