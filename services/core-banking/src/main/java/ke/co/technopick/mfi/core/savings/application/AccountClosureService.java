package ke.co.technopick.mfi.core.savings.application;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.util.ArrayList;
import java.util.Currency;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import ke.co.technopick.mfi.canonical.Money;
import ke.co.technopick.mfi.core.accounting.application.JournalPosting;
import ke.co.technopick.mfi.core.accounting.domain.JournalEntry;
import ke.co.technopick.mfi.core.accounting.domain.JournalLine;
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
 * Closing one savings account while the member stays (ADR-0057). Staff ask, with a reason, for the balance and the
 * interest accrued since the last monthly credit (less withholding tax) to be paid into another active account of the
 * same member, or in cash from the asking teller's till. A branch manager or supervisor who did not ask approves, which
 * fixes the figures on the business date, posts them and closes the account. The database checks all of it (V50).
 */
@Service
public class AccountClosureService {

    public enum Method { TRANSFER, CASH }

    /** What closing the account would pay today, and what stops it. */
    public record ClosureQuote(String accountNumber, String customerNumber, String currency, String status, String balance,
                               String interestGross, String interestTax, String payout, List<String> blockers,
                               List<String> payoutAccounts) { }

    public record ClosureView(UUID closureId, String accountNumber, String customerNumber, String currency, String reason,
                              Method payoutMethod, String payoutAccountNumber, String tillCode, String status, String requestedBy,
                              OffsetDateTime requestedAt, String decidedBy, OffsetDateTime decidedAt, String decisionReason,
                              LocalDate businessDate, String balance, String interestGross, String interestTax, String payout,
                              UUID entryId, List<String> blockers, boolean replayed) { }

    private record Figures(UUID accountId, String number, String customerNumber, UUID customerId, String status, String control,
                           String branch, String currency, BigDecimal balance, BigDecimal interest, BigDecimal tax, String payable,
                           String taxAccount) {
        BigDecimal payout() {
            return balance.add(interest).subtract(tax);
        }
    }

    private final JdbcClient jdbc;
    private final TenantSession session;
    private final BusinessDates businessDates;
    private final JournalPosting journal;
    private final TillService tills;
    private final Outbox outbox;

    public AccountClosureService(JdbcClient jdbc, TenantSession session, BusinessDates businessDates, JournalPosting journal,
                                 TillService tills, Outbox outbox) {
        this.jdbc = jdbc;
        this.session = session;
        this.businessDates = businessDates;
        this.journal = journal;
        this.tills = tills;
        this.outbox = outbox;
    }

    @Transactional(readOnly = true)
    public ClosureQuote quote(UUID tenantId, String accountNumber) {
        session.bind(tenantId);
        Figures f = figures(accountNumber.strip(), false);
        return new ClosureQuote(f.number(), f.customerNumber(), f.currency(), f.status(), plain(f.balance()), plain(f.interest()),
                plain(f.tax()), plain(f.payout()), blockers(f), payoutAccounts(f));
    }

