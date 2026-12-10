package ke.co.technopick.mfi.core.accounting.application;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.util.ArrayList;
import java.util.Currency;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import java.util.UUID;
import ke.co.technopick.mfi.canonical.Money;
import ke.co.technopick.mfi.core.accounting.domain.JournalEntry;
import ke.co.technopick.mfi.core.accounting.domain.JournalLine;
import ke.co.technopick.mfi.core.common.ConflictException;
import ke.co.technopick.mfi.core.common.NotFoundException;
import ke.co.technopick.mfi.core.messaging.persistence.Outbox;
import ke.co.technopick.mfi.core.tenancy.persistence.TenantSession;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.security.access.AccessDeniedException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * Financial year-end close (ADR-0053). The financial year is the calendar year. Once every month of a
 * year is closed, a finance user asks to close it, naming the retained earnings account; the request
 * records every income and expense balance at 31 December per branch and account. A second person
 * (finance or a supervisor, never the requester) approves it, which posts one entry dated 31 December
 * bringing all of them to zero against retained earnings, branch by branch, or rejects it with a reason.
 * The database checks every step (V46); the closing entry is final.
 */
@Service
public class YearEndCloseService {

    public record BranchResult(String branchCode, String income, String expenses, String netResult) { }

    public record YearEndLine(String branchCode, String accountCode, String name, String accountClass, String balance) { }

    public record YearEndPreview(int fiscalYear, LocalDate yearEnd, boolean closable, String blocker, String currency,
                                 String totalIncome, String totalExpenses, String netResult, List<BranchResult> branches,
                                 List<YearEndLine> lines, List<String> problems, UUID openCloseId) { }

    public record YearEndCloseView(UUID closeId, int fiscalYear, LocalDate yearEnd, String status, String retainedEarningsAccount,
                                   String currency, int lines, String totalIncome, String totalExpenses, String netResult,
                                   UUID entryId, String requestedBy, OffsetDateTime requestedAt, String decidedBy,
                                   OffsetDateTime decidedAt, String decisionReason, List<BranchResult> branches, boolean replayed) { }

    private record Balance(String branch, String account, String name, String accountClass, String currency, BigDecimal balance,
                           boolean postable) { }

    private static final String BALANCES = """
            SELECT b.branch_code, b.account_code, a.name, b.account_class, b.currency, b.balance,
                   a.postable AND a.status = 'ACTIVE' AS postable
              FROM ledger.year_end_balances(tenancy.current_tenant(), :d, NULL) b
              JOIN ledger.gl_account a ON a.tenant_id = tenancy.current_tenant() AND a.account_code = b.account_code
             ORDER BY b.branch_code, b.account_class DESC, b.account_code
            """;

    private final JdbcClient jdbc;
    private final TenantSession session;
    private final JournalPosting journal;
    private final Outbox outbox;

    public YearEndCloseService(JdbcClient jdbc, TenantSession session, JournalPosting journal, Outbox outbox) {
        this.jdbc = jdbc;
        this.session = session;
        this.journal = journal;
        this.outbox = outbox;
    }

    /** What closing {@code year} would post, and whether it can be closed now. */
    @Transactional(readOnly = true)
    public YearEndPreview preview(UUID tenantId, Integer year) {
        session.bind(tenantId);
        int y = year(year);
        LocalDate end = LocalDate.of(y, 12, 31);
        String blocker = blocker(y);
        List<Balance> balances = balances(end);
        String currency = baseCurrency();
        List<String> problems = problems(balances, currency);
        UUID open = jdbc.sql("SELECT close_id FROM ledger.year_end_close WHERE status = 'REQUESTED'").query(UUID.class).optional().orElse(null);
        BigDecimal[] totals = totals(balances);
        return new YearEndPreview(y, end, blocker == null && problems.isEmpty() && open == null, blocker, currency, m(totals[0]),
                m(totals[1]), m(totals[0].subtract(totals[1])), branches(balances),
                balances.stream().map(b -> new YearEndLine(b.branch(), b.account(), b.name(), b.accountClass(), m(b.balance()))).toList(),
                problems, open);
    }

