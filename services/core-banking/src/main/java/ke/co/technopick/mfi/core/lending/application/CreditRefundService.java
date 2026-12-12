package ke.co.technopick.mfi.core.lending.application;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.nio.charset.StandardCharsets;
import java.time.LocalDate;
import java.time.OffsetDateTime;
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
import ke.co.technopick.mfi.core.tenancy.persistence.BusinessDates;
import ke.co.technopick.mfi.core.tenancy.persistence.TenantSession;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.security.access.AccessDeniedException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * Refunds of credit left on closed loans (ADR-0032, ADR-0071). One person asks for the refund to one of the member's own
 * savings accounts, in cash from their own open till, or by M-Pesa to the member's registered phone; another approves
 * it. Savings and cash refunds are paid at approval. An approved M-Pesa refund reserves the credit until finance or
 * operations records the M-Pesa receipt (or cancels it). The database re-checks ownership, the closed loan, the till,
 * the amount against the credit and every posting (V29, V64).
 */
@Service
public class CreditRefundService {

    public record RefundView(UUID refundId, String loanNumber, String amount, String currency, String method,
                             String accountNumber, String reason, String status, String requestedBy, OffsetDateTime requestedAt,
                             String decidedBy, OffsetDateTime decidedAt, String decisionReason, LocalDate businessDate,
                             UUID entryId, String creditRemaining, String tillCode, String msisdnMasked, String shortCode,
                             String mpesaReceipt, String paidBy, LocalDate paidOn, String cancelledBy, String cancelReason,
                             boolean awaitingPayment) { }

    public static final java.util.Set<String> METHODS = java.util.Set.of("SAVINGS", "CASH", "MPESA");

    private final JdbcClient jdbc;
    private final TenantSession session;
    private final BusinessDates businessDates;
    private final JournalPosting journal;

    public CreditRefundService(JdbcClient jdbc, TenantSession session, BusinessDates businessDates, JournalPosting journal) {
        this.jdbc = jdbc;
        this.session = session;
        this.businessDates = businessDates;
        this.journal = journal;
    }

    private static String m(BigDecimal v) {
        return v.setScale(2, RoundingMode.HALF_UP).toPlainString();
    }

    private static final String VIEW = """
            SELECT r.refund_id, l.loan_number, r.amount, l.currency, r.method, a.account_number, r.reason, r.status,
                   r.requested_by, r.requested_at, r.decided_by, r.decided_at, r.decision_reason, r.business_date, r.entry_id,
                   lending.loan_credit(l.tenant_id, l.loan_id) AS credit, t.till_code, r.msisdn_masked, r.short_code,
                   r.mpesa_receipt, r.paid_by, r.paid_on, r.cancelled_by, r.cancel_reason
              FROM lending.credit_refund r
              JOIN lending.loan l ON l.tenant_id = r.tenant_id AND l.loan_id = r.loan_id
              LEFT JOIN savings.deposit_account a ON a.tenant_id = r.tenant_id AND a.account_id = r.deposit_account_id
              LEFT JOIN savings.till_session ts ON ts.tenant_id = r.tenant_id AND ts.session_id = r.session_id
              LEFT JOIN savings.till t ON t.tenant_id = ts.tenant_id AND t.till_id = ts.till_id
            """;

    private static RefundView row(java.sql.ResultSet rs) throws java.sql.SQLException {
        return new RefundView(rs.getObject(1, UUID.class), rs.getString(2), m(rs.getBigDecimal(3)), rs.getString(4), rs.getString(5),
                rs.getString(6), rs.getString(7), rs.getString(8), rs.getString(9), rs.getObject(10, OffsetDateTime.class),
                rs.getString(11), rs.getObject(12, OffsetDateTime.class), rs.getString(13), rs.getObject(14, LocalDate.class),
                rs.getObject(15, UUID.class), m(rs.getBigDecimal(16)), rs.getString(17), rs.getString(18), rs.getString(19),
                rs.getString(20), rs.getString(21), rs.getObject(22, LocalDate.class), rs.getString(23), rs.getString(24),
                "MPESA".equals(rs.getString(5)) && "APPROVED".equals(rs.getString(8)));
    }

