package ke.co.technopick.mfi.core.accounting.application;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.util.ArrayList;
import java.util.Currency;
import java.util.HashSet;
import java.util.List;
import java.util.Set;
import java.util.UUID;
import ke.co.technopick.mfi.canonical.Money;
import ke.co.technopick.mfi.core.accounting.domain.JournalEntry;
import ke.co.technopick.mfi.core.accounting.domain.JournalLine;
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
 * Appropriating a closed year's result (ADR-0062): the statutory reserve (Co-operative Societies Rules 2004,
 * rule 37: one-fifth of the net surplus, a setting defaulting to 20%) and, as resolved by the board or general
 * meeting, other reserves and amounts payable. Finance asks; finance or a supervisor who did not ask approves,
 * posting one APPROPRIATION entry on the business date that debits retained earnings. The database checks every
 * rule (V55), including that the statutory reserve is never debited.
 */
@Service
public class AppropriationService {

    public enum Purpose { STATUTORY_RESERVE, OTHER_RESERVE, PAYABLE }

    public record AppropriationSettings(boolean configured, String statutoryReserveAccount, String statutoryPct, String updatedBy,
                                        OffsetDateTime updatedAt) { }

    public record AppropriationPreview(int fiscalYear, boolean closed, String netResult, String statutoryPct, String statutoryMinimum,
                                       String retainedEarningsAccount, String retainedEarningsBalance, String statutoryReserveAccount,
                                       String statutoryReserveBalance, boolean alreadyAppropriated, UUID openAppropriationId,
                                       List<String> blockers) { }

    public record AppropriationLineInput(Purpose purpose, String accountCode, BigDecimal amount, String narrative) { }

    public record AppropriationLineView(int lineNo, String purpose, String accountCode, String accountName, String amount,
                                        String narrative) { }

    public record AppropriationView(UUID appropriationId, int fiscalYear, String status, String branchCode, String retainedEarningsAccount,
                                    String netResult, String statutoryPct, String statutoryMinimum, String total, String resolution,
                                    List<AppropriationLineView> lines, UUID entryId, String requestedBy, OffsetDateTime requestedAt,
                                    String decidedBy, OffsetDateTime decidedAt, String decisionReason, boolean replayed) { }

    private record Close(UUID closeId, String account, BigDecimal net, String currency) { }

    private record Settings(String account, BigDecimal pct, String updatedBy, OffsetDateTime updatedAt) { }

    private final JdbcClient jdbc;
    private final TenantSession session;
    private final JournalPosting journal;
    private final BusinessDates businessDates;
    private final Outbox outbox;

    public AppropriationService(JdbcClient jdbc, TenantSession session, JournalPosting journal, BusinessDates businessDates,
                                Outbox outbox) {
        this.jdbc = jdbc;
        this.session = session;
        this.journal = journal;
        this.businessDates = businessDates;
        this.outbox = outbox;
    }

    // ------------------------------------------------------------------ settings

    @Transactional(readOnly = true)
    public AppropriationSettings settings(UUID tenantId) {
        session.bind(tenantId);
        Settings s = settings();
        return s == null ? new AppropriationSettings(false, null, "20.00", null, null)
            : new AppropriationSettings(true, s.account(), s.pct().setScale(2, RoundingMode.UNNECESSARY).toPlainString(), s.updatedBy(),
                s.updatedAt());
    }