    @Transactional
    public YearEndCloseView request(UUID tenantId, String idempotencyKey, Integer year, String retainedEarningsAccount, String actor) {
        session.bind(tenantId);
        if (blank(idempotencyKey) || idempotencyKey.strip().length() > 80) {
            throw new IllegalArgumentException("idempotencyKey (up to 80 characters) is required");
        }
        UUID existing = jdbc.sql("SELECT close_id FROM ledger.year_end_close WHERE idempotency_key = :k").param("k", idempotencyKey.strip())
            .query(UUID.class).optional().orElse(null);
        if (existing != null) {
            return view(existing, true);
        }
        int y = year(year);
        if (blank(retainedEarningsAccount)) {
            throw new IllegalArgumentException("retainedEarningsAccount is required");
        }
        String account = retainedEarningsAccount.strip();
        record Account(String accountClass, String currency, boolean usable) { }
        Account a = jdbc.sql("SELECT account_class, currency, postable AND status = 'ACTIVE' FROM ledger.gl_account WHERE account_code = :a")
            .param("a", account).query((rs, i) -> new Account(rs.getString(1), rs.getString(2), rs.getBoolean(3))).optional()
            .orElseThrow(() -> new IllegalArgumentException("account " + account + " does not exist"));
        if (!"EQUITY".equals(a.accountClass()) || !a.usable()) {
            throw new IllegalArgumentException("retained earnings must be an active, postable equity account; " + account + " is not");
        }
        String blocker = blocker(y);
        if (blocker != null) {
            throw new ConflictException(blocker);
        }
        if (jdbc.sql("SELECT EXISTS (SELECT 1 FROM ledger.year_end_close WHERE status = 'REQUESTED')").query(Boolean.class).single()) {
            throw new ConflictException("a year-end close is already waiting for approval");
        }
        LocalDate end = LocalDate.of(y, 12, 31);
        List<Balance> balances = balances(end);
        List<String> problems = problems(balances, baseCurrency());
        if (!problems.isEmpty()) {
            throw new ConflictException(String.join("; ", problems));
        }
        BigDecimal[] totals = totals(balances);
        UUID closeId = UUID.randomUUID();
        jdbc.sql("""
                INSERT INTO ledger.year_end_close (tenant_id, close_id, idempotency_key, fiscal_year, year_end, retained_earnings_account,
                    currency, lines, total_income, total_expenses, net_result, requested_by)
                VALUES (tenancy.current_tenant(), :id, :k, :y, :d, :a, :c, :n, :inc, :exp, :net, :actor)
                """).param("id", closeId).param("k", idempotencyKey.strip()).param("y", y).param("d", end).param("a", account)
            .param("c", a.currency()).param("n", balances.size()).param("inc", totals[0]).param("exp", totals[1])
            .param("net", totals[0].subtract(totals[1])).param("actor", actor).update();
        jdbc.sql("""
                INSERT INTO ledger.year_end_close_line (tenant_id, close_id, branch_code, account_code, account_class, currency, balance)
                SELECT tenancy.current_tenant(), :id, b.* FROM ledger.year_end_balances(tenancy.current_tenant(), :d, NULL) b
                """).param("id", closeId).param("d", end).update();
        outbox.record(tenantId, "YearEndCloseRequested", "year_end_close", closeId.toString(),
                "{\"closeId\":\"%s\",\"fiscalYear\":%d,\"requestedBy\":\"%s\"}".formatted(closeId, y, actor), "year-end:" + closeId + ":requested");
        return view(closeId, false);
    }

