package ke.co.technopick.mfi.core.accounting.application;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.nio.charset.StandardCharsets;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.util.Currency;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;
import ke.co.technopick.mfi.canonical.Money;
import ke.co.technopick.mfi.core.accounting.application.ManualJournalService.LineInput;
import ke.co.technopick.mfi.core.accounting.application.ManualJournalService.LineSide;
import ke.co.technopick.mfi.core.accounting.domain.JournalEntry;
import ke.co.technopick.mfi.core.accounting.domain.JournalLine;
import ke.co.technopick.mfi.core.accounting.domain.RecurringSchedule;
import ke.co.technopick.mfi.core.accounting.domain.Side;
import ke.co.technopick.mfi.core.common.ConflictException;
import ke.co.technopick.mfi.core.common.NotFoundException;
import ke.co.technopick.mfi.core.messaging.persistence.Outbox;
import ke.co.technopick.mfi.core.tenancy.persistence.BusinessDates;
import ke.co.technopick.mfi.core.tenancy.persistence.TenantSession;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.security.access.AccessDeniedException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * Recurring journals and the reversal of auto-reversing journals (ADR-0065).
 *
 * <p>Finance proposes a template - balanced lines on non-control accounts and a schedule - and a different
 * person activates it. End of day then posts the template's journal at the close of each occurrence date,
 * as an ordinary manual journal requested by the template's requester and decided by its approver, so every
 * rule on manual journals still applies. A journal with a reversal date (a one-off journal, or one from a
 * template that reverses the next day) is reversed by end of day at the close of that date: one entry that
 * mirrors it line for line. If either cannot be posted (an account blocked since, say) the failure is
 * recorded and shown, and end of day carries on. The database (V58) re-checks all of it.
 */
@Service
public class RecurringJournalService {

    public record RecurringJournalLine(int lineNo, String accountCode, String accountName, String side, String amount,
                                       String currency, String branchCode, String narrative) { }

    public record RecurringJournalOccurrence(UUID journalId, LocalDate occurrenceDate, UUID entryId, LocalDate reverseOn,
                                             LocalDate reversedOn) { }

    public record RecurringJournalView(UUID recurringId, String narrative, int intervalMonths, int dayOfMonth, LocalDate startDate,
                                       LocalDate endDate, boolean reverseNextDay, String status, String requestedBy,
                                       OffsetDateTime requestedAt, String decidedBy, String decisionReason, String endedBy,
                                       String endReason, String totalDebit, List<RecurringJournalLine> lines,
                                       List<LocalDate> nextOccurrences, List<RecurringJournalOccurrence> occurrences,
                                       boolean replayed) { }

    public record ScheduledJournalFailure(String kind, UUID refId, LocalDate businessDate, String reason, OffsetDateTime recordedAt,
                                          String narrative) { }

    public enum FailureKind { RECURRING, REVERSAL }

    private final JdbcClient jdbc;
    private final TenantSession session;
    private final BusinessDates businessDates;
    private final JournalPosting journal;
    private final Outbox outbox;

    public RecurringJournalService(JdbcClient jdbc, TenantSession session, BusinessDates businessDates, JournalPosting journal,
                                   Outbox outbox) {
        this.jdbc = jdbc;
        this.session = session;
        this.businessDates = businessDates;
        this.journal = journal;
        this.outbox = outbox;
    }

    // ------------------------------------------------------------------ templates

