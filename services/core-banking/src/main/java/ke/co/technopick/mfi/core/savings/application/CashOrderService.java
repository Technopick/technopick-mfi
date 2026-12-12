package ke.co.technopick.mfi.core.savings.application;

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
 * Head-office cash orders (ADR-0072): banking a branch vault's excess (TO_BANK) and ordering cash for it (FROM_BANK).
 * Asked for by a branch manager or operations, approved by someone else, dispatched into cash in transit with a
 * reference, and received out of it by a person other than the dispatcher. The database checks every step (V65).
 */
@Service
public class CashOrderService {

    public enum CashOrderDirection { TO_BANK, FROM_BANK }

    public record CashOrderSettingsView(String cashInTransitAccount, String bankAccount, String updatedBy, OffsetDateTime updatedAt,
                                        boolean configured, String inTransit) { }

    public record CashOrderView(UUID orderId, String branchCode, String currency, String direction, String amount, String reason,
                                String status, String requestedBy, OffsetDateTime requestedAt, LocalDate businessDate, String decidedBy,
                                String decisionReason, String dispatchedBy, LocalDate dispatchDate, String dispatchReference,
                                UUID dispatchEntryId, String receivedBy, LocalDate receiveDate, String receiveReference,
                                UUID receiveEntryId, String cancelledBy, String cancelReason, String vaultCash, boolean replayed) { }

    private static final String VIEW = """
            SELECT o.*, savings.vault_cash(o.tenant_id, o.branch_code, o.currency) AS vault_cash FROM savings.cash_order o
            """;

    private final JdbcClient jdbc;
    private final TenantSession session;
    private final BusinessDates businessDates;
    private final JournalPosting journal;
    private final Outbox outbox;

    public CashOrderService(JdbcClient jdbc, TenantSession session, BusinessDates businessDates, JournalPosting journal, Outbox outbox) {
        this.jdbc = jdbc;
        this.session = session;
        this.businessDates = businessDates;
        this.journal = journal;
        this.outbox = outbox;
    }

    // ------------------------------------------------------------------ settings

    @Transactional(readOnly = true)
    public CashOrderSettingsView settings(UUID tenantId) {
        session.bind(tenantId);
        BigDecimal inTransit = jdbc.sql("SELECT COALESCE(sum(amount), 0) FROM savings.cash_order WHERE status = 'DISPATCHED'")
            .query(BigDecimal.class).single();
        return jdbc.sql("SELECT gl_cash_in_transit, gl_bank, updated_by, updated_at FROM savings.cash_order_settings")
            .query((rs, i) -> new CashOrderSettingsView(rs.getString(1), rs.getString(2), rs.getString(3),
                    rs.getObject(4, OffsetDateTime.class), true, m(inTransit)))
            .optional().orElse(new CashOrderSettingsView(null, null, null, null, false, m(inTransit)));
    }

    @Transactional
    public CashOrderSettingsView saveSettings(UUID tenantId, String cashInTransit, String bank, String actor) {
        session.bind(tenantId);
        if (cashInTransit == null || bank == null || cashInTransit.isBlank() || bank.isBlank()) {
            throw new IllegalArgumentException("name the cash-in-transit account and the bank account");
        }
        if (cashInTransit.strip().equals(bank.strip())) {
            throw new IllegalArgumentException("cash in transit and the bank must be different accounts");
        }
        int inTransit = jdbc.sql("SELECT count(*) FROM savings.cash_order WHERE status IN ('REQUESTED', 'APPROVED', 'DISPATCHED')")
            .query(Integer.class).single();
        CashOrderSettingsView now = settings(tenantId);
        if (inTransit > 0 && now.configured() && !now.cashInTransitAccount().equals(cashInTransit.strip())) {
            throw new ConflictException("finish or cancel the open cash orders before changing the cash-in-transit account");
        }
        jdbc.sql("""
                INSERT INTO savings.cash_order_settings (tenant_id, gl_cash_in_transit, gl_bank, updated_by)
                VALUES (tenancy.current_tenant(), :cit, :bank, :a)
                ON CONFLICT (tenant_id) DO UPDATE SET gl_cash_in_transit = EXCLUDED.gl_cash_in_transit, gl_bank = EXCLUDED.gl_bank,
                    updated_by = EXCLUDED.updated_by
                """).param("cit", cashInTransit.strip()).param("bank", bank.strip()).param("a", actor).update();
        return settings(tenantId);
    }