    /** Finance or a supervisor who did not ask approves (posting the close) or rejects it with a reason. */
    @Transactional
    public YearEndCloseView decide(UUID tenantId, UUID closeId, boolean approve, String reason, String actor) {
        session.bind(tenantId);
        record Close(String status, String requestedBy, int year, LocalDate end, String account, String currency, int lines) { }
        Close c = jdbc.sql("""
                SELECT status, requested_by, fiscal_year, year_end, retained_earnings_account, currency, lines
                  FROM ledger.year_end_close WHERE close_id = :id FOR UPDATE
                """).param("id", closeId)
            .query((rs, i) -> new Close(rs.getString(1), rs.getString(2), rs.getInt(3), rs.getObject(4, LocalDate.class), rs.getString(5),
                    rs.getString(6), rs.getInt(7)))
            .optional().orElseThrow(() -> new NotFoundException("year-end close not found"));
        if (!"REQUESTED".equals(c.status())) {
            throw new ConflictException("this year-end close is already " + c.status());
        }
        if (c.requestedBy().equals(actor)) {
            throw new AccessDeniedException("the person who asked for the year-end close cannot decide it");
        }
        String why = blank(reason) ? null : reason.strip();
        if (why != null && why.length() > 300) {
            throw new IllegalArgumentException("reason is at most 300 characters");
        }
        if (!approve) {
            if (why == null || why.length() < 3) {
                throw new IllegalArgumentException("a rejection needs a reason");
            }
            jdbc.sql("UPDATE ledger.year_end_close SET status = 'REJECTED', decided_by = :a, decided_at = clock_timestamp(), "
                    + "decision_reason = :w WHERE close_id = :id")
                .param("a", actor).param("w", why).param("id", closeId).update();
            outbox.record(tenantId, "YearEndCloseRejected", "year_end_close", closeId.toString(),
                    "{\"closeId\":\"%s\",\"fiscalYear\":%d,\"decidedBy\":\"%s\"}".formatted(closeId, c.year(), actor),
                    "year-end:" + closeId + ":decided");
            return view(closeId, false);
        }
        if (c.lines() == 0) {
            jdbc.sql("UPDATE ledger.year_end_close SET status = 'POSTED', decided_by = :a, decided_at = clock_timestamp(), "
                    + "decision_reason = :w WHERE close_id = :id")
                .param("a", actor).param("w", why).param("id", closeId).update();
        } else {
            Currency currency = Currency.getInstance(c.currency());
            List<JournalLine> lines = new ArrayList<>();
            Map<String, BigDecimal> netByBranch = new TreeMap<>();
            jdbc.sql("SELECT branch_code, account_code, account_class, balance FROM ledger.year_end_close_line WHERE close_id = :id "
                    + "ORDER BY branch_code, account_class DESC, account_code")
                .param("id", closeId)
                .query((rs, i) -> {
                    String branch = rs.getString(1);
                    String code = rs.getString(2);
                    boolean income = "INCOME".equals(rs.getString(3));
                    BigDecimal balance = rs.getBigDecimal(4);
                    Money amount = Money.of(balance.abs().stripTrailingZeros(), currency);
                    // income is a credit balance, cleared by a debit; an expense the other way round
                    boolean debit = income == (balance.signum() > 0);
                    lines.add(debit ? JournalLine.debit(code, amount, branch) : JournalLine.credit(code, amount, branch));
                    netByBranch.merge(branch, income ? balance : balance.negate(), BigDecimal::add);
                    return null;
                }).list();
            netByBranch.forEach((branch, net) -> {
                if (net.signum() != 0) {
                    Money amount = Money.of(net.abs().stripTrailingZeros(), currency);
                    lines.add(net.signum() > 0 ? JournalLine.credit(c.account(), amount, branch) : JournalLine.debit(c.account(), amount, branch));
                }
            });
            UUID entryId = UUID.randomUUID();
            // The close must name its entry before the entry is posted into the closed December (V46 YE5).
            jdbc.sql("UPDATE ledger.year_end_close SET status = 'POSTED', decided_by = :a, decided_at = clock_timestamp(), "
                    + "decision_reason = :w, entry_id = :e WHERE close_id = :id")
                .param("a", actor).param("w", why).param("e", entryId).param("id", closeId).update();
            journal.post(new JournalEntry(entryId, tenantId, "year-end:" + closeId, c.end(), "YEAR_END", "year-end:" + c.year(), null, null,
                    lines), actor);
        }
        outbox.record(tenantId, "YearEndClosed", "year_end_close", closeId.toString(),
                "{\"closeId\":\"%s\",\"fiscalYear\":%d,\"decidedBy\":\"%s\"}".formatted(closeId, c.year(), actor),
                "year-end:" + closeId + ":decided");
        return view(closeId, false);
    }