    @Transactional
    public ClosureView request(UUID tenantId, String idempotencyKey, String accountNumber, String reason, Method method,
                               String payoutAccountNumber, String actor) {
        session.bind(tenantId);
        Optional<UUID> replay = jdbc.sql("SELECT closure_id FROM savings.account_closure WHERE idempotency_key = :k")
            .param("k", idempotencyKey).query(UUID.class).optional();
        if (replay.isPresent()) {
            ClosureView v = view(replay.get(), true);
            if (!v.accountNumber().equals(accountNumber.strip()) || v.payoutMethod() != method) {
                throw new ConflictException("idempotency key already used for a different closure");
            }
            return v;
        }
        if (reason == null || reason.strip().length() < 3) {
            throw new IllegalArgumentException("say why the account is being closed");
        }
        Figures f = figures(accountNumber.strip(), true);
        if ("CLOSED".equals(f.status())) {
            throw new ConflictException("account " + f.number() + " is already closed");
        }
        if (jdbc.sql("SELECT count(*) FROM savings.account_closure WHERE account_id = :a AND status = 'REQUESTED'")
                .param("a", f.accountId()).query(Integer.class).single() > 0) {
            throw new ConflictException("a closure of account " + f.number() + " is already waiting");
        }
        UUID payoutAccount = null;
        UUID sessionId = null;
        if (method == Method.TRANSFER) {
            if (payoutAccountNumber == null || payoutAccountNumber.isBlank()) {
                throw new IllegalArgumentException("name the member's account that receives the money");
            }
            payoutAccount = jdbc.sql("""
                    SELECT account_id FROM savings.deposit_account
                     WHERE account_number = :n AND customer_id = :c AND status = 'ACTIVE' AND currency = :ccy AND branch_code = :b
                       AND account_id <> :a
                    """).param("n", payoutAccountNumber.strip()).param("c", f.customerId()).param("ccy", f.currency())
                .param("b", f.branch()).param("a", f.accountId()).query(UUID.class).optional()
                .orElseThrow(() -> new IllegalArgumentException("the money goes to another active account of the same member at "
                        + f.branch() + " in " + f.currency()));
        } else {
            TillService.OpenTill till = tills.openTillOf(actor)
                .orElseThrow(() -> new IllegalArgumentException("open your till before paying a closure out in cash"));
            if (!till.branchCode().equals(f.branch()) || !till.currency().equals(f.currency())) {
                throw new IllegalArgumentException("your till " + till.tillCode() + " is at branch " + till.branchCode()
                        + "; the account is held at " + f.branch());
            }
            sessionId = till.sessionId();
        }
        UUID id = UUID.randomUUID();
        jdbc.sql("""
                INSERT INTO savings.account_closure (tenant_id, closure_id, idempotency_key, account_id, reason, payout_method,
                    payout_account_id, session_id, requested_by)
                VALUES (tenancy.current_tenant(), :id, :k, :a, :r, :m, :p, :s, :actor)
                """).param("id", id).param("k", idempotencyKey).param("a", f.accountId()).param("r", reason.strip())
            .param("m", method.name()).param("p", payoutAccount).param("s", sessionId).param("actor", actor).update();
        return view(id, false);
    }