    // ------------------------------------------------------------------ orders

    @Transactional(readOnly = true)
    public List<CashOrderView> list(UUID tenantId, boolean openOnly) {
        session.bind(tenantId);
        return jdbc.sql(VIEW + (openOnly ? " WHERE o.status IN ('REQUESTED', 'APPROVED', 'DISPATCHED')" : "")
                + " ORDER BY o.requested_at DESC LIMIT 200")
            .query((rs, i) -> row(rs, false)).list();
    }

    @Transactional
    public CashOrderView request(UUID tenantId, String idempotencyKey, String branchCode, String currency, CashOrderDirection direction,
                                 String amount, String reason, String actor) {
        session.bind(tenantId);
        Optional<CashOrderView> replay = jdbc.sql(VIEW + " WHERE o.idempotency_key = :k").param("k", idempotencyKey)
            .query((rs, i) -> row(rs, true)).optional();
        if (replay.isPresent()) {
            return replay.get();
        }
        if (amount == null || !amount.matches("^\\d{1,13}(\\.\\d{1,2})?$") || new BigDecimal(amount).signum() <= 0) {
            throw new IllegalArgumentException("amount must be a positive amount with at most two decimals");
        }
        if (reason == null || reason.strip().length() < 10) {
            throw new IllegalArgumentException("give a reason of at least 10 characters");
        }
        String ccy = currency == null || currency.isBlank() ? "KES" : currency.strip();
        CashOrderSettingsView s = settings(tenantId);
        if (!s.configured()) {
            throw new ConflictException("finance must set the cash-in-transit and bank accounts before cash orders");
        }
        BigDecimal value = new BigDecimal(amount);
        BigDecimal vault = jdbc.sql("""
                SELECT savings.vault_cash(tenant_id, branch_code, currency) FROM savings.branch_cash_account
                 WHERE branch_code = :b AND currency = :c
                """).param("b", branchCode).param("c", ccy).query(BigDecimal.class).optional()
            .orElseThrow(() -> new NotFoundException("no " + ccy + " vault at branch " + branchCode));
        if (direction == CashOrderDirection.TO_BANK && value.compareTo(vault) > 0) {
            throw new ConflictException("the " + branchCode + " vault holds " + m(vault) + "; it cannot bank " + amount);
        }
        if (jdbc.sql("""
                SELECT count(*) FROM savings.cash_order WHERE branch_code = :b AND currency = :c AND direction = :d
                   AND status IN ('REQUESTED', 'APPROVED', 'DISPATCHED')
                """).param("b", branchCode).param("c", ccy).param("d", direction.name()).query(Integer.class).single() > 0) {
            throw new ConflictException("branch " + branchCode + " already has an open " + direction + " order");
        }
        UUID id = UUID.nameUUIDFromBytes((tenantId + "|cash-order|" + idempotencyKey).getBytes(StandardCharsets.UTF_8));
        jdbc.sql("""
                INSERT INTO savings.cash_order (tenant_id, order_id, idempotency_key, branch_code, currency, direction, amount, reason,
                    gl_cash_in_transit, gl_bank, requested_by, business_date)
                VALUES (tenancy.current_tenant(), :id, :k, :b, :c, :d, :a, :r, :cit, :bank, :by, :day)
                """).param("id", id).param("k", idempotencyKey).param("b", branchCode).param("c", ccy).param("d", direction.name())
            .param("a", value).param("r", reason.strip()).param("cit", s.cashInTransitAccount()).param("bank", s.bankAccount())
            .param("by", actor).param("day", businessDates.current()).update();
        event(tenantId, "CashOrderRequested", id, "requested");
        return view(id);
    }