    @Transactional
    public AppropriationSettings saveSettings(UUID tenantId, String account, BigDecimal pct, String actor) {
        session.bind(tenantId);
        if (blank(account)) {
            throw new IllegalArgumentException("statutoryReserveAccount is required");
        }
        BigDecimal p = pct == null ? new BigDecimal("20") : pct;
        if (p.signum() < 0 || p.compareTo(new BigDecimal("100")) > 0 || p.scale() > 2) {
            throw new IllegalArgumentException("statutoryPct: 0 to 100 with at most 2 decimals (the Rules ask for 20)");
        }
        String code = account.strip();
        record Account(String accountClass, boolean usable) { }
        Account a = jdbc.sql("SELECT account_class, postable AND status = 'ACTIVE' FROM ledger.gl_account WHERE account_code = :a")
            .param("a", code).query((rs, i) -> new Account(rs.getString(1), rs.getBoolean(2))).optional()
            .orElseThrow(() -> new IllegalArgumentException("account " + code + " does not exist"));
        if (!"EQUITY".equals(a.accountClass()) || !a.usable()) {
            throw new IllegalArgumentException("the statutory reserve must be an active, postable equity account; " + code + " is not");
        }
        Settings old = settings();
        if (old != null && !old.account().equals(code)
            && jdbc.sql("SELECT EXISTS (SELECT 1 FROM ledger.appropriation WHERE status = 'POSTED')").query(Boolean.class).single()) {
            throw new ConflictException("the statutory reserve account cannot change once an appropriation has been posted");
        }
        jdbc.sql("""
                INSERT INTO ledger.appropriation_settings (tenant_id, statutory_reserve_account, statutory_pct, updated_by)
                VALUES (tenancy.current_tenant(), :a, :p, :actor)
                ON CONFLICT (tenant_id) DO UPDATE SET statutory_reserve_account = EXCLUDED.statutory_reserve_account,
                    statutory_pct = EXCLUDED.statutory_pct, updated_by = EXCLUDED.updated_by, updated_at = clock_timestamp()
                """).param("a", code).param("p", p).param("actor", actor).update();
        return settings(tenantId);
    }

    // ------------------------------------------------------------------ preview, request, decide

    /** What appropriating {@code year} needs: the closed result, the statutory minimum and what retained earnings holds. */
    @Transactional(readOnly = true)
    public AppropriationPreview preview(UUID tenantId, Integer year) {
        session.bind(tenantId);
        int y = year(year);
        Close c = close(y);
        Settings s = settings();
        List<String> blockers = new ArrayList<>();
        if (c == null) {
            blockers.add(y + " is not closed yet; close the year first");
        }
        if (s == null) {
            blockers.add("set the statutory reserve account and percentage first");
        }
        boolean done = jdbc.sql("SELECT EXISTS (SELECT 1 FROM ledger.appropriation WHERE fiscal_year = :y AND status = 'POSTED')")
            .param("y", y).query(Boolean.class).single();
        if (done) {
            blockers.add(y + " has already been appropriated");
        }
        UUID open = jdbc.sql("SELECT appropriation_id FROM ledger.appropriation WHERE status = 'REQUESTED'").query(UUID.class)
            .optional().orElse(null);
        if (open != null) {
            blockers.add("an appropriation is already waiting for approval");
        }
        BigDecimal pct = s == null ? new BigDecimal("20") : s.pct();
        BigDecimal net = c == null ? BigDecimal.ZERO : c.net();
        return new AppropriationPreview(y, c != null, c == null ? null : m(net), pct.setScale(2, RoundingMode.UNNECESSARY).toPlainString(),
                m(minimum(net, pct)), c == null ? null : c.account(), c == null ? null : m(balance(c.account())),
                s == null ? null : s.account(), s == null ? null : m(balance(s.account())), done, open, blockers);
    }