    @Transactional
    public ClosureView approve(UUID tenantId, UUID closureId, String actor) {
        session.bind(tenantId);
        Waiting w = lockWaiting(closureId);
        if (w.requestedBy().equals(actor)) {
            throw new AccessDeniedException("the person who asked for the closure cannot approve it");
        }
        Figures f = figures(w.accountNumber(), true);
        List<String> blockers = blockers(f);
        if (!blockers.isEmpty()) {
            throw new ConflictException("the account cannot close yet: " + String.join("; ", blockers));
        }
        LocalDate today = businessDates.current();
        Currency ccy = Currency.getInstance(f.currency());
        List<JournalLine> lines = new ArrayList<>();
        if (f.balance().signum() > 0) {
            lines.add(JournalLine.onAccount(f.control(), Side.DEBIT, Money.of(f.balance(), ccy), f.branch(), f.accountId()));
        }
        if (f.interest().signum() > 0) {
            lines.add(JournalLine.debit(f.payable(), Money.of(f.interest(), ccy), f.branch()));
        }
        if (f.tax().signum() > 0) {
            lines.add(JournalLine.credit(f.taxAccount(), Money.of(f.tax(), ccy), f.branch()));
        }
        if (f.payout().signum() > 0) {
            if (w.method() == Method.TRANSFER) {
                record Target(String control, String status) { }
                Target t = jdbc.sql("SELECT gl_control_account, status FROM savings.deposit_account WHERE account_id = :a FOR UPDATE")
                    .param("a", w.payoutAccount()).query((rs, i) -> new Target(rs.getString(1), rs.getString(2))).single();
                if (!"ACTIVE".equals(t.status())) {
                    throw new ConflictException("the receiving account is " + t.status() + "; cancel and ask again");
                }
                lines.add(JournalLine.onAccount(t.control(), Side.CREDIT, Money.of(f.payout(), ccy), f.branch(), w.payoutAccount()));
            } else {
                String status = jdbc.sql("SELECT status FROM savings.till_session WHERE session_id = :s").param("s", w.sessionId())
                    .query(String.class).single();
                if (!"OPEN".equals(status)) {
                    throw new ConflictException("the teller's till is no longer open; cancel and ask again");
                }
                String tillGl = tills.tillGlOfSession(w.sessionId());
                BigDecimal inTill = tills.tillCash(tillGl);
                if (inTill.compareTo(f.payout()) < 0) {
                    throw new ConflictException("the teller's till holds only " + plain(inTill) + "; " + plain(f.payout()) + " is needed");
                }
                lines.add(JournalLine.credit(tillGl, Money.of(f.payout(), ccy), f.branch()));
            }
        }
        UUID entryId = null;
        if (!lines.isEmpty()) {
            entryId = UUID.randomUUID();
            journal.post(new JournalEntry(entryId, tenantId, "closure:" + closureId, today, "CLOSURE", "closure:" + f.number(), null,
                    null, lines), actor);
        }
        jdbc.sql("""
                UPDATE savings.account_closure SET status = 'APPROVED', decided_by = :a, decided_at = clock_timestamp(),
                       business_date = :d, balance = :b, interest_gross = :i, interest_tax = :t, payout = :p, entry_id = :e
                 WHERE closure_id = :id
                """).param("a", actor).param("d", today).param("b", f.balance()).param("i", f.interest()).param("t", f.tax())
            .param("p", f.payout()).param("e", entryId).param("id", closureId).update();
        jdbc.sql("UPDATE savings.deposit_account SET status = 'CLOSED' WHERE account_id = :a").param("a", f.accountId()).update();
        outbox.record(tenantId, "SavingsAccountClosed", "deposit_account", f.accountId().toString(),
                "{\"accountNumber\":\"%s\",\"payout\":\"%s\",\"method\":\"%s\"}".formatted(f.number(), plain(f.payout()), w.method()),
                "closure:" + closureId);
        return view(closureId, false);
    }

    /** Rejects (a second person, with a reason) or cancels (anyone allowed to ask, with a reason) a waiting closure. */
    @Transactional
    public ClosureView end(UUID tenantId, UUID closureId, boolean reject, String reason, String actor) {
        session.bind(tenantId);
        Waiting w = lockWaiting(closureId);
        if (reason == null || reason.strip().length() < 3) {
            throw new IllegalArgumentException(reject ? "a rejection needs a reason" : "say why the closure is cancelled");
        }
        if (reject && w.requestedBy().equals(actor)) {
            throw new AccessDeniedException("the person who asked cannot reject; cancel the request instead");
        }
        jdbc.sql("""
                UPDATE savings.account_closure SET status = :s, decided_by = :a, decided_at = clock_timestamp(), decision_reason = :r
                 WHERE closure_id = :id
                """).param("s", reject ? "REJECTED" : "CANCELLED").param("a", actor).param("r", reason.strip())
            .param("id", closureId).update();
        return view(closureId, false);
    }

    @Transactional(readOnly = true)
    public List<ClosureView> closures(UUID tenantId, String status) {
        session.bind(tenantId);
        return jdbc.sql("""
                SELECT closure_id FROM savings.account_closure WHERE (CAST(:s AS text) IS NULL OR status = :s)
                 ORDER BY requested_at DESC LIMIT 200
                """).param("s", status).query(UUID.class).list().stream().map(id -> view(id, false)).toList();
    }

    @Transactional(readOnly = true)
    public ClosureView closure(UUID tenantId, UUID closureId) {
        session.bind(tenantId);
        return view(closureId, false);
    }