    @Transactional
    public CashOrderView decide(UUID tenantId, UUID orderId, boolean approve, String reason, String actor) {
        session.bind(tenantId);
        CashOrderView o = lock(orderId);
        if (!"REQUESTED".equals(o.status())) {
            throw new ConflictException("this cash order is already " + o.status());
        }
        if (o.requestedBy().equals(actor)) {
            throw new AccessDeniedException("the person who asked for the cash order cannot decide it");
        }
        String why = reason == null || reason.isBlank() ? null : reason.strip();
        if (!approve && (why == null || why.length() < 3)) {
            throw new IllegalArgumentException("give a reason for rejecting");
        }
        jdbc.sql("UPDATE savings.cash_order SET status = :s, decided_by = :a, decision_reason = :r WHERE order_id = :id")
            .param("s", approve ? "APPROVED" : "REJECTED").param("a", actor).param("r", why).param("id", orderId).update();
        event(tenantId, approve ? "CashOrderApproved" : "CashOrderRejected", orderId, "decided");
        return view(orderId);
    }

    @Transactional
    public CashOrderView cancel(UUID tenantId, UUID orderId, String reason, String actor) {
        session.bind(tenantId);
        CashOrderView o = lock(orderId);
        if (!"REQUESTED".equals(o.status()) && !"APPROVED".equals(o.status())) {
            throw new ConflictException("only an order not yet dispatched can be cancelled; this one is " + o.status());
        }
        if (reason == null || reason.strip().length() < 3) {
            throw new IllegalArgumentException("give a reason for cancelling");
        }
        jdbc.sql("UPDATE savings.cash_order SET status = 'CANCELLED', cancelled_by = :a, cancel_reason = :r WHERE order_id = :id")
            .param("a", actor).param("r", reason.strip()).param("id", orderId).update();
        event(tenantId, "CashOrderCancelled", orderId, "cancelled");
        return view(orderId);
    }

    /** Cash leaves the vault (TO_BANK) or the bank (FROM_BANK) into cash in transit. */
    @Transactional
    public CashOrderView dispatch(UUID tenantId, UUID orderId, String reference, String actor) {
        session.bind(tenantId);
        CashOrderView o = lock(orderId);
        if (!"APPROVED".equals(o.status())) {
            throw new ConflictException("only an approved order is dispatched; this one is " + o.status());
        }
        String ref = reference(reference, "the cash-in-transit seal or bank withdrawal reference");
        String vaultGl = vaultGl(o);
        Money amount = money(o);
        if (CashOrderDirection.valueOf(o.direction()) == CashOrderDirection.TO_BANK && amount.amount().compareTo(new BigDecimal(o.vaultCash())) > 0) {
            throw new ConflictException("the " + o.branchCode() + " vault holds " + o.vaultCash() + "; it cannot send " + o.amount());
        }
        record Accounts(String cit, String bank) { }
        Accounts a = jdbc.sql("SELECT gl_cash_in_transit, gl_bank FROM savings.cash_order WHERE order_id = :id").param("id", orderId)
            .query((rs, i) -> new Accounts(rs.getString(1), rs.getString(2))).single();
        String from = CashOrderDirection.valueOf(o.direction()) == CashOrderDirection.TO_BANK ? vaultGl : a.bank();
        UUID entry = post(tenantId, o, "DISPATCH", a.cit(), from, amount, actor);
        jdbc.sql("""
                UPDATE savings.cash_order SET status = 'DISPATCHED', dispatched_by = :a, dispatch_date = :d, dispatch_reference = :r,
                       dispatch_entry_id = :e WHERE order_id = :id
                """).param("a", actor).param("d", businessDates.current()).param("r", ref).param("e", entry).param("id", orderId).update();
        event(tenantId, "CashOrderDispatched", orderId, "dispatched");
        return view(orderId);
    }

    /** Cash arrives at the bank (TO_BANK) or in the vault (FROM_BANK), recorded by someone other than the dispatcher. */
    @Transactional
    public CashOrderView receive(UUID tenantId, UUID orderId, String reference, String actor) {
        session.bind(tenantId);
        CashOrderView o = lock(orderId);
        if (!"DISPATCHED".equals(o.status())) {
            throw new ConflictException("only a dispatched order is received; this one is " + o.status());
        }
        if (actor.equals(o.dispatchedBy())) {
            throw new AccessDeniedException("the person who dispatched the cash cannot also confirm it arrived");
        }
        String ref = reference(reference, "the bank deposit slip or vault receipt reference");
        record Accounts(String cit, String bank) { }
        Accounts a = jdbc.sql("SELECT gl_cash_in_transit, gl_bank FROM savings.cash_order WHERE order_id = :id").param("id", orderId)
            .query((rs, i) -> new Accounts(rs.getString(1), rs.getString(2))).single();
        String to = CashOrderDirection.valueOf(o.direction()) == CashOrderDirection.TO_BANK ? a.bank() : vaultGl(o);
        UUID entry = post(tenantId, o, "RECEIVE", to, a.cit(), money(o), actor);
        jdbc.sql("""
                UPDATE savings.cash_order SET status = 'RECEIVED', received_by = :a, receive_date = :d, receive_reference = :r,
                       receive_entry_id = :e WHERE order_id = :id
                """).param("a", actor).param("d", businessDates.current()).param("r", ref).param("e", entry).param("id", orderId).update();
        event(tenantId, "CashOrderReceived", orderId, "received");
        return view(orderId);
    }