    @Transactional
    public AppropriationView request(UUID tenantId, String idempotencyKey, Integer year, String branchCode, String resolution,
                                     List<AppropriationLineInput> lines, String actor) {
        session.bind(tenantId);
        if (blank(idempotencyKey) || idempotencyKey.strip().length() > 80) {
            throw new IllegalArgumentException("idempotencyKey (up to 80 characters) is required");
        }
        UUID existing = jdbc.sql("SELECT appropriation_id FROM ledger.appropriation WHERE idempotency_key = :k")
            .param("k", idempotencyKey.strip()).query(UUID.class).optional().orElse(null);
        if (existing != null) {
            return view(existing, true);
        }
        int y = year(year);
        if (blank(resolution) || resolution.strip().length() < 5 || resolution.strip().length() > 300) {
            throw new IllegalArgumentException("resolution: 5 to 300 characters naming the board or general meeting resolution");
        }
        if (blank(branchCode)) {
            throw new IllegalArgumentException("branchCode (where the entry is posted) is required");
        }
        if (lines == null || lines.isEmpty() || lines.size() > 20) {
            throw new IllegalArgumentException("between 1 and 20 lines");
        }
        AppropriationPreview p = preview(tenantId, y);
        if (!p.blockers().isEmpty()) {
            throw new ConflictException(String.join("; ", p.blockers()));
        }
        Close c = close(y);
        Settings s = settings();
        BigDecimal total = BigDecimal.ZERO;
        BigDecimal statutory = BigDecimal.ZERO;
        int statutoryLines = 0;
        Set<String> accounts = new HashSet<>();
        for (AppropriationLineInput l : lines) {
            if (l == null || l.purpose() == null || blank(l.accountCode()) || l.amount() == null || blank(l.narrative())) {
                throw new IllegalArgumentException("each line needs a purpose, account, amount and narrative");
            }
            if (l.amount().signum() <= 0 || l.amount().stripTrailingZeros().scale() > 2) {
                throw new IllegalArgumentException("amounts are above zero with at most 2 decimals");
            }
            if (!accounts.add(l.accountCode().strip())) {
                throw new IllegalArgumentException("account " + l.accountCode().strip() + " appears twice");
            }
            total = total.add(l.amount());
            if (l.purpose() == Purpose.STATUTORY_RESERVE) {
                statutoryLines++;
                statutory = statutory.add(l.amount());
            }
        }
        BigDecimal minimum = minimum(c.net(), s.pct());
        if (statutoryLines > 1 || (c.net().signum() > 0 && statutory.compareTo(minimum) < 0)) {
            throw new ConflictException("at least " + m(minimum) + " (" + s.pct().stripTrailingZeros().toPlainString()
                + "% of the " + m(c.net()) + " surplus) goes to the statutory reserve, in one line");
        }
        BigDecimal earnings = balance(c.account());
        if (total.compareTo(earnings) > 0) {
            throw new ConflictException("retained earnings " + c.account() + " holds " + m(earnings) + "; " + m(total) + " cannot be appropriated");
        }
        UUID id = UUID.randomUUID();
        jdbc.sql("""
                INSERT INTO ledger.appropriation (tenant_id, appropriation_id, idempotency_key, fiscal_year, close_id, retained_earnings_account,
                    branch_code, currency, net_result, statutory_account, statutory_pct, statutory_minimum, lines, total, resolution, requested_by)
                VALUES (tenancy.current_tenant(), :id, :k, :y, :close, :re, :b, :cur, :net, :sa, :pct, :min, :n, :total, :res, :actor)
                """).param("id", id).param("k", idempotencyKey.strip()).param("y", y).param("close", c.closeId()).param("re", c.account())
            .param("b", branchCode.strip()).param("cur", c.currency()).param("net", c.net()).param("sa", s.account()).param("pct", s.pct())
            .param("min", minimum).param("n", lines.size()).param("total", total).param("res", resolution.strip()).param("actor", actor)
            .update();
        int n = 0;
        for (AppropriationLineInput l : lines) {
            jdbc.sql("""
                    INSERT INTO ledger.appropriation_line (tenant_id, appropriation_id, line_no, purpose, account_code, amount, narrative)
                    VALUES (tenancy.current_tenant(), :id, :n, :p, :a, :amt, :txt)
                    """).param("id", id).param("n", ++n).param("p", l.purpose().name()).param("a", l.accountCode().strip())
                .param("amt", l.amount()).param("txt", l.narrative().strip()).update();
        }
        outbox.record(tenantId, "AppropriationRequested", "appropriation", id.toString(),
                "{\"appropriationId\":\"%s\",\"fiscalYear\":%d,\"requestedBy\":\"%s\"}".formatted(id, y, actor), "appropriation:" + id + ":requested");
        return view(id, false);
    }