    // ------------------------------------------------------------------ internals

    private record Waiting(String accountNumber, Method method, UUID payoutAccount, UUID sessionId, String requestedBy) { }

    private Waiting lockWaiting(UUID closureId) {
        record Row(String number, String method, UUID payout, UUID sessionId, String requestedBy, String status) { }
        Row r = jdbc.sql("""
                SELECT a.account_number, c.payout_method, c.payout_account_id, c.session_id, c.requested_by, c.status
                  FROM savings.account_closure c JOIN savings.deposit_account a ON a.tenant_id = c.tenant_id AND a.account_id = c.account_id
                 WHERE c.closure_id = :id FOR UPDATE OF c
                """).param("id", closureId)
            .query((rs, i) -> new Row(rs.getString(1), rs.getString(2), rs.getObject(3, UUID.class), rs.getObject(4, UUID.class),
                    rs.getString(5), rs.getString(6)))
            .optional().orElseThrow(() -> new NotFoundException("account closure not found"));
        if (!"REQUESTED".equals(r.status())) {
            throw new ConflictException("the closure is already " + r.status());
        }
        return new Waiting(r.number(), Method.valueOf(r.method()), r.payout(), r.sessionId(), r.requestedBy());
    }

    private Figures figures(String accountNumber, boolean lock) {
        return jdbc.sql("""
                SELECT a.account_id, a.account_number, a.customer_ref, a.customer_id, a.status, a.gl_control_account, a.branch_code,
                       a.currency, b.ledger_balance, membership.unposted_interest(a.tenant_id, a.account_id) AS interest,
                       savings.tax_rate_for(a.tenant_id, a.account_id,
                           (SELECT bd.current_date_ FROM tenancy.business_date bd WHERE bd.tenant_id = a.tenant_id)) AS withholding_tax_rate,
                       p.gl_interest_payable, p.gl_withholding_tax
                  FROM savings.deposit_account a
                  JOIN savings.account_balance b ON b.tenant_id = a.tenant_id AND b.account_id = a.account_id
                  JOIN savings.deposit_product p ON p.tenant_id = a.tenant_id AND p.product_code = a.product_code
                 WHERE a.account_number = :n
                """ + (lock ? " FOR UPDATE OF a" : "")).param("n", accountNumber)
            .query((rs, n) -> {
                BigDecimal interest = rs.getBigDecimal("interest");
                BigDecimal tax = interest.multiply(rs.getBigDecimal("withholding_tax_rate")).divide(BigDecimal.valueOf(100), 2,
                        RoundingMode.HALF_UP);
                return new Figures(rs.getObject("account_id", UUID.class), rs.getString("account_number"), rs.getString("customer_ref"),
                        rs.getObject("customer_id", UUID.class), rs.getString("status"), rs.getString("gl_control_account"),
                        rs.getString("branch_code"), rs.getString("currency"), rs.getBigDecimal("ledger_balance"), interest, tax,
                        rs.getString("gl_interest_payable"), rs.getString("gl_withholding_tax"));
            }).optional().orElseThrow(() -> new NotFoundException("account " + accountNumber + " not found"));
    }

    /** What stops the account closing today, in plain words (the database checks the same at approval). */
    private List<String> blockers(Figures f) {
        List<String> b = new ArrayList<>();
        if ("CLOSED".equals(f.status())) {
            b.add("the account is already closed");
            return b;
        }
        if (f.balance().signum() < 0) {
            b.add("the account is overdrawn by " + plain(f.balance().negate()));
        }
        int holds = count("SELECT count(*) FROM savings.account_hold WHERE account_id = :a AND status = 'ACTIVE'", f.accountId());
        if (holds > 0) {
            b.add(holds + " active hold(s) on the account (guarantees or payments in progress)");
        }
        int waiting = count("SELECT count(*) FROM savings.teller_transaction WHERE account_id = :a AND status = 'PENDING_APPROVAL'",
                f.accountId());
        if (waiting > 0) {
            b.add(waiting + " teller transaction(s) waiting for approval");
        }
        int deposits = count("SELECT count(*) FROM termdep.deposit WHERE savings_account_id = :a AND status = 'ACTIVE'", f.accountId());
        if (deposits > 0) {
            b.add(deposits + " fixed deposit(s) pay into this account at maturity");
        }
        return b;
    }