    private RefundView view(UUID refundId) {
        return jdbc.sql(VIEW + " WHERE r.refund_id = :id").param("id", refundId).query((rs, i) -> row(rs)).optional()
            .orElseThrow(() -> new NotFoundException("refund not found"));
    }

    @Transactional
    public RefundView request(UUID tenantId, String loanNumber, String idempotencyKey, String method, String accountNumber,
                              String amount, String reason, String actor) {
        session.bind(tenantId);
        Optional<UUID> replay = jdbc.sql("SELECT refund_id FROM lending.credit_refund WHERE idempotency_key = :k")
            .param("k", idempotencyKey).query(UUID.class).optional();
        if (replay.isPresent()) {
            return view(replay.get());
        }
        if (amount == null || !amount.matches("^\\d{1,13}(\\.\\d{1,2})?$") || new BigDecimal(amount).signum() <= 0) {
            throw new IllegalArgumentException("amount must be a positive amount with at most two decimals");
        }
        String how = method == null || method.isBlank() ? "SAVINGS" : method.strip();
        if (!METHODS.contains(how)) {
            throw new IllegalArgumentException("method must be SAVINGS, CASH or MPESA");
        }
        record L(UUID id, String status, BigDecimal credit, String branch, String msisdn) { }
        L l = jdbc.sql("""
                SELECT l.loan_id, l.status, lending.loan_credit(l.tenant_id, l.loan_id), l.branch_code, c.msisdn
                  FROM lending.loan l
                  LEFT JOIN customer.customer c ON c.tenant_id = l.tenant_id AND c.customer_id = l.customer_id
                 WHERE l.loan_number = :n FOR UPDATE OF l
                """).param("n", loanNumber)
            .query((rs, i) -> new L(rs.getObject(1, UUID.class), rs.getString(2), rs.getBigDecimal(3), rs.getString(4),
                    rs.getString(5))).optional()
            .orElseThrow(() -> new NotFoundException("loan " + loanNumber + " not found"));
        if (!"CLOSED".equals(l.status())) {
            throw new ConflictException("only credit on a closed loan is refunded; loan " + loanNumber + " is " + l.status());
        }
        BigDecimal value = new BigDecimal(amount);
        if (value.compareTo(l.credit()) > 0) {
            throw new ConflictException("the loan holds " + m(l.credit()) + " of credit; " + amount + " cannot be refunded");
        }
        UUID account = null;
        UUID till = null;
        String masked = null;
        switch (how) {
            case "SAVINGS" -> {
                if (accountNumber == null || accountNumber.isBlank()) {
                    throw new IllegalArgumentException("name the member's savings account to refund to");
                }
                account = jdbc.sql("SELECT account_id FROM savings.deposit_account WHERE account_number = :a")
                    .param("a", accountNumber.strip()).query(UUID.class).optional()
                    .orElseThrow(() -> new IllegalArgumentException("savings account " + accountNumber + " not found"));
            }
            case "CASH" -> till = jdbc.sql("""
                        SELECT s.session_id FROM savings.till_session s JOIN savings.till t ON t.tenant_id = s.tenant_id AND t.till_id = s.till_id
                         WHERE s.teller = :a AND s.status = 'OPEN' AND t.branch_code = :b
                        """).param("a", actor).param("b", l.branch()).query(UUID.class).optional()
                .orElseThrow(() -> new ConflictException("open your till at branch " + l.branch() + " to pay this refund in cash"));
            default -> {
                if (l.msisdn() == null) {
                    throw new ConflictException("the member has no registered phone for an M-Pesa refund");
                }
                masked = l.msisdn().substring(0, 4) + "*****" + l.msisdn().substring(l.msisdn().length() - 3);
            }
        }
        if (!"SAVINGS".equals(how) && accountNumber != null && !accountNumber.isBlank()) {
            throw new IllegalArgumentException("a savings account is named only for a refund to savings");
        }
        UUID id = UUID.nameUUIDFromBytes((tenantId + "|refund|" + idempotencyKey).getBytes(StandardCharsets.UTF_8));
        jdbc.sql("""
                INSERT INTO lending.credit_refund (tenant_id, refund_id, idempotency_key, loan_id, amount, method, deposit_account_id,
                    session_id, msisdn_masked, reason, requested_by)
                VALUES (:t, :id, :k, :loan, :amount, :method, :account, :till, :masked, :reason, :by)
                """).param("t", tenantId).param("id", id).param("k", idempotencyKey).param("loan", l.id()).param("amount", value)
            .param("method", how).param("account", account).param("till", till).param("masked", masked)
            .param("reason", reason == null ? null : reason.strip()).param("by", actor).update();
        return view(id);
    }