    /** Finance or a supervisor who did not ask approves (posting the entry) or rejects with a reason. */
    @Transactional
    public AppropriationView decide(UUID tenantId, UUID id, boolean approve, String reason, String actor) {
        session.bind(tenantId);
        record A(String status, String requestedBy, int year, String account, String branch, String currency, BigDecimal total) { }
        A a = jdbc.sql("""
                SELECT status, requested_by, fiscal_year, retained_earnings_account, branch_code, currency, total
                  FROM ledger.appropriation WHERE appropriation_id = :id FOR UPDATE
                """).param("id", id)
            .query((rs, i) -> new A(rs.getString(1), rs.getString(2), rs.getInt(3), rs.getString(4), rs.getString(5), rs.getString(6),
                    rs.getBigDecimal(7)))
            .optional().orElseThrow(() -> new NotFoundException("appropriation not found"));
        if (!"REQUESTED".equals(a.status())) {
            throw new ConflictException("this appropriation is already " + a.status());
        }
        if (a.requestedBy().equals(actor)) {
            throw new AccessDeniedException("the person who asked for the appropriation cannot decide it");
        }
        String why = blank(reason) ? null : reason.strip();
        if (why != null && why.length() > 300) {
            throw new IllegalArgumentException("reason is at most 300 characters");
        }
        if (!approve) {
            if (why == null || why.length() < 3) {
                throw new IllegalArgumentException("a rejection needs a reason");
            }
            jdbc.sql("UPDATE ledger.appropriation SET status = 'REJECTED', decided_by = :a, decided_at = clock_timestamp(), "
                    + "decision_reason = :w WHERE appropriation_id = :id")
                .param("a", actor).param("w", why).param("id", id).update();
            outbox.record(tenantId, "AppropriationRejected", "appropriation", id.toString(),
                    "{\"appropriationId\":\"%s\",\"fiscalYear\":%d,\"decidedBy\":\"%s\"}".formatted(id, a.year(), actor),
                    "appropriation:" + id + ":decided");
            return view(id, false);
        }
        BigDecimal earnings = balance(a.account());
        if (a.total().compareTo(earnings) > 0) {
            throw new ConflictException("retained earnings " + a.account() + " now holds " + m(earnings) + "; " + m(a.total())
                + " can no longer be appropriated; reject this request and ask again");
        }
        Currency currency = Currency.getInstance(a.currency());
        List<JournalLine> entryLines = new ArrayList<>();
        entryLines.add(JournalLine.debit(a.account(), Money.of(a.total().stripTrailingZeros(), currency), a.branch()));
        jdbc.sql("SELECT account_code, amount FROM ledger.appropriation_line WHERE appropriation_id = :id ORDER BY line_no")
            .param("id", id)
            .query((rs, i) -> entryLines.add(JournalLine.credit(rs.getString(1), Money.of(rs.getBigDecimal(2).stripTrailingZeros(), currency),
                    a.branch())))
            .list();
        UUID entryId = UUID.randomUUID();
        LocalDate today = businessDates.current();
        jdbc.sql("UPDATE ledger.appropriation SET status = 'POSTED', decided_by = :a, decided_at = clock_timestamp(), "
                + "decision_reason = :w, entry_id = :e WHERE appropriation_id = :id")
            .param("a", actor).param("w", why).param("e", entryId).param("id", id).update();
        journal.post(new JournalEntry(entryId, tenantId, "appropriation:" + id, today, "APPROPRIATION", "appropriation:" + a.year(), null,
                null, entryLines), actor);
        outbox.record(tenantId, "AppropriationPosted", "appropriation", id.toString(),
                "{\"appropriationId\":\"%s\",\"fiscalYear\":%d,\"decidedBy\":\"%s\"}".formatted(id, a.year(), actor),
                "appropriation:" + id + ":decided");
        return view(id, false);
    }

    @Transactional(readOnly = true)
    public List<AppropriationView> appropriations(UUID tenantId) {
        session.bind(tenantId);
        return jdbc.sql("SELECT appropriation_id FROM ledger.appropriation ORDER BY requested_at DESC LIMIT 20").query(UUID.class).list()
            .stream().map(id -> view(id, false)).toList();
    }

