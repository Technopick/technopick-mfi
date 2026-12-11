-- Increment 56 (ADR-0056): counting a till the teller left open.
--
-- FC1  every count records who made it; the teller's own count, or a forced count by someone else with a reason
-- FC2  a forced count is always reviewed: it waits (CLOSING) even when it balances, and only a second person who is
--      neither the teller nor the counter may close it, with a reason
-- FC3  a forced count is note by note
-- FC4  who counted and why change only with the count itself (cleared when sent back for a recount)

ALTER TABLE savings.till_session
    ADD COLUMN counted_by    varchar(100),
    ADD COLUMN forced_reason varchar(300);

DO $$
DECLARE
    c text;
BEGIN
    SELECT conname INTO STRICT c FROM pg_constraint
     WHERE conrelid = 'savings.till_session'::regclass AND contype = 'c'
       AND pg_get_constraintdef(oid) LIKE '%''CLOSING''%variance <> %'
       AND pg_get_constraintdef(oid) NOT LIKE '%OPEN%';
    EXECUTE format('ALTER TABLE savings.till_session DROP CONSTRAINT %I', c);
END $$;

ALTER TABLE savings.till_session
    ADD CONSTRAINT till_session_closing_needs_review
        CHECK (status <> 'CLOSING' OR variance <> 0 OR COALESCE(counted_by, teller) <> teller),
    ADD CONSTRAINT till_session_counted_by
        CHECK ((status = 'OPEN') <= (counted_by IS NULL)),
    ADD CONSTRAINT till_session_forced_reason
        CHECK (COALESCE(counted_by, teller) = teller AND forced_reason IS NULL
               OR COALESCE(counted_by, teller) <> teller AND length(trim(coalesce(forced_reason, ''))) >= 3),
    ADD CONSTRAINT till_session_forced_approver
        CHECK (status <> 'CLOSED' OR COALESCE(counted_by, teller) = teller
               OR (variance_approved_by IS NOT NULL AND variance_approved_by <> counted_by
                   AND length(trim(coalesce(variance_reason, ''))) >= 3));

CREATE FUNCTION savings.guard_till_counter() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.counted_by IS NOT NULL OR NEW.forced_reason IS NOT NULL THEN
            RAISE EXCEPTION 'TILL_SESSION_STATUS: a new session has no count' USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status = 'OPEN' AND NEW.status IN ('CLOSING', 'CLOSED') THEN
        NEW.counted_by := COALESCE(NEW.counted_by, NEW.teller);
        IF NEW.counted_by <> NEW.teller THEN
            IF length(trim(coalesce(NEW.forced_reason, ''))) < 3 THEN
                RAISE EXCEPTION 'TILL_FORCED_REASON: say why the till is counted without its teller' USING ERRCODE = 'P0001';
            END IF;
            IF NEW.status <> 'CLOSING' THEN
                RAISE EXCEPTION 'TILL_FORCED_REVIEW: a till counted without its teller waits for a second person'
                    USING ERRCODE = 'P0001';
            END IF;
        ELSIF NEW.forced_reason IS NOT NULL THEN
            RAISE EXCEPTION 'TILL_FORCED_REASON: the teller''s own count has no forced reason' USING ERRCODE = 'P0001';
        END IF;
    ELSIF OLD.status = 'CLOSING' AND NEW.status = 'OPEN' THEN
        NEW.counted_by := NULL;
        NEW.forced_reason := NULL;
    ELSIF NEW.counted_by IS DISTINCT FROM OLD.counted_by OR NEW.forced_reason IS DISTINCT FROM OLD.forced_reason THEN
        RAISE EXCEPTION 'TILL_SESSION_IMMUTABLE: who counted changes only with the count' USING ERRCODE = 'P0001';
    END IF;
    IF NEW.status = 'CLOSED' AND OLD.status = 'CLOSING' AND COALESCE(NEW.counted_by, NEW.teller) <> NEW.teller
       AND (NEW.variance_approved_by IS NULL OR NEW.variance_approved_by IN (NEW.counted_by, NEW.teller)) THEN
        RAISE EXCEPTION 'TILL_FORCED_APPROVER: a second person, not the teller or the counter, closes a forced count'
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER till_session_counter BEFORE INSERT OR UPDATE ON savings.till_session
    FOR EACH ROW EXECUTE FUNCTION savings.guard_till_counter();

-- FC3, added to the commit-time count check of V47.
CREATE OR REPLACE FUNCTION savings.check_till_count() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    s savings.till_session%ROWTYPE;
    v_lines int;
    v_total numeric;
BEGIN
    SELECT * INTO s FROM savings.till_session WHERE tenant_id = NEW.tenant_id AND session_id = NEW.session_id;
    IF EXISTS (SELECT 1 FROM savings.till_count_line WHERE tenant_id = s.tenant_id AND session_id = s.session_id
                                                       AND count_no > s.count_no) THEN
        RAISE EXCEPTION 'TILL_COUNT_SESSION: count lines without the count they belong to' USING ERRCODE = 'P0001';
    END IF;
    IF s.status IN ('CLOSING', 'CLOSED') AND s.count_no > 0 THEN
        SELECT count(*), COALESCE(sum(denomination * quantity), 0) INTO v_lines, v_total FROM savings.till_count_line
         WHERE tenant_id = s.tenant_id AND session_id = s.session_id AND count_no = s.count_no;
        IF v_lines > 0 AND v_total <> s.counted_amount THEN
            RAISE EXCEPTION 'TILL_COUNT_TOTAL: the notes and coins add up to %, the count says %', v_total, s.counted_amount
                USING ERRCODE = 'P0001';
        END IF;
        IF v_lines = 0 AND COALESCE(s.counted_by, s.teller) <> s.teller THEN
            RAISE EXCEPTION 'TILL_FORCED_LINES: a till counted without its teller is counted note by note'
                USING ERRCODE = 'P0001';
        END IF;
    END IF;
    RETURN NULL;
END $$;
