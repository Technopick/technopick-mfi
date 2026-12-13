-- =============================================================================
-- V72 (increment 79, ADR-0079): closure payouts left unpaid too long.
--
--   PO1 finance sets the most business days an approved M-Pesa or bank closure payout may wait for its payment to be
--       recorded (default 5, 1 to 60), counted on the business date from the approval date
--   PO2 savings.closure_payouts_overdue lists the payouts waiting longer; the monitoring snapshot publishes how many
--       (closure_payouts_overdue), which raises MfiClosurePayoutOverdue
-- =============================================================================

ALTER TABLE savings.closure_settings
    ADD COLUMN max_payout_days int NOT NULL DEFAULT 5 CHECK (max_payout_days BETWEEN 1 AND 60);

-- PO2
CREATE FUNCTION savings.closure_payouts_overdue(p_tenant uuid)
    RETURNS TABLE (closure_id uuid, account_id uuid, payout_method varchar, payout numeric, approved_on date, days_waiting int)
    LANGUAGE sql STABLE
AS $$
    SELECT c.closure_id, c.account_id, c.payout_method, c.payout, c.business_date, (b.current_date_ - c.business_date)::int
      FROM savings.account_closure c
      JOIN tenancy.business_date b ON b.tenant_id = c.tenant_id
      LEFT JOIN savings.closure_settings s ON s.tenant_id = c.tenant_id
     WHERE c.tenant_id = p_tenant AND c.status = 'APPROVED' AND c.payout_method IN ('MPESA', 'BANK') AND c.payout > 0
       AND c.payment_entry_id IS NULL AND b.current_date_ - c.business_date > COALESCE(s.max_payout_days, 5)
$$;
GRANT EXECUTE ON FUNCTION savings.closure_payouts_overdue(uuid) TO mfi_app;

-- PO2: the monitoring snapshot gains the figure (in place, keeping every earlier figure).
DO $$
DECLARE
    v_def text := pg_get_functiondef('ops.health_snapshot()'::regprocedure);
    v_anchor text := $a$FROM savings.cash_orders_overdue(t.tenant_id);$a$;
BEGIN
    IF position(v_anchor IN v_def) = 0 THEN
        RAISE EXCEPTION 'V72: ops.health_snapshot changed shape';
    END IF;
    EXECUTE replace(v_def, v_anchor, $b$FROM savings.cash_orders_overdue(t.tenant_id)
        UNION ALL
        -- closure payouts approved and not paid within the allowed days (ADR-0079)
        SELECT t.code, 'closure_payouts_overdue', count(*)::numeric
          FROM savings.closure_payouts_overdue(t.tenant_id);$b$);
END $$;
REVOKE ALL ON FUNCTION ops.health_snapshot() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ops.health_snapshot() TO mfi_app;
