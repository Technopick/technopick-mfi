-- =============================================================================
-- V76 (increment 83, ADR-0083): a fee on member exits.
--
--   XF1 finance sets a flat exit fee (0 by default, at most 100,000) and its fee income account (an active, postable
--       INCOME account), in the exit settings
--   XF2 an approved exit records the fee charged: the fee in force, but never more than the member's refund; the
--       refund payable (refund_total) is what is left after it
--   XF3 the exit entry credits fee income with exactly the fee, and refunds payable with exactly the refund (the exit
--       check is redefined to count both; every earlier rule is kept)
-- Exits approved before this change carry a fee of 0.
-- =============================================================================

ALTER TABLE membership.exit_settings
    ADD COLUMN exit_fee numeric(19,4) NOT NULL DEFAULT 0 CHECK (exit_fee >= 0 AND exit_fee <= 100000),
    ADD COLUMN gl_exit_fee_income varchar(40),
    ADD CONSTRAINT exit_settings_fee_account FOREIGN KEY (tenant_id, gl_exit_fee_income)
        REFERENCES ledger.gl_account (tenant_id, account_code),
    ADD CONSTRAINT exit_settings_fee_needs_account CHECK (exit_fee = 0 OR gl_exit_fee_income IS NOT NULL);

CREATE FUNCTION membership.guard_exit_fee_settings() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.gl_exit_fee_income IS NOT NULL AND NOT EXISTS (
            SELECT 1 FROM ledger.gl_account g
             WHERE g.tenant_id = NEW.tenant_id AND g.account_code = NEW.gl_exit_fee_income
               AND g.account_class = 'INCOME' AND g.postable AND g.status = 'ACTIVE') THEN
        RAISE EXCEPTION 'EXIT_FEE_ACCOUNT: % is not an active, postable INCOME account', NEW.gl_exit_fee_income
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER exit_settings_fee_guard BEFORE INSERT OR UPDATE ON membership.exit_settings
    FOR EACH ROW EXECUTE FUNCTION membership.guard_exit_fee_settings();

ALTER TABLE membership.exit_request
    ADD COLUMN exit_fee numeric(19,4) NOT NULL DEFAULT 0 CHECK (exit_fee >= 0),
    ADD COLUMN gl_exit_fee_income varchar(40),
    ADD CONSTRAINT exit_request_fee_account FOREIGN KEY (tenant_id, gl_exit_fee_income)
        REFERENCES ledger.gl_account (tenant_id, account_code),
    ADD CONSTRAINT exit_request_fee_needs_account CHECK (exit_fee = 0 OR gl_exit_fee_income IS NOT NULL),
    ADD CONSTRAINT exit_request_fee_on_approval CHECK (exit_fee = 0 OR status = 'APPROVED');

-- XF2 XF3: the settled accounts' refunds add up to the refund plus the fee; the fee is the one in force, capped at what
-- the member had; the entry credits fee income and refunds payable exactly.
CREATE OR REPLACE FUNCTION membership.check_exit() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_open int;
    v_rows int;
    v_total numeric;
    v_bad int;
    v_refund_cr numeric;
    v_other int;
    v_fee numeric;
    v_fee_gl varchar;