    @Transactional
    public RecurringJournalView propose(UUID tenantId, String idempotencyKey, String narrative, int intervalMonths, int dayOfMonth,
                                        LocalDate startDate, LocalDate endDate, boolean reverseNextDay, List<LineInput> lines,
                                        String actor) {
        session.bind(tenantId);
        Optional<UUID> existing = jdbc.sql("SELECT recurring_id FROM ledger.recurring_journal WHERE idempotency_key = :k")
            .param("k", idempotencyKey).query(UUID.class).optional();
        if (existing.isPresent()) {
            RecurringJournalView v = view(existing.get(), true);
            if (!v.narrative().equals(narrative.strip()) || v.lines().size() != lines.size() || v.intervalMonths() != intervalMonths
                    || v.dayOfMonth() != dayOfMonth || !v.startDate().equals(startDate)) {
                throw new ConflictException("idempotency key already used for a different recurring journal");
            }
            return v;
        }
        LocalDate today = businessDates.current();
        if (startDate == null || startDate.isBefore(today)) {
            throw new IllegalArgumentException("the start date must be on or after the business date " + today);
        }
        RecurringSchedule schedule = new RecurringSchedule(startDate, intervalMonths, dayOfMonth, endDate);
        if (schedule.next(startDate).isEmpty()) {
            throw new IllegalArgumentException("the schedule has no occurrence between " + startDate + " and " + endDate);
        }
        List<String> currencies = manualLinesCurrencies(lines);
        UUID id = UUID.randomUUID();
        jdbc.sql("""
                INSERT INTO ledger.recurring_journal (tenant_id, recurring_id, idempotency_key, narrative, interval_months, day_of_month,
                    start_date, end_date, reverse_next_day, requested_by)
                VALUES (:t, :id, :k, :n, :i, :dom, :s, :e, :rev, :a)
                """)
            .param("t", tenantId).param("id", id).param("k", idempotencyKey).param("n", narrative.strip())
            .param("i", intervalMonths).param("dom", dayOfMonth).param("s", startDate).param("e", endDate)
            .param("rev", reverseNextDay).param("a", actor).update();
        for (int i = 0; i < lines.size(); i++) {
            LineInput l = lines.get(i);
            jdbc.sql("""
                    INSERT INTO ledger.recurring_journal_line (tenant_id, recurring_id, line_no, account_code, side, amount, currency,
                        branch_code, narrative)
                    VALUES (:t, :id, :no, :acc, :side, :amount, :ccy, :branch, :narrative)
                    """)
                .param("t", tenantId).param("id", id).param("no", i + 1).param("acc", l.accountCode())
                .param("side", l.side() == LineSide.DEBIT ? "D" : "C").param("amount", l.amount()).param("ccy", currencies.get(i))
                .param("branch", l.branchCode())
                .param("narrative", l.narrative() == null || l.narrative().isBlank() ? null : l.narrative().strip()).update();
        }
        return view(id, false);
    }

    @Transactional(readOnly = true)
    public List<RecurringJournalView> list(UUID tenantId) {
        session.bind(tenantId);
        return jdbc.sql("""
                SELECT recurring_id FROM ledger.recurring_journal
                 ORDER BY CASE status WHEN 'PENDING' THEN 0 WHEN 'ACTIVE' THEN 1 ELSE 2 END, requested_at DESC LIMIT 200
                """)
            .query(UUID.class).list().stream().map(id -> view(id, false)).toList();
    }

    @Transactional
    public RecurringJournalView decide(UUID tenantId, UUID recurringId, boolean activate, String reason, String actor) {
        session.bind(tenantId);
        record R(String status, String requestedBy, LocalDate start, int interval, int day, LocalDate end) { }
        R r = jdbc.sql("""
                SELECT status, requested_by, start_date, interval_months, day_of_month, end_date FROM ledger.recurring_journal
                 WHERE recurring_id = :id FOR UPDATE
                """)
            .param("id", recurringId)
            .query((rs, i) -> new R(rs.getString(1), rs.getString(2), rs.getObject(3, LocalDate.class), rs.getInt(4), rs.getInt(5),
                    rs.getObject(6, LocalDate.class)))
            .optional().orElseThrow(() -> new NotFoundException("recurring journal not found"));
        if (!"PENDING".equals(r.status())) {
            throw new ConflictException("recurring journal is already " + r.status());
        }
        if (r.requestedBy().equals(actor)) {
            throw new AccessDeniedException("the person who proposed the recurring journal cannot decide it");
        }
        String why = reason == null || reason.isBlank() ? null : reason.strip();
        if (!activate) {
            if (why == null || why.length() < 3) {
                throw new IllegalArgumentException("a rejection needs a reason");
            }
        } else if (new RecurringSchedule(r.start(), r.interval(), r.day(), r.end()).next(businessDates.current()).isEmpty()) {
            throw new IllegalArgumentException("the schedule has no occurrence left from " + businessDates.current()
                    + "; reject it and propose it again");
        }
        jdbc.sql("UPDATE ledger.recurring_journal SET status = :s, decided_by = :a, decision_reason = :r WHERE recurring_id = :id")
            .param("s", activate ? "ACTIVE" : "REJECTED").param("a", actor).param("r", why).param("id", recurringId).update();
        return view(recurringId, false);
    }

