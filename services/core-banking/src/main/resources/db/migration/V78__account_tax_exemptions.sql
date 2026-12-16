-- =============================================================================
-- V78 (increment 85, ADR-0085): withholding tax exemptions for one savings account.
--
--   AX1 an exemption names one of the member's savings accounts, or none (all the member's accounts, as before);
--       the account belongs to the member, is not closed when asked for, and never changes once requested
--   AX2 a member has at most one open (pending or active) exemption per account, and a member-wide open exemption
--       excludes every account exemption for that member (and the other way round)
--   AX3 the tax rate in force for an account is 0 only under an exemption for the member's accounts or that account
-- =============================================================================

ALTER TABLE savings.tax_exemption ADD COLUMN account_id uuid;
ALTER TABLE savings.tax_exemption
    ADD CONSTRAINT tax_exemption_account_fk FOREIGN KEY (tenant_id, account_id) REFERENCES savings.deposit_account (tenant_id, account_id);

-- AX2: one open exemption per member and account (member-wide counts as its own key); overlap checked below.
DROP INDEX savings.tax_exemption_one_open;
CREATE UNIQUE INDEX tax_exemption_one_open ON savings.tax_exemption
    (tenant_id, customer_id, COALESCE(account_id, '00000000-0000-0000-0000-000000000000'::uuid))
    WHERE status IN ('PENDING', 'ACTIVE');

-- AX1, AX2 on insert; account_id joins the fields that never change.
DO $$
DECLARE
    src text;
BEGIN
    src := pg_get_functiondef('savings.guard_tax_exemption()'::regprocedure);
    IF position('NEW.revoked_on IS DISTINCT FROM v_today' IN src) = 0
       OR position('exemptions start PENDING'' USING ERRCODE = ''P0001'';
        END IF;' IN src) = 0 THEN
        RAISE EXCEPTION 'V78: savings.guard_tax_exemption() is not the V62 version';
    END IF;
    src := replace(src,
        'exemptions start PENDING'' USING ERRCODE = ''P0001'';
        END IF;',
        'exemptions start PENDING'' USING ERRCODE = ''P0001'';
        END IF;
        -- V78 AX1, AX2
        PERFORM pg_advisory_xact_lock(hashtextextended(''tax_exemption:'' || NEW.tenant_id::text || '':'' || NEW.customer_id::text, 0));
        IF NEW.account_id IS NOT NULL THEN
            IF NOT EXISTS (SELECT 1 FROM savings.deposit_account a
                            WHERE a.tenant_id = NEW.tenant_id AND a.account_id = NEW.account_id
                              AND a.customer_id = NEW.customer_id) THEN
                RAISE EXCEPTION ''TAX_EXEMPTION_ACCOUNT: the account is not this member''''s'' USING ERRCODE = ''P0001'';
            END IF;
            IF EXISTS (SELECT 1 FROM savings.deposit_account a
                        WHERE a.tenant_id = NEW.tenant_id AND a.account_id = NEW.account_id AND a.status = ''CLOSED'') THEN
                RAISE EXCEPTION ''TAX_EXEMPTION_ACCOUNT: the account is closed'' USING ERRCODE = ''P0001'';
            END IF;
            IF EXISTS (SELECT 1 FROM savings.tax_exemption x
                        WHERE x.tenant_id = NEW.tenant_id AND x.customer_id = NEW.customer_id AND x.account_id IS NULL
                          AND x.status IN (''PENDING'', ''ACTIVE'')) THEN
                RAISE EXCEPTION ''TAX_EXEMPTION_OVERLAP: the member already has an exemption for all accounts pending or active''
                    USING ERRCODE = ''P0001'';
            END IF;
        ELSIF EXISTS (SELECT 1 FROM savings.tax_exemption x
                       WHERE x.tenant_id = NEW.tenant_id AND x.customer_id = NEW.customer_id AND x.account_id IS NOT NULL
                         AND x.status IN (''PENDING'', ''ACTIVE'')) THEN
            RAISE EXCEPTION ''TAX_EXEMPTION_OVERLAP: the member already has an exemption for one account pending or active''
                USING ERRCODE = ''P0001'';
        END IF;');
    src := replace(src,
        'IF (NEW.exemption_id, NEW.customer_id, NEW.certificate_ref,',
        'IF NEW.account_id IS DISTINCT FROM OLD.account_id THEN
        RAISE EXCEPTION ''TAX_EXEMPTION_FINAL: the request never changes'' USING ERRCODE = ''P0001'';
    END IF;
    IF (NEW.exemption_id, NEW.customer_id, NEW.certificate_ref,');
    IF position('V78 AX1' IN src) = 0 OR position('NEW.account_id IS DISTINCT FROM OLD.account_id' IN src) = 0 THEN
        RAISE EXCEPTION 'V78: could not change savings.guard_tax_exemption()';
    END IF;
    EXECUTE src;
END $$;

-- AX3
CREATE OR REPLACE FUNCTION savings.tax_rate_for(p_tenant uuid, p_account uuid, p_date date) RETURNS numeric
    LANGUAGE sql STABLE
AS $$
    SELECT CASE WHEN EXISTS (
                SELECT 1 FROM savings.tax_exemption x
                 WHERE x.tenant_id = a.tenant_id AND x.customer_id = a.customer_id
                   AND (x.account_id IS NULL OR x.account_id = a.account_id)
                   AND (x.status = 'ACTIVE' OR (x.status = 'REVOKED' AND p_date < x.revoked_on))
                   AND p_date >= x.valid_from AND (x.valid_to IS NULL OR p_date <= x.valid_to))
           THEN 0 ELSE p.withholding_tax_rate END
      FROM savings.deposit_account a
      JOIN savings.deposit_product p ON p.tenant_id = a.tenant_id AND p.product_code = a.product_code
     WHERE a.tenant_id = p_tenant AND a.account_id = p_account
$$;