    @Transactional
    public RefundView decide(UUID tenantId, UUID refundId, boolean approve, String reason, String actor) {
        session.bind(tenantId);
        record R(UUID loan, String status, String requestedBy, BigDecimal amount, UUID account, String method, UUID session) { }
        R r = jdbc.sql("""
                SELECT loan_id, status, requested_by, amount, deposit_account_id, method, session_id FROM lending.credit_refund
                 WHERE refund_id = :id FOR UPDATE
                """)
            .param("id", refundId)
            .query((rs, i) -> new R(rs.getObject(1, UUID.class), rs.getString(2), rs.getString(3), rs.getBigDecimal(4),
                    rs.getObject(5, UUID.class), rs.getString(6), rs.getObject(7, UUID.class)))
            .optional().orElseThrow(() -> new NotFoundException("refund not found"));
        if (!"REQUESTED".equals(r.status())) {
            throw new ConflictException("refund is already " + r.status());
        }
        if (r.requestedBy().equals(actor)) {
            throw new AccessDeniedException("the person who asked for the refund cannot decide it");
        }
        String why = reason == null || reason.isBlank() ? null : reason.strip();
        if (!approve) {
            if (why == null || why.length() < 3) {
                throw new IllegalArgumentException("a rejection needs a reason");
            }
            jdbc.sql("""
                    UPDATE lending.credit_refund SET status = 'REJECTED', decided_by = :a, decided_at = clock_timestamp(),
                           decision_reason = :r WHERE refund_id = :id
                    """).param("a", actor).param("r", why).param("id", refundId).update();
            return view(refundId);
        }
        jdbc.sql("SELECT 1 FROM lending.loan WHERE loan_id = :l FOR UPDATE").param("l", r.loan()).query(Integer.class).single();
        record P(String number, String loanBranch, String currency, String overpaymentGl) { }
        P p = jdbc.sql("""
                SELECT l.loan_number, l.branch_code, l.currency, v.gl_overpayment
                  FROM lending.loan l
                  JOIN lending.loan_product_version v ON v.tenant_id = l.tenant_id AND v.version_id = l.product_version_id
                 WHERE l.loan_id = :loan
                """).param("loan", r.loan())
            .query((rs, i) -> new P(rs.getString(1), rs.getString(2), rs.getString(3), rs.getString(4)))
            .single();
        BigDecimal credit = jdbc.sql("SELECT lending.loan_credit(tenant_id, loan_id) FROM lending.loan WHERE loan_id = :l")
            .param("l", r.loan()).query(BigDecimal.class).single();
        if (r.amount().compareTo(credit) > 0) {
            throw new ConflictException("the loan now holds " + m(credit) + " of credit; the refund of " + m(r.amount()) + " no longer fits");
        }
        Currency ccy = Currency.getInstance(p.currency());
        Money amount = Money.of(r.amount().setScale(ccy.getDefaultFractionDigits(), RoundingMode.UNNECESSARY), ccy);
        LocalDate today = businessDates.current();
        if ("MPESA".equals(r.method())) {
            // The credit is reserved now and paid when the M-Pesa receipt is recorded (ADR-0071).
            jdbc.sql("""
                    UPDATE lending.credit_refund SET status = 'APPROVED', decided_by = :a, decided_at = clock_timestamp(),
                           decision_reason = :r, business_date = :d WHERE refund_id = :id
                    """).param("a", actor).param("r", why).param("d", today).param("id", refundId).update();
            return view(refundId);
        }
        JournalLine destination;
        if ("CASH".equals(r.method())) {
            record Till(String status, String gl, String branch) { }
            Till t = jdbc.sql("""
                    SELECT s.status, t.gl_cash, t.branch_code FROM savings.till_session s
                      JOIN savings.till t ON t.tenant_id = s.tenant_id AND t.till_id = s.till_id WHERE s.session_id = :s FOR UPDATE OF s
                    """).param("s", r.session()).query((rs, i) -> new Till(rs.getString(1), rs.getString(2), rs.getString(3))).single();
            if (!"OPEN".equals(t.status())) {
                throw new ConflictException("the till that would pay this refund is no longer open; reject it and ask again");
            }
            destination = JournalLine.credit(t.gl(), amount, t.branch());
        } else {
            record Acc(String control, String branch) { }
            Acc a = jdbc.sql("SELECT gl_control_account, branch_code FROM savings.deposit_account WHERE account_id = :a")
                .param("a", r.account()).query((rs, i) -> new Acc(rs.getString(1), rs.getString(2))).single();
            destination = JournalLine.onAccount(a.control(), Side.CREDIT, amount, a.branch(), r.account());
        }
        String key = "loan:" + r.loan() + ":CREDIT_REFUND:" + refundId;
        UUID entryId = UUID.nameUUIDFromBytes((tenantId + "|" + key).getBytes(StandardCharsets.UTF_8));
        journal.post(new JournalEntry(entryId, tenantId, key, today, "LOAN", "refund:" + p.number(), null, null, List.of(
                JournalLine.debit(p.overpaymentGl(), amount, p.loanBranch()), destination)), actor);
        jdbc.sql("""
                UPDATE lending.credit_refund SET status = 'APPROVED', decided_by = :a, decided_at = clock_timestamp(),
                       decision_reason = :r, business_date = :d, entry_id = :e WHERE refund_id = :id
                """).param("a", actor).param("r", why).param("d", today).param("e", entryId).param("id", refundId).update();
        return view(refundId);
    }