    @Transactional
    public RecurringJournalView end(UUID tenantId, UUID recurringId, String reason, String actor) {
        session.bind(tenantId);
        String status = jdbc.sql("SELECT status FROM ledger.recurring_journal WHERE recurring_id = :id FOR UPDATE")
            .param("id", recurringId).query(String.class).optional()
            .orElseThrow(() -> new NotFoundException("recurring journal not found"));
        if (!"ACTIVE".equals(status)) {
            throw new ConflictException("only an active recurring journal can be ended; this one is " + status);
        }
        if (reason == null || reason.strip().length() < 3) {
            throw new IllegalArgumentException("ending a recurring journal needs a reason");
        }
        jdbc.sql("UPDATE ledger.recurring_journal SET status = 'ENDED', ended_by = :a, end_reason = :r WHERE recurring_id = :id")
            .param("a", actor).param("r", reason.strip()).param("id", recurringId).update();
        return view(recurringId, false);
    }

    @Transactional(readOnly = true)
    public List<ScheduledJournalFailure> failures(UUID tenantId) {
        session.bind(tenantId);
        return jdbc.sql("""
                SELECT f.kind, f.ref_id, f.business_date, f.reason, f.recorded_at, COALESCE(r.narrative, j.narrative)
                  FROM ledger.scheduled_journal_failure f
                  LEFT JOIN ledger.recurring_journal r ON f.kind = 'RECURRING' AND r.tenant_id = f.tenant_id AND r.recurring_id = f.ref_id
                  LEFT JOIN ledger.manual_journal j ON f.kind = 'REVERSAL' AND j.tenant_id = f.tenant_id AND j.journal_id = f.ref_id
                 ORDER BY f.business_date DESC, f.recorded_at DESC LIMIT 200
                """)
            .query((rs, i) -> new ScheduledJournalFailure(rs.getString(1), rs.getObject(2, UUID.class), rs.getObject(3, LocalDate.class),
                    rs.getString(4), rs.getObject(5, OffsetDateTime.class), rs.getString(6)))
            .list();
    }

    // ------------------------------------------------------------------ end of day (each call in its own transaction)

    /** Active templates with an occurrence on {@code date} and no journal for it yet. */
    public List<UUID> due(LocalDate date) {
        return jdbc.sql("""
                SELECT r.recurring_id FROM ledger.recurring_journal r
                 WHERE r.status = 'ACTIVE'
                   AND ledger.recurring_due(r.start_date, r.interval_months, r.day_of_month, r.end_date, :d)
                   AND NOT EXISTS (SELECT 1 FROM ledger.manual_journal j WHERE j.tenant_id = r.tenant_id
                                     AND j.recurring_id = r.recurring_id AND j.occurrence_date = :d)
                 ORDER BY r.requested_at
                """)
            .param("d", date).query(UUID.class).list();
    }