    // ------------------------------------------------------------------ helpers

    private UUID post(UUID tenantId, CashOrderView o, String step, String debit, String credit, Money amount, String actor) {
        String key = "cash-order:" + o.orderId() + ":" + step;
        UUID entryId = UUID.nameUUIDFromBytes((tenantId + "|" + key).getBytes(StandardCharsets.UTF_8));
        journal.post(new JournalEntry(entryId, tenantId, key, businessDates.current(), "CASH_ORDER", "cash-order:" + o.orderId(), null,
                null, List.of(JournalLine.debit(debit, amount, o.branchCode()), JournalLine.credit(credit, amount, o.branchCode()))), actor);
        return entryId;
    }

    private String vaultGl(CashOrderView o) {
        return jdbc.sql("SELECT gl_cash FROM savings.branch_cash_account WHERE branch_code = :b AND currency = :c")
            .param("b", o.branchCode()).param("c", o.currency()).query(String.class).single();
    }

    private static Money money(CashOrderView o) {
        Currency ccy = Currency.getInstance(o.currency());
        return Money.of(new BigDecimal(o.amount()).setScale(ccy.getDefaultFractionDigits(), RoundingMode.UNNECESSARY), ccy);
    }

    private static String reference(String reference, String what) {
        if (reference == null || reference.strip().length() < 3 || reference.strip().length() > 60) {
            throw new IllegalArgumentException("give " + what + " (3 to 60 characters)");
        }
        return reference.strip();
    }

    private void event(UUID tenantId, String type, UUID orderId, String step) {
        outbox.record(tenantId, type, "cash_order", orderId + ":" + step, "{\"orderId\":\"%s\"}".formatted(orderId),
                "cash-order:" + orderId);
    }

    private CashOrderView lock(UUID orderId) {
        jdbc.sql("SELECT order_id FROM savings.cash_order WHERE order_id = :id FOR UPDATE").param("id", orderId).query(UUID.class)
            .optional().orElseThrow(() -> new NotFoundException("cash order not found"));
        return view(orderId);
    }

    private CashOrderView view(UUID orderId) {
        return jdbc.sql(VIEW + " WHERE o.order_id = :id").param("id", orderId).query((rs, i) -> row(rs, false)).single();
    }

    private static CashOrderView row(java.sql.ResultSet rs, boolean replayed) throws java.sql.SQLException {
        return new CashOrderView(rs.getObject("order_id", UUID.class), rs.getString("branch_code"), rs.getString("currency"),
                rs.getString("direction"), m(rs.getBigDecimal("amount")), rs.getString("reason"), rs.getString("status"),
                rs.getString("requested_by"), rs.getObject("requested_at", OffsetDateTime.class), rs.getObject("business_date", LocalDate.class),
                rs.getString("decided_by"), rs.getString("decision_reason"), rs.getString("dispatched_by"),
                rs.getObject("dispatch_date", LocalDate.class), rs.getString("dispatch_reference"), rs.getObject("dispatch_entry_id", UUID.class),
                rs.getString("received_by"), rs.getObject("receive_date", LocalDate.class), rs.getString("receive_reference"),
                rs.getObject("receive_entry_id", UUID.class), rs.getString("cancelled_by"), rs.getString("cancel_reason"),
                m(rs.getBigDecimal("vault_cash")), replayed);
    }

    private static String m(BigDecimal v) {
        return v.setScale(2, RoundingMode.HALF_UP).toPlainString();
    }
}