    private List<String> payoutAccounts(Figures f) {
        if (f.customerId() == null) {
            return List.of();
        }
        return jdbc.sql("""
                SELECT account_number FROM savings.deposit_account
                 WHERE customer_id = :c AND status = 'ACTIVE' AND currency = :ccy AND branch_code = :b AND account_id <> :a
                 ORDER BY account_number
                """).param("c", f.customerId()).param("ccy", f.currency()).param("b", f.branch()).param("a", f.accountId())
            .query(String.class).list();
    }

    private int count(String sql, UUID accountId) {
        return jdbc.sql(sql).param("a", accountId).query(Integer.class).single();
    }

    private ClosureView view(UUID id, boolean replayed) {
        ClosureView v = jdbc.sql("""
                SELECT c.closure_id, a.account_number, a.customer_ref, a.currency, c.reason, c.payout_method, p.account_number,
                       t.till_code, c.status, c.requested_by, c.requested_at, c.decided_by, c.decided_at, c.decision_reason,
                       c.business_date, c.balance, c.interest_gross, c.interest_tax, c.payout, c.entry_id
                  FROM savings.account_closure c
                  JOIN savings.deposit_account a ON a.tenant_id = c.tenant_id AND a.account_id = c.account_id
                  LEFT JOIN savings.deposit_account p ON p.tenant_id = c.tenant_id AND p.account_id = c.payout_account_id
                  LEFT JOIN savings.till_session s ON s.tenant_id = c.tenant_id AND s.session_id = c.session_id
                  LEFT JOIN savings.till t ON t.tenant_id = s.tenant_id AND t.till_id = s.till_id
                 WHERE c.closure_id = :id
                """).param("id", id)
            .query((rs, i) -> new ClosureView(rs.getObject(1, UUID.class), rs.getString(2), rs.getString(3), rs.getString(4),
                    rs.getString(5), Method.valueOf(rs.getString(6)), rs.getString(7), rs.getString(8), rs.getString(9), rs.getString(10),
                    rs.getObject(11, OffsetDateTime.class), rs.getString(12), rs.getObject(13, OffsetDateTime.class), rs.getString(14),
                    rs.getObject(15, LocalDate.class), plainOrNull(rs.getBigDecimal(16)), plainOrNull(rs.getBigDecimal(17)),
                    plainOrNull(rs.getBigDecimal(18)), plainOrNull(rs.getBigDecimal(19)), rs.getObject(20, UUID.class), List.of(), replayed))
            .optional().orElseThrow(() -> new NotFoundException("account closure not found"));
        if (!"REQUESTED".equals(v.status())) {
            return v;
        }
        // a waiting closure shows what it would pay today and what stops it
        Figures f = figures(v.accountNumber(), false);
        return new ClosureView(v.closureId(), v.accountNumber(), v.customerNumber(), v.currency(), v.reason(), v.payoutMethod(),
                v.payoutAccountNumber(), v.tillCode(), v.status(), v.requestedBy(), v.requestedAt(), null, null, null, null,
                plain(f.balance()), plain(f.interest()), plain(f.tax()), plain(f.payout()), null, blockers(f), replayed);
    }

    private static String plainOrNull(BigDecimal v) {
        return v == null ? null : plain(v);
    }

    private static String plain(BigDecimal v) {
        return v.setScale(2, RoundingMode.HALF_EVEN).toPlainString();
    }
}