    /** Posts the template's journal for {@code date} (the day being closed). */
    public UUID postOccurrence(UUID tenantId, UUID recurringId, LocalDate date, String actor) {
        record R(String narrative, String requestedBy, String decidedBy, boolean reverseNextDay) { }
        R r = jdbc.sql("""
                SELECT narrative, requested_by, decided_by, reverse_next_day FROM ledger.recurring_journal
                 WHERE recurring_id = :id AND status = 'ACTIVE' FOR SHARE
                """)
            .param("id", recurringId)
            .query((rs, i) -> new R(rs.getString(1), rs.getString(2), rs.getString(3), rs.getBoolean(4)))
            .optional().orElseThrow(() -> new ConflictException("recurring journal is no longer active"));
        UUID journalId = UUID.nameUUIDFromBytes((tenantId + "|recurring:" + recurringId + ":" + date).getBytes(StandardCharsets.UTF_8));
        jdbc.sql("""
                INSERT INTO ledger.manual_journal (tenant_id, journal_id, idempotency_key, business_date, narrative, requested_by,
                    reverse_on, recurring_id, occurrence_date)
                VALUES (:t, :j, :k, :d, :n, :a, :rev, :r, :d)
                """)
            .param("t", tenantId).param("j", journalId).param("k", "recurring:" + recurringId + ":" + date).param("d", date)
            .param("n", r.narrative()).param("a", r.requestedBy()).param("rev", r.reverseNextDay() ? date.plusDays(1) : null)
            .param("r", recurringId).update();
        jdbc.sql("""
                INSERT INTO ledger.manual_journal_line (tenant_id, journal_id, line_no, account_code, side, amount, currency, branch_code,
                    narrative)
                SELECT tenant_id, :j, line_no, account_code, side, amount, currency, branch_code, narrative
                  FROM ledger.recurring_journal_line WHERE recurring_id = :r
                """)
            .param("j", journalId).param("r", recurringId).update();
        List<JournalLine> lines = lines("ledger.recurring_journal_line", "recurring_id", recurringId, false);
        String key = "manual:" + journalId;
        UUID entryId = UUID.nameUUIDFromBytes((tenantId + "|" + key).getBytes(StandardCharsets.UTF_8));
        journal.post(new JournalEntry(entryId, tenantId, key, date, "MANUAL", "recurring:" + recurringId, null, null, lines), actor);
        jdbc.sql("UPDATE ledger.manual_journal SET status = 'POSTED', decided_by = :a, entry_id = :e WHERE journal_id = :j")
            .param("a", r.decidedBy()).param("e", entryId).param("j", journalId).update();
        outbox.record(tenantId, "ManualJournalPosted", "manual_journal", journalId.toString(),
                "{\"journalId\":\"%s\",\"businessDate\":\"%s\",\"entryId\":\"%s\",\"recurringId\":\"%s\"}"
                        .formatted(journalId, date, entryId, recurringId),
                "manual:" + journalId);
        return journalId;
    }

    /** Posted journals whose reversal date has come by {@code date} and that are not reversed yet. */
    public List<UUID> reversalsDue(LocalDate date) {
        return jdbc.sql("""
                SELECT j.journal_id FROM ledger.manual_journal j
                 WHERE j.status = 'POSTED' AND j.reverse_on IS NOT NULL AND j.reverse_on <= :d
                   AND NOT EXISTS (SELECT 1 FROM ledger.manual_journal_reversal v WHERE v.tenant_id = j.tenant_id
                                     AND v.journal_id = j.journal_id)
                   AND NOT EXISTS (SELECT 1 FROM ledger.reversal_cancellation c WHERE c.tenant_id = j.tenant_id
                                     AND c.journal_id = j.journal_id AND c.status = 'APPROVED')
                 ORDER BY j.reverse_on, j.business_date, j.journal_id
                """)
            .param("d", date).query(UUID.class).list();
    }