BEGIN
    IF NEW.status <> 'APPROVED' THEN
        RETURN NULL;
    END IF;
    IF (SELECT status FROM customer.customer WHERE tenant_id = NEW.tenant_id AND customer_id = NEW.customer_id) <> 'EXITED' THEN
        RAISE EXCEPTION 'EXIT_INCOMPLETE: the member must be EXITED' USING ERRCODE = 'P0001';
    END IF;
    SELECT count(*) INTO v_open FROM savings.deposit_account
     WHERE tenant_id = NEW.tenant_id AND customer_id = NEW.customer_id AND status <> 'CLOSED';
    SELECT count(*), COALESCE(sum(refund), 0) INTO v_rows, v_total FROM membership.exit_account
     WHERE tenant_id = NEW.tenant_id AND exit_id = NEW.exit_id;
    IF v_open > 0 OR v_total <> NEW.refund_total + NEW.exit_fee OR v_rows <> (SELECT count(*) FROM savings.deposit_account d
            JOIN membership.exit_account x ON x.tenant_id = d.tenant_id AND x.account_id = d.account_id
           WHERE d.tenant_id = NEW.tenant_id AND d.customer_id = NEW.customer_id AND x.exit_id = NEW.exit_id) THEN
        RAISE EXCEPTION 'EXIT_INCOMPLETE: % account(s) still open; settled % totalling % against % plus a fee of %', v_open, v_rows,
            v_total, NEW.refund_total, NEW.exit_fee USING ERRCODE = 'P0001';
    END IF;
    -- XF2: the fee in force, never more than the member had
    SELECT s.exit_fee, s.gl_exit_fee_income INTO v_fee, v_fee_gl FROM membership.exit_settings s WHERE s.tenant_id = NEW.tenant_id;
    IF NEW.exit_fee <> least(COALESCE(v_fee, 0), v_total)
       OR (NEW.exit_fee > 0 AND NEW.gl_exit_fee_income IS DISTINCT FROM v_fee_gl) THEN
        RAISE EXCEPTION 'EXIT_FEE: the fee charged (%) must be the exit fee in force (%) capped at the refund (%), to %',
            NEW.exit_fee, COALESCE(v_fee, 0), v_total, v_fee_gl USING ERRCODE = 'P0001';
    END IF;
    -- every settled account's balance and interest leave in the exit entry, which credits refunds payable by the refund
    SELECT count(*) INTO v_bad FROM membership.exit_account x
      JOIN savings.deposit_account a ON a.tenant_id = x.tenant_id AND a.account_id = x.account_id
     WHERE x.tenant_id = NEW.tenant_id AND x.exit_id = NEW.exit_id
       AND (COALESCE((SELECT sum(CASE l.side WHEN 'D' THEN l.amount ELSE -l.amount END) FROM ledger.journal_line l
                       WHERE l.tenant_id = x.tenant_id AND l.entry_id = NEW.entry_id AND l.subledger_account_id = x.account_id), 0)
            <> x.balance);
    SELECT COALESCE(sum(CASE side WHEN 'C' THEN amount ELSE -amount END) FILTER (WHERE account_code = NEW.gl_refunds_payable), 0)
      INTO v_refund_cr FROM ledger.journal_line WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id;
    -- interest payable debited, tax credited per product account, and fee income credited, exactly
    SELECT count(*) INTO v_other FROM (
        SELECT g.code, sum(g.amount) AS expected FROM (
            SELECT p.gl_interest_payable AS code, x.interest_gross AS amount
              FROM membership.exit_account x
              JOIN savings.deposit_account a ON a.tenant_id = x.tenant_id AND a.account_id = x.account_id
              JOIN savings.deposit_product p ON p.tenant_id = a.tenant_id AND p.product_code = a.product_code
             WHERE x.tenant_id = NEW.tenant_id AND x.exit_id = NEW.exit_id AND x.interest_gross > 0
            UNION ALL
            SELECT p.gl_withholding_tax, -x.interest_tax
              FROM membership.exit_account x
              JOIN savings.deposit_account a ON a.tenant_id = x.tenant_id AND a.account_id = x.account_id
              JOIN savings.deposit_product p ON p.tenant_id = a.tenant_id AND p.product_code = a.product_code
             WHERE x.tenant_id = NEW.tenant_id AND x.exit_id = NEW.exit_id AND x.interest_tax > 0
            UNION ALL
            SELECT NEW.gl_exit_fee_income, -NEW.exit_fee WHERE NEW.exit_fee > 0) g
         GROUP BY g.code) e
      FULL JOIN (SELECT account_code AS code, sum(CASE side WHEN 'D' THEN amount ELSE -amount END) AS posted
                   FROM ledger.journal_line WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id
                    AND subledger_account_id IS NULL AND account_code <> NEW.gl_refunds_payable
                  GROUP BY account_code) p ON p.code = e.code
     WHERE COALESCE(e.expected, 0) <> COALESCE(p.posted, 0);
    IF v_bad > 0 OR v_refund_cr <> NEW.refund_total OR v_other > 0
       OR (NEW.entry_id IS NULL AND (NEW.refund_total <> 0 OR NEW.exit_fee <> 0))
       OR EXISTS (SELECT 1 FROM ledger.journal_line l WHERE l.tenant_id = NEW.tenant_id AND l.entry_id = NEW.entry_id
                     AND l.subledger_account_id IS NOT NULL
                     AND l.subledger_account_id NOT IN (SELECT account_id FROM membership.exit_account
                                                         WHERE tenant_id = NEW.tenant_id AND exit_id = NEW.exit_id)) THEN
        RAISE EXCEPTION 'EXIT_POSTING_MISMATCH: the exit entry does not settle the accounts exactly (refunds credited % of %, fee %)',
            v_refund_cr, NEW.refund_total, NEW.exit_fee USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;
