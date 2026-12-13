-- =============================================================================
-- V75 (increment 82, ADR-0082): cancelling a manual journal's scheduled reversal, approved by a second person.
--
--   RC1 finance asks to cancel the reversal of a posted journal, with a reason (at least 10 characters), while its
--       reversal date is still after the business date and it is not reversed; one open request per journal
--   RC2 finance or a supervisor who did not ask approves or rejects it (a rejection needs a reason); approval is
--       refused once the reversal date has come or the journal is reversed; a request is never changed after its
--       decision and never deleted
--   RC3 a journal whose reversal cancellation is approved is never reversed (checked when the reversal is recorded);
--       end of day leaves it out
-- =============================================================================

CREATE TABLE ledger.reversal_cancellation (
    tenant_id        uuid          NOT NULL,
    cancellation_id  uuid          NOT NULL,
    journal_id       uuid          NOT NULL,
    reason           varchar(300)  NOT NULL CHECK (length(btrim(reason)) >= 10),
    status           varchar(10)   NOT NULL DEFAULT 'REQUESTED' CHECK (status IN ('REQUESTED', 'APPROVED', 'REJECTED')),
    requested_by     varchar(100)  NOT NULL,
    requested_at     timestamptz   NOT NULL DEFAULT clock_timestamp(),
    decided_by       varchar(100),
    decided_at       timestamptz,
    decision_reason  varchar(300),
    PRIMARY KEY (tenant_id, cancellation_id),
    FOREIGN KEY (tenant_id, journal_id) REFERENCES ledger.manual_journal (tenant_id, journal_id),
    CHECK ((status = 'REQUESTED') = (decided_by IS NULL)),
    CHECK ((decided_by IS NULL) = (decided_at IS NULL)),
    CHECK (decided_by IS NULL OR decided_by <> requested_by),
    CHECK (status <> 'REJECTED' OR length(btrim(COALESCE(decision_reason, ''))) >= 3)
);
CREATE UNIQUE INDEX reversal_cancellation_open ON ledger.reversal_cancellation (tenant_id, journal_id)
    WHERE status IN ('REQUESTED', 'APPROVED');

CREATE FUNCTION ledger.guard_reversal_cancellation() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    j ledger.manual_journal%ROWTYPE;
    v_today date;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'REVERSAL_CANCELLATION_FINAL: requests are never deleted' USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO j FROM ledger.manual_journal WHERE tenant_id = NEW.tenant_id AND journal_id = NEW.journal_id;
    SELECT current_date_ INTO v_today FROM tenancy.business_date WHERE tenant_id = NEW.tenant_id;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'REQUESTED' THEN
            RAISE EXCEPTION 'REVERSAL_CANCELLATION_STATUS: a request starts REQUESTED' USING ERRCODE = 'P0001';
        END IF;
        NEW.requested_at := clock_timestamp();
    ELSE
        IF OLD.status <> 'REQUESTED' THEN
            RAISE EXCEPTION 'REVERSAL_CANCELLATION_FINAL: the request is already %', OLD.status USING ERRCODE = 'P0001';
        END IF;
        IF (NEW.journal_id, NEW.reason, NEW.requested_by, NEW.requested_at) IS DISTINCT FROM
           (OLD.journal_id, OLD.reason, OLD.requested_by, OLD.requested_at) OR NEW.status NOT IN ('APPROVED', 'REJECTED') THEN
            RAISE EXCEPTION 'REVERSAL_CANCELLATION_FINAL: only the decision is recorded later' USING ERRCODE = 'P0001';
        END IF;
        NEW.decided_at := clock_timestamp();
        IF NEW.status = 'REJECTED' THEN
            RETURN NEW;
        END IF;
    END IF;
    -- asking and approving: the reversal must still be in the future
    IF j.status IS DISTINCT FROM 'POSTED' OR j.reverse_on IS NULL THEN
        RAISE EXCEPTION 'REVERSAL_CANCELLATION: only a posted journal with a reversal date has a reversal to cancel'
            USING ERRCODE = 'P0001';
    END IF;
    IF j.reverse_on <= v_today OR EXISTS (SELECT 1 FROM ledger.manual_journal_reversal r
                                           WHERE r.tenant_id = NEW.tenant_id AND r.journal_id = NEW.journal_id) THEN
        RAISE EXCEPTION 'REVERSAL_CANCELLATION_TOO_LATE: the reversal is dated % and the business date is %; it can no longer be cancelled',
            j.reverse_on, v_today USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER reversal_cancellation_guard BEFORE INSERT OR UPDATE OR DELETE ON ledger.reversal_cancellation
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_reversal_cancellation();

-- RC3: the reversal check refuses a cancelled reversal (in place, keeping every earlier rule).
DO $$
DECLARE
    v_def text := pg_get_functiondef('ledger.check_manual_journal_reversal()'::regprocedure);
    v_anchor text := $a$    IF e.source <> 'MANUAL_REVERSAL'$a$;
BEGIN
    IF position(v_anchor IN v_def) = 0 THEN
        RAISE EXCEPTION 'V75: ledger.check_manual_journal_reversal changed shape';
    END IF;
    EXECUTE replace(v_def, v_anchor, $b$    IF EXISTS (SELECT 1 FROM ledger.reversal_cancellation c
                WHERE c.tenant_id = NEW.tenant_id AND c.journal_id = NEW.journal_id AND c.status = 'APPROVED') THEN
        RAISE EXCEPTION 'MANUAL_JOURNAL_REVERSAL_CANCELLED: the reversal of this journal was cancelled' USING ERRCODE = 'P0001';
    END IF;
$b$ || v_anchor);
END $$;

ALTER TABLE ledger.reversal_cancellation ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger.reversal_cancellation FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON ledger.reversal_cancellation
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON ledger.reversal_cancellation TO mfi_app;