    /** Posts the mirror of a journal, dated {@code date} (the day being closed). */
    public UUID reverse(UUID tenantId, UUID journalId, LocalDate date, String actor) {
        UUID original = jdbc.sql("SELECT entry_id FROM ledger.manual_journal WHERE journal_id = :j AND status = 'POSTED' FOR SHARE")
            .param("j", journalId).query(UUID.class).optional()
            .orElseThrow(() -> new NotFoundException("posted manual journal not found"));
        List<JournalLine> lines = lines("ledger.manual_journal_line", "journal_id", journalId, true);
        String key = "manual-reversal:" + journalId;
        UUID entryId = UUID.nameUUIDFromBytes((tenantId + "|" + key).getBytes(StandardCharsets.UTF_8));
        journal.post(new JournalEntry(entryId, tenantId, key, date, "MANUAL_REVERSAL", "manual:" + journalId, null, original, lines),
                actor);
        jdbc.sql("""
                INSERT INTO ledger.manual_journal_reversal (tenant_id, journal_id, entry_id, business_date, reversed_by)
                VALUES (:t, :j, :e, :d, :a)
                """)
            .param("t", tenantId).param("j", journalId).param("e", entryId).param("d", date).param("a", actor).update();
        outbox.record(tenantId, "ManualJournalReversed", "manual_journal", journalId.toString(),
                "{\"journalId\":\"%s\",\"businessDate\":\"%s\",\"entryId\":\"%s\"}".formatted(journalId, date, entryId),
                key);
        return entryId;
    }

    /** Records why an occurrence or a reversal could not be posted; repeated calls for the same day keep the first. */
    public void recordFailure(UUID tenantId, FailureKind kind, UUID refId, LocalDate date, String reason) {
        String why = reason == null || reason.isBlank() ? "unknown error" : reason.strip();
        jdbc.sql("""
                INSERT INTO ledger.scheduled_journal_failure (tenant_id, kind, ref_id, business_date, reason)
                VALUES (:t, :k, :r, :d, :why) ON CONFLICT DO NOTHING
                """)
            .param("t", tenantId).param("k", kind.name()).param("r", refId).param("d", date)
            .param("why", why.length() > 500 ? why.substring(0, 500) : why).update();
    }

    // ------------------------------------------------------------------ helpers

    private List<String> manualLinesCurrencies(List<LineInput> lines) {
        if (lines == null || lines.size() < 2 || lines.size() > ManualJournalService.MAX_LINES) {
            throw new IllegalArgumentException("a journal has between 2 and " + ManualJournalService.MAX_LINES + " lines");
        }
        record Acc(String currency, boolean postable, String status, boolean control) { }
        Map<String, BigDecimal> balance = new HashMap<>();
        List<String> currencies = new java.util.ArrayList<>();
        for (LineInput l : lines) {
            Acc a = jdbc.sql("""
                    SELECT currency, postable, status, ledger.is_control_account(tenant_id, account_code)
                      FROM ledger.gl_account WHERE account_code = :c
                    """)
                .param("c", l.accountCode())
                .query((rs, i) -> new Acc(rs.getString(1), rs.getBoolean(2), rs.getString(3), rs.getBoolean(4))).optional()
                .orElseThrow(() -> new IllegalArgumentException("GL account " + l.accountCode() + " not found"));
            if (!a.postable() || !"ACTIVE".equals(a.status())) {
                throw new IllegalArgumentException(l.accountCode() + " is not an active postable account");
            }
            if (a.control()) {
                throw new IllegalArgumentException(l.accountCode() + " is a control account; it changes only through its business flows");
            }
            Currency ccy = Currency.getInstance(a.currency());
            if (l.amount() == null || l.amount().signum() <= 0
                    || l.amount().stripTrailingZeros().scale() > ccy.getDefaultFractionDigits()) {
                throw new IllegalArgumentException("line amounts must be positive with at most " + ccy.getDefaultFractionDigits()
                        + " decimals");
            }
            balance.merge(a.currency(), l.side() == LineSide.DEBIT ? l.amount() : l.amount().negate(), BigDecimal::add);
            currencies.add(a.currency());
        }
        balance.forEach((c, b) -> {
            if (b.signum() != 0) {
                throw new IllegalArgumentException("debits and credits differ by " + plain(b.abs()) + " " + c);
            }
        });
        return currencies;
    }