    /** Records the M-Pesa payment of an approved refund: its receipt and the B2C account it was paid from (ADR-0071). */
    @Transactional
    public RefundView recordPayment(UUID tenantId, UUID refundId, String receipt, String shortCode, String actor) {
        session.bind(tenantId);
        record R(UUID loan, String status, String method, String requestedBy, BigDecimal amount) { }
        R r = jdbc.sql("SELECT loan_id, status, method, requested_by, amount FROM lending.credit_refund WHERE refund_id = :id FOR UPDATE")
            .param("id", refundId)
            .query((rs, i) -> new R(rs.getObject(1, UUID.class), rs.getString(2), rs.getString(3), rs.getString(4), rs.getBigDecimal(5)))
            .optional().orElseThrow(() -> new NotFoundException("refund not found"));
        if (!"MPESA".equals(r.method()) || !"APPROVED".equals(r.status())) {
            throw new ConflictException("only an approved M-Pesa refund waits for its payment; this one is " + r.method() + " " + r.status());
        }
        if (r.requestedBy().equals(actor)) {
            throw new AccessDeniedException("the person who asked for the refund cannot record its payment");
        }
        String ref = receipt == null ? "" : receipt.strip().toUpperCase(java.util.Locale.ROOT);
        if (!ref.matches("^[A-Z0-9]{10}$")) {
            throw new IllegalArgumentException("the M-Pesa receipt is 10 letters and digits, like SKL1A2B3C4");
        }
        if (jdbc.sql("SELECT count(*) FROM lending.credit_refund WHERE mpesa_receipt = :r").param("r", ref).query(Integer.class).single() > 0) {
            throw new ConflictException("M-Pesa receipt " + ref + " is already recorded for another refund");
        }
        record P(String number, String loanBranch, String currency, String overpaymentGl) { }
        P p = jdbc.sql("""
                SELECT l.loan_number, l.branch_code, l.currency, v.gl_overpayment FROM lending.loan l
                  JOIN lending.loan_product_version v ON v.tenant_id = l.tenant_id AND v.version_id = l.product_version_id
                 WHERE l.loan_id = :loan
                """).param("loan", r.loan()).query((rs, i) -> new P(rs.getString(1), rs.getString(2), rs.getString(3), rs.getString(4)))
            .single();
        record B(String gl, String branch, String currency, boolean active) { }
        B b = jdbc.sql("SELECT gl_clearing, branch_code, currency, active FROM payments.mpesa_b2c_account WHERE short_code = :c")
            .param("c", shortCode == null ? "" : shortCode.strip())
            .query((rs, i) -> new B(rs.getString(1), rs.getString(2), rs.getString(3), rs.getBoolean(4))).optional()
            .orElseThrow(() -> new IllegalArgumentException("B2C short code " + shortCode + " not found"));
        if (!b.active() || !b.currency().equals(p.currency())) {
            throw new ConflictException("B2C account " + shortCode + " is not an active " + p.currency() + " account");
        }
        Currency ccy = Currency.getInstance(p.currency());
        Money amount = Money.of(r.amount().setScale(ccy.getDefaultFractionDigits(), RoundingMode.UNNECESSARY), ccy);
        LocalDate today = businessDates.current();
        String key = "loan:" + r.loan() + ":CREDIT_REFUND:" + refundId;
        UUID entryId = UUID.nameUUIDFromBytes((tenantId + "|" + key).getBytes(StandardCharsets.UTF_8));
        journal.post(new JournalEntry(entryId, tenantId, key, today, "LOAN", "refund:" + p.number(), null, null, List.of(
                JournalLine.debit(p.overpaymentGl(), amount, p.loanBranch()),
                JournalLine.credit(b.gl(), amount, b.branch()))), actor);
        jdbc.sql("""
                UPDATE lending.credit_refund SET status = 'PAID', mpesa_receipt = :r, short_code = :c, paid_by = :a, paid_on = :d,
                       entry_id = :e WHERE refund_id = :id
                """).param("r", ref).param("c", shortCode.strip()).param("a", actor).param("d", today).param("e", entryId)
            .param("id", refundId).update();
        return view(refundId);
    }