    @Transactional(readOnly = true)
    public List<YearEndCloseView> closes(UUID tenantId) {
        session.bind(tenantId);
        return jdbc.sql("SELECT close_id FROM ledger.year_end_close ORDER BY requested_at DESC LIMIT 20").query(UUID.class).list()
            .stream().map(id -> view(id, false)).toList();
    }

    @Transactional(readOnly = true)
    public YearEndCloseView close(UUID tenantId, UUID closeId) {
        session.bind(tenantId);
        return view(closeId, false);
    }

    /** The balances a close recorded, per branch and account. */
    @Transactional(readOnly = true)
    public List<YearEndLine> lines(UUID tenantId, UUID closeId) {
        session.bind(tenantId);
        view(closeId, false);
        return jdbc.sql("""
                SELECT x.branch_code, x.account_code, a.name, x.account_class, x.balance
                  FROM ledger.year_end_close_line x
                  JOIN ledger.gl_account a ON a.tenant_id = x.tenant_id AND a.account_code = x.account_code
                 WHERE x.close_id = :id ORDER BY x.branch_code, x.account_class DESC, x.account_code
                """).param("id", closeId)
            .query((rs, i) -> new YearEndLine(rs.getString(1), rs.getString(2), rs.getString(3), rs.getString(4), m(rs.getBigDecimal(5))))
            .list();
    }

    // ------------------------------------------------------------------

    private YearEndCloseView view(UUID closeId, boolean replayed) {
        record R(int year, LocalDate end, String status, String account, String currency, int lines, BigDecimal income,
                 BigDecimal expenses, BigDecimal net, UUID entry, String requestedBy, OffsetDateTime requestedAt, String decidedBy,
                 OffsetDateTime decidedAt, String reason) { }
        R r = jdbc.sql("""
                SELECT fiscal_year, year_end, status, retained_earnings_account, currency, lines, total_income, total_expenses, net_result,
                       entry_id, requested_by, requested_at, decided_by, decided_at, decision_reason
                  FROM ledger.year_end_close WHERE close_id = :id
                """).param("id", closeId)
            .query((rs, i) -> new R(rs.getInt(1), rs.getObject(2, LocalDate.class), rs.getString(3), rs.getString(4), rs.getString(5),
                    rs.getInt(6), rs.getBigDecimal(7), rs.getBigDecimal(8), rs.getBigDecimal(9), rs.getObject(10, UUID.class),
                    rs.getString(11), rs.getObject(12, OffsetDateTime.class), rs.getString(13), rs.getObject(14, OffsetDateTime.class),
                    rs.getString(15)))
            .optional().orElseThrow(() -> new NotFoundException("year-end close not found"));
        List<BranchResult> branches = jdbc.sql("""
                SELECT branch_code, COALESCE(sum(balance) FILTER (WHERE account_class = 'INCOME'), 0),
                       COALESCE(sum(balance) FILTER (WHERE account_class = 'EXPENSE'), 0)
                  FROM ledger.year_end_close_line WHERE close_id = :id GROUP BY branch_code ORDER BY branch_code
                """).param("id", closeId)
            .query((rs, i) -> new BranchResult(rs.getString(1), m(rs.getBigDecimal(2)), m(rs.getBigDecimal(3)),
                    m(rs.getBigDecimal(2).subtract(rs.getBigDecimal(3)))))
            .list();
        return new YearEndCloseView(closeId, r.year(), r.end(), r.status(), r.account(), r.currency(), r.lines(), m(r.income()),
                m(r.expenses()), m(r.net()), r.entry(), r.requestedBy(), r.requestedAt(), r.decidedBy(), r.decidedAt(), r.reason(), branches,
                replayed);
    }