    private List<JournalLine> lines(String table, String key, UUID id, boolean swap) {
        return jdbc.sql("SELECT account_code, side, amount, currency, branch_code, narrative FROM " + table + " WHERE " + key
                        + " = :id ORDER BY line_no")
            .param("id", id)
            .query((rs, i) -> {
                Currency c = Currency.getInstance(rs.getString(4));
                Money m = Money.of(rs.getBigDecimal(3).setScale(c.getDefaultFractionDigits(), RoundingMode.UNNECESSARY), c);
                boolean debit = "D".equals(rs.getString(2)) != swap;
                return new JournalLine(rs.getString(1), debit ? Side.DEBIT : Side.CREDIT, m, rs.getString(5), rs.getString(6));
            })
            .list();
    }

    private RecurringJournalView view(UUID id, boolean replayed) {
        List<RecurringJournalLine> lines = jdbc.sql("""
                SELECT l.line_no, l.account_code, a.name, l.side, l.amount, l.currency, l.branch_code, l.narrative
                  FROM ledger.recurring_journal_line l
                  JOIN ledger.gl_account a ON a.tenant_id = l.tenant_id AND a.account_code = l.account_code
                 WHERE l.recurring_id = :id ORDER BY l.line_no
                """)
            .param("id", id)
            .query((rs, i) -> new RecurringJournalLine(rs.getInt(1), rs.getString(2), rs.getString(3),
                    "D".equals(rs.getString(4)) ? "DEBIT" : "CREDIT", plain(rs.getBigDecimal(5)), rs.getString(6), rs.getString(7),
                    rs.getString(8)))
            .list();
        BigDecimal debit = lines.stream().filter(l -> "DEBIT".equals(l.side())).map(l -> new BigDecimal(l.amount()))
            .reduce(BigDecimal.ZERO, BigDecimal::add);
        List<RecurringJournalOccurrence> occurrences = jdbc.sql("""
                SELECT j.journal_id, j.occurrence_date, j.entry_id, j.reverse_on, v.business_date
                  FROM ledger.manual_journal j
                  LEFT JOIN ledger.manual_journal_reversal v ON v.tenant_id = j.tenant_id AND v.journal_id = j.journal_id
                 WHERE j.recurring_id = :id ORDER BY j.occurrence_date DESC LIMIT 24
                """)
            .param("id", id)
            .query((rs, i) -> new RecurringJournalOccurrence(rs.getObject(1, UUID.class), rs.getObject(2, LocalDate.class),
                    rs.getObject(3, UUID.class), rs.getObject(4, LocalDate.class), rs.getObject(5, LocalDate.class)))
            .list();
        LocalDate today = businessDates.current();
        return jdbc.sql("""
                SELECT recurring_id, narrative, interval_months, day_of_month, start_date, end_date, reverse_next_day, status,
                       requested_by, requested_at, decided_by, decision_reason, ended_by, end_reason
                  FROM ledger.recurring_journal WHERE recurring_id = :id
                """)
            .param("id", id)
            .query((rs, i) -> {
                String status = rs.getString(8);
                RecurringSchedule s = new RecurringSchedule(rs.getObject(5, LocalDate.class), rs.getInt(3), rs.getInt(4),
                        rs.getObject(6, LocalDate.class));
                List<LocalDate> next = "PENDING".equals(status) || "ACTIVE".equals(status) ? s.upcoming(today, 3) : List.of();
                return new RecurringJournalView(rs.getObject(1, UUID.class), rs.getString(2), rs.getInt(3), rs.getInt(4),
                        rs.getObject(5, LocalDate.class), rs.getObject(6, LocalDate.class), rs.getBoolean(7), status, rs.getString(9),
                        rs.getObject(10, OffsetDateTime.class), rs.getString(11), rs.getString(12), rs.getString(13), rs.getString(14),
                        plain(debit), lines, next, occurrences, replayed);
            })
            .optional().orElseThrow(() -> new NotFoundException("recurring journal not found"));
    }

    private static String plain(BigDecimal v) {
        return v.setScale(2, RoundingMode.HALF_EVEN).toPlainString();
    }
}