    /** Cancels an approved M-Pesa refund that was not paid; the credit becomes available again. */
    @Transactional
    public RefundView cancel(UUID tenantId, UUID refundId, String reason, String actor) {
        session.bind(tenantId);
        record R(String status, String method) { }
        R r = jdbc.sql("SELECT status, method FROM lending.credit_refund WHERE refund_id = :id FOR UPDATE").param("id", refundId)
            .query((rs, i) -> new R(rs.getString(1), rs.getString(2))).optional()
            .orElseThrow(() -> new NotFoundException("refund not found"));
        if (!"MPESA".equals(r.method()) || !"APPROVED".equals(r.status())) {
            throw new ConflictException("only an approved, unpaid M-Pesa refund can be cancelled; this one is " + r.method() + " " + r.status());
        }
        if (reason == null || reason.strip().length() < 3) {
            throw new IllegalArgumentException("give a reason for cancelling");
        }
        jdbc.sql("UPDATE lending.credit_refund SET status = 'CANCELLED', cancelled_by = :a, cancel_reason = :r WHERE refund_id = :id")
            .param("a", actor).param("r", reason.strip()).param("id", refundId).update();
        return view(refundId);
    }

    @Transactional(readOnly = true)
    public List<RefundView> list(UUID tenantId, String status, String loanNumber) {
        session.bind(tenantId);
        return jdbc.sql(VIEW + """
                 WHERE (CAST(:s AS text) IS NULL OR r.status = :s) AND (CAST(:n AS text) IS NULL OR l.loan_number = :n)
                 ORDER BY r.requested_at DESC LIMIT 200
                """).param("s", status).param("n", loanNumber).query((rs, i) -> row(rs)).list();
    }
}