    @Transactional(readOnly = true)
    public AppropriationView appropriation(UUID tenantId, UUID id) {
        session.bind(tenantId);
        return view(id, false);
    }

    // ------------------------------------------------------------------

    private AppropriationView view(UUID id, boolean replayed) {
        List<AppropriationLineView> lines = jdbc.sql("""
                SELECT l.line_no, l.purpose, l.account_code, g.name, l.amount, l.narrative
                  FROM ledger.appropriation_line l
                  JOIN ledger.gl_account g ON g.tenant_id = l.tenant_id AND g.account_code = l.account_code
                 WHERE l.appropriation_id = :id ORDER BY l.line_no
                """).param("id", id)
            .query((rs, i) -> new AppropriationLineView(rs.getInt(1), rs.getString(2), rs.getString(3), rs.getString(4),
                    m(rs.getBigDecimal(5)), rs.getString(6)))
            .list();
        return jdbc.sql("""
                SELECT appropriation_id, fiscal_year, status, branch_code, retained_earnings_account, net_result, statutory_pct,
                       statutory_minimum, total, resolution, entry_id, requested_by, requested_at, decided_by, decided_at, decision_reason
                  FROM ledger.appropriation WHERE appropriation_id = :id
                """).param("id", id)
            .query((rs, i) -> new AppropriationView(rs.getObject(1, UUID.class), rs.getInt(2), rs.getString(3), rs.getString(4),
                    rs.getString(5), m(rs.getBigDecimal(6)), rs.getBigDecimal(7).setScale(2, RoundingMode.UNNECESSARY).toPlainString(),
                    m(rs.getBigDecimal(8)), m(rs.getBigDecimal(9)), rs.getString(10), lines, rs.getObject(11, UUID.class), rs.getString(12),
                    rs.getObject(13, OffsetDateTime.class), rs.getString(14), rs.getObject(15, OffsetDateTime.class), rs.getString(16), replayed))
            .optional().orElseThrow(() -> new NotFoundException("appropriation not found"));
    }

    private Close close(int year) {
        return jdbc.sql("""
                SELECT close_id, retained_earnings_account, net_result, currency FROM ledger.year_end_close
                 WHERE fiscal_year = :y AND status = 'POSTED'
                """).param("y", year)
            .query((rs, i) -> new Close(rs.getObject(1, UUID.class), rs.getString(2), rs.getBigDecimal(3), rs.getString(4)))
            .optional().orElse(null);
    }

    private Settings settings() {
        return jdbc.sql("SELECT statutory_reserve_account, statutory_pct, updated_by, updated_at FROM ledger.appropriation_settings")
            .query((rs, i) -> new Settings(rs.getString(1), rs.getBigDecimal(2), rs.getString(3), rs.getObject(4, OffsetDateTime.class)))
            .optional().orElse(null);
    }

    private BigDecimal balance(String account) {
        return jdbc.sql("SELECT ledger.credit_balance(tenancy.current_tenant(), :a)").param("a", account).query(BigDecimal.class).single();
    }

    /** The statutory share of a surplus, rounded up to the cent; nothing for a deficit (the database computes the same). */
    static BigDecimal minimum(BigDecimal net, BigDecimal pct) {
        if (net.signum() <= 0) {
            return BigDecimal.ZERO.setScale(2);
        }
        return net.multiply(pct).setScale(0, RoundingMode.CEILING).movePointLeft(2);
    }

    private static int year(Integer year) {
        if (year == null || year < 2000 || year > 2200) {
            throw new IllegalArgumentException("fiscalYear between 2000 and 2200 is required");
        }
        return year;
    }

    private static String m(BigDecimal v) {
        return v == null ? null : v.setScale(2, RoundingMode.HALF_UP).toPlainString();
    }

    private static boolean blank(String s) {
        return s == null || s.isBlank();
    }
}
