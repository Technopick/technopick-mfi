-- =============================================================================
-- V70 (increment 77, ADR-0077): the Reg 48 investment limits become settings finance can change, and every change
-- to the prudential settings is kept.
--
--   PS1 the land and buildings limit is never above the non-earning assets limit (which includes land and buildings)
--   PS2 every insert or change of a tenant's prudential settings is recorded by the database: who, when, and each
--       setting's value before and after; the record is never changed or deleted
-- =============================================================================

ALTER TABLE ledger.prudential_settings
    ADD CONSTRAINT prudential_settings_reg48_order CHECK (max_land_buildings_pct <= max_non_earning_pct);

CREATE TABLE ledger.prudential_settings_change (
    tenant_id   uuid          NOT NULL REFERENCES tenancy.tenant (tenant_id),
    change_no   bigint        GENERATED ALWAYS AS IDENTITY,
    changed_at  timestamptz   NOT NULL DEFAULT clock_timestamp(),
    changed_by  varchar(200)  NOT NULL,
    changes     jsonb         NOT NULL CHECK (jsonb_typeof(changes) = 'object'),
    PRIMARY KEY (tenant_id, change_no)
);

-- PS2: {setting: {"from": old, "to": new}} for every setting that differs (from is null on the first save).
CREATE FUNCTION ledger.record_prudential_settings_change() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_old jsonb := CASE WHEN TG_OP = 'UPDATE' THEN to_jsonb(OLD) ELSE '{}'::jsonb END;
    v_new jsonb := to_jsonb(NEW);
    v_changes jsonb;
BEGIN
    SELECT COALESCE(jsonb_object_agg(k, jsonb_build_object('from', v_old -> k, 'to', v_new -> k)), '{}'::jsonb)
      INTO v_changes
      FROM jsonb_object_keys(v_new) k
     WHERE k NOT IN ('tenant_id', 'updated_by', 'updated_at') AND (v_old -> k) IS DISTINCT FROM (v_new -> k);
    IF v_changes <> '{}'::jsonb THEN
        INSERT INTO ledger.prudential_settings_change (tenant_id, changed_by, changes) VALUES (NEW.tenant_id, NEW.updated_by, v_changes);
    END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER prudential_settings_history AFTER INSERT OR UPDATE ON ledger.prudential_settings
    FOR EACH ROW EXECUTE FUNCTION ledger.record_prudential_settings_change();

CREATE FUNCTION ledger.guard_prudential_settings_change() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'SETTINGS_HISTORY_FINAL: the history of prudential settings is never changed or deleted' USING ERRCODE = 'P0001';
END $$;
CREATE TRIGGER prudential_settings_change_final BEFORE UPDATE OR DELETE ON ledger.prudential_settings_change
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_prudential_settings_change();

ALTER TABLE ledger.prudential_settings_change ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger.prudential_settings_change FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON ledger.prudential_settings_change
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT ON ledger.prudential_settings_change TO mfi_app;