    private List<Balance> balances(LocalDate end) {
        return jdbc.sql(BALANCES).param("d", end)
            .query((rs, i) -> new Balance(rs.getString(1), rs.getString(2), rs.getString(3), rs.getString(4), rs.getString(5),
                    rs.getBigDecimal(6), rs.getBoolean(7)))
            .list();
    }

    /** Balances the closing entry could not post: another currency, a blocked account, or more decimals than the currency has. */
    private static List<String> problems(List<Balance> balances, String currency) {
        List<String> problems = new ArrayList<>();
        for (Balance b : balances) {
            if (!b.currency().equals(currency)) {
                problems.add(b.account() + " (" + b.branch() + ") holds " + b.balance().toPlainString() + " " + b.currency()
                        + "; only " + currency + " can be closed to retained earnings");
            } else if (!b.postable()) {
                problems.add(b.account() + " (" + b.branch() + ") is blocked or not postable but holds " + m(b.balance())
                        + "; make it active to close it");
            } else if (b.balance().stripTrailingZeros().scale() > Currency.getInstance(currency).getDefaultFractionDigits()) {
                problems.add(b.account() + " (" + b.branch() + ") holds " + b.balance().toPlainString() + ", a fraction of a cent");
            }
        }
        return problems;
    }

    private static BigDecimal[] totals(List<Balance> balances) {
        BigDecimal income = BigDecimal.ZERO;
        BigDecimal expenses = BigDecimal.ZERO;
        for (Balance b : balances) {
            if ("INCOME".equals(b.accountClass())) {
                income = income.add(b.balance());
            } else {
                expenses = expenses.add(b.balance());
            }
        }
        return new BigDecimal[] {income, expenses};
    }

    private static List<BranchResult> branches(List<Balance> balances) {
        Map<String, BigDecimal[]> by = new TreeMap<>();
        for (Balance b : balances) {
            BigDecimal[] t = by.computeIfAbsent(b.branch(), k -> new BigDecimal[] {BigDecimal.ZERO, BigDecimal.ZERO});
            int k = "INCOME".equals(b.accountClass()) ? 0 : 1;
            t[k] = t[k].add(b.balance());
        }
        List<BranchResult> out = new ArrayList<>();
        by.forEach((branch, t) -> out.add(new BranchResult(branch, m(t[0]), m(t[1]), m(t[0].subtract(t[1])))));
        return out;
    }

    /** The database's reason a year cannot be closed yet (without its rule code), or null. */
    private String blocker(int year) {
        String b = jdbc.sql("SELECT ledger.year_end_blocker(tenancy.current_tenant(), :y)").param("y", year).query(String.class)
            .optional().orElse(null);
        return b == null ? null : b.replaceFirst("^[A-Z_]+: ", "");
    }

    private String baseCurrency() {
        return jdbc.sql("SELECT base_currency FROM tenancy.tenant").query(String.class).single();
    }

    private static int year(Integer year) {
        if (year == null || year < 2000 || year > 2200) {
            throw new IllegalArgumentException("fiscalYear (2000-2200) is required");
        }
        return year;
    }

    private static String m(BigDecimal v) {
        return v.setScale(2, RoundingMode.HALF_EVEN).toPlainString();
    }

    private static boolean blank(String s) {
        return s == null || s.isBlank();
    }
}
