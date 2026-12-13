package ke.co.technopick.mfi.core.savings.application;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.time.LocalDate;
import java.nio.charset.StandardCharsets;
import java.time.OffsetDateTime;
import java.util.ArrayList;
import java.util.Currency;
import java.util.List;
import java.util.Locale;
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
 * Since ADR-0075 a closure may also be paid by M-Pesa to the member's registered phone or by bank transfer: approval
 * moves the payout to the closure payouts payable account and finance or operations (not the person who asked) records
 * the payment later; a flat closure fee set by finance (0 by default) is charged, never more than the payout (V68).
 */
@Service
public class AccountClosureService {

    public enum Method { TRANSFER, CASH, MPESA, BANK }

    /** What closing the account would pay today, and what stops it. */
    public record ClosureQuote(String accountNumber, String customerNumber, String currency, String status, String balance,
                               String interestGross, String interestTax, String fee, String payout, List<String> blockers,
                               List<String> payoutAccounts, List<Method> payoutMethods, String msisdnMasked) { }

    /** Closure settings (ADR-0075): where M-Pesa and bank payouts wait and are paid from, and the closure fee. */
    public record ClosureSettingsView(String payoutsPayableAccount, String bankAccount, String fee, String feeIncomeAccount,
                                      String updatedBy, OffsetDateTime updatedAt, int payoutsAwaiting, String amountAwaiting,
                                      int maxPayoutDays, int payoutsOverdue) { }

    public record ClosureView(UUID closureId, String accountNumber, String customerNumber, String currency, String reason,
                              Method payoutMethod, String payoutAccountNumber, String tillCode, String status, String requestedBy,
                              OffsetDateTime requestedAt, String decidedBy, OffsetDateTime decidedAt, String decisionReason,
                              LocalDate businessDate, String balance, String interestGross, String interestTax, String fee,
                              String payout, UUID entryId, List<String> blockers, String msisdnMasked, String bankName,
                              String bankAccount, String bankAccountName, String payoutStatus, String paidReference,
                              String shortCode, String paidBy, LocalDate paidOn, Integer daysWaiting, boolean overdue,
                              boolean replayed) { }

    private record Figures(UUID accountId, String number, String customerNumber, UUID customerId, String status, String control,
                           String branch, String currency, BigDecimal balance, BigDecimal interest, BigDecimal tax, String payable,
                           String taxAccount, String msisdn) {
        BigDecimal gross() {
            return balance.add(interest).subtract(tax);
        }

        /** The fee charged: the fee set, never more than the account pays out (and nothing on an overdrawn account). */
        BigDecimal fee(BigDecimal feeSet) {
            return gross().signum() <= 0 ? BigDecimal.ZERO : feeSet.min(gross());
        }

        BigDecimal payout(BigDecimal feeSet) {
            return gross().subtract(fee(feeSet));
        }
    }

    private record Settings(String payable, String bank, BigDecimal fee, String feeIncome) {
        static final Settings NONE = new Settings(null, null, BigDecimal.ZERO, null);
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
        Settings st = currentSettings();
        List<Method> methods = new ArrayList<>(List.of(Method.TRANSFER, Method.CASH));
        if (st.payable() != null && f.msisdn() != null) {
            methods.add(Method.MPESA);
        }
        if (st.payable() != null && bankFor(f.branch()) != null) {
            methods.add(Method.BANK);
        }
        return new ClosureQuote(f.number(), f.customerNumber(), f.currency(), f.status(), plain(f.balance()), plain(f.interest()),
                plain(f.tax()), plain(f.fee(st.fee())), plain(f.payout(st.fee())), blockers(f), payoutAccounts(f), methods,
                mask(f.msisdn()));
    }

    @Transactional
    public ClosureView request(UUID tenantId, String idempotencyKey, String accountNumber, String reason, Method method,
                               String payoutAccountNumber, BankDetails bank, String actor) {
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
        Settings st = currentSettings();
        UUID payoutAccount = null;
        UUID sessionId = null;
        String masked = null;
        String payable = null;
        String bankGl = null;
        BankDetails details = null;
        if (method == Method.MPESA || method == Method.BANK) {
            if (st.payable() == null || (method == Method.BANK && bankFor(f.branch()) == null)) {
                throw new ConflictException("finance has not set up " + (method == Method.BANK ? "bank" : "M-Pesa")
                        + " payouts for closures (Account closures, settings)");
            }
            payable = st.payable();
        }
        if (method == Method.MPESA) {
            if (f.msisdn() == null) {
                throw new IllegalArgumentException("the member has no registered phone for M-Pesa");
            }
            masked = mask(f.msisdn());
        } else if (method == Method.BANK) {
            details = bank == null ? null : bank.cleaned();
            if (details == null || !details.valid()) {
                throw new IllegalArgumentException("give the bank, the account number (4 to 34 letters, digits or dashes) and the "
                        + "account name");
            }
            bankGl = bankFor(f.branch());
        } else if (method == Method.TRANSFER) {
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
                    payout_account_id, session_id, msisdn_masked, bank_name, bank_account, bank_account_name, gl_payouts_payable,
                    gl_bank, fee_set, gl_fee_income, requested_by)
                VALUES (tenancy.current_tenant(), :id, :k, :a, :r, :m, :p, :s, :msisdn, :bn, :ba, :ban, :payable, :bank, :fee,
                    :feeGl, :actor)
                """).param("id", id).param("k", idempotencyKey).param("a", f.accountId()).param("r", reason.strip())
            .param("m", method.name()).param("p", payoutAccount).param("s", sessionId).param("msisdn", masked)
            .param("bn", details == null ? null : details.bankName()).param("ba", details == null ? null : details.accountNumber())
            .param("ban", details == null ? null : details.accountName()).param("payable", payable).param("bank", bankGl)
            .param("fee", st.fee()).param("feeGl", st.fee().signum() > 0 ? st.feeIncome() : null).param("actor", actor).update();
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
        BigDecimal fee = f.fee(w.feeSet());
        BigDecimal payout = f.payout(w.feeSet());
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
        if (fee.signum() > 0) {
            lines.add(JournalLine.credit(w.feeIncome(), Money.of(fee, ccy), f.branch()));
        }
        if (payout.signum() > 0) {
            if (w.method() == Method.TRANSFER) {
                record Target(String control, String status) { }
                Target t = jdbc.sql("SELECT gl_control_account, status FROM savings.deposit_account WHERE account_id = :a FOR UPDATE")
                    .param("a", w.payoutAccount()).query((rs, i) -> new Target(rs.getString(1), rs.getString(2))).single();
                if (!"ACTIVE".equals(t.status())) {
                    throw new ConflictException("the receiving account is " + t.status() + "; cancel and ask again");
                }
                lines.add(JournalLine.onAccount(t.control(), Side.CREDIT, Money.of(payout, ccy), f.branch(), w.payoutAccount()));
            } else if (w.payable() != null) {
                lines.add(JournalLine.credit(w.payable(), Money.of(payout, ccy), f.branch()));
            } else {
                String status = jdbc.sql("SELECT status FROM savings.till_session WHERE session_id = :s").param("s", w.sessionId())
                    .query(String.class).single();
                if (!"OPEN".equals(status)) {
                    throw new ConflictException("the teller's till is no longer open; cancel and ask again");
                }
                String tillGl = tills.tillGlOfSession(w.sessionId());
                BigDecimal inTill = tills.tillCash(tillGl);
                if (inTill.compareTo(payout) < 0) {
                    throw new ConflictException("the teller's till holds only " + plain(inTill) + "; " + plain(payout) + " is needed");
                }
                lines.add(JournalLine.credit(tillGl, Money.of(payout, ccy), f.branch()));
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
                       business_date = :d, balance = :b, interest_gross = :i, interest_tax = :t, fee = :fee, payout = :p, entry_id = :e
                 WHERE closure_id = :id
                """).param("a", actor).param("d", today).param("b", f.balance()).param("i", f.interest()).param("t", f.tax())
            .param("fee", fee).param("p", payout).param("e", entryId).param("id", closureId).update();
        jdbc.sql("UPDATE savings.deposit_account SET status = 'CLOSED' WHERE account_id = :a").param("a", f.accountId()).update();
        outbox.record(tenantId, "SavingsAccountClosed", "deposit_account", f.accountId().toString(),
                "{\"accountNumber\":\"%s\",\"payout\":\"%s\",\"method\":\"%s\"}".formatted(f.number(), plain(payout), w.method()),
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
    public List<ClosureView> closures(UUID tenantId, String status, boolean awaitingPayment) {
        session.bind(tenantId);
        return jdbc.sql("""
                SELECT closure_id FROM savings.account_closure WHERE (CAST(:s AS text) IS NULL OR status = :s)
                   AND (NOT :w OR (status = 'APPROVED' AND gl_payouts_payable IS NOT NULL AND payout > 0 AND payment_entry_id IS NULL))
                 ORDER BY requested_at DESC LIMIT 200
                """).param("s", status).param("w", awaitingPayment).query(UUID.class).list().stream().map(id -> view(id, false)).toList();
    }

    /**
     * Records that an approved M-Pesa or bank payout was paid (ADR-0075): by finance or operations, not the person who
     * asked, on the business date, with the M-Pesa receipt and B2C short code or the bank reference. Moves the payout
     * from payouts payable to the B2C clearing or bank account.
     */
    @Transactional
    public ClosureView recordPayment(UUID tenantId, UUID closureId, String reference, String shortCode, String actor) {
        session.bind(tenantId);
        record R(String status, String method, String requestedBy, BigDecimal payout, String payable, String bank, UUID paid,
                 String number, String branch, String currency) { }
        R r = jdbc.sql("""
                SELECT c.status, c.payout_method, c.requested_by, c.payout, c.gl_payouts_payable, c.gl_bank, c.payment_entry_id,
                       a.account_number, a.branch_code, a.currency
                  FROM savings.account_closure c JOIN savings.deposit_account a ON a.tenant_id = c.tenant_id AND a.account_id = c.account_id
                 WHERE c.closure_id = :id FOR UPDATE OF c
                """).param("id", closureId)
            .query((rs, i) -> new R(rs.getString(1), rs.getString(2), rs.getString(3), rs.getBigDecimal(4), rs.getString(5),
                    rs.getString(6), rs.getObject(7, UUID.class), rs.getString(8), rs.getString(9), rs.getString(10)))
            .optional().orElseThrow(() -> new NotFoundException("account closure not found"));
        Method method = Method.valueOf(r.method());
        if (!"APPROVED".equals(r.status()) || (method != Method.MPESA && method != Method.BANK)) {
            throw new ConflictException("only an approved M-Pesa or bank payout waits for its payment; this closure is "
                    + r.method() + " " + r.status());
        }
        if (r.paid() != null) {
            throw new ConflictException("the payment of this closure is already recorded");
        }
        if (r.payout().signum() == 0) {
            throw new ConflictException("this closure paid out nothing, so there is no payment to record");
        }
        if (r.requestedBy().equals(actor)) {
            throw new AccessDeniedException("the person who asked for the closure cannot record its payment");
        }
        String ref = reference == null ? "" : reference.strip().toUpperCase(Locale.ROOT);
        Currency ccy = Currency.getInstance(r.currency());
        Money amount = Money.of(r.payout().setScale(ccy.getDefaultFractionDigits(), RoundingMode.UNNECESSARY), ccy);
        String target;
        String targetBranch;
        String code = null;
        if (method == Method.MPESA) {
            if (!ref.matches("^[A-Z0-9]{10}$")) {
                throw new IllegalArgumentException("the M-Pesa receipt is 10 letters and digits, like SKL1A2B3C4");
            }
            if (jdbc.sql("SELECT count(*) FROM savings.account_closure WHERE payout_method = 'MPESA' AND paid_reference = :r")
                    .param("r", ref).query(Integer.class).single() > 0) {
                throw new ConflictException("M-Pesa receipt " + ref + " is already recorded for another closure");
            }
            code = shortCode == null ? "" : shortCode.strip();
            record B(String gl, String branch, String currency, boolean active) { }
            String c = code;
            B b = jdbc.sql("SELECT gl_clearing, branch_code, currency, active FROM payments.mpesa_b2c_account WHERE short_code = :c")
                .param("c", c).query((rs, i) -> new B(rs.getString(1), rs.getString(2), rs.getString(3), rs.getBoolean(4))).optional()
                .orElseThrow(() -> new IllegalArgumentException("B2C short code " + c + " not found"));
            if (!b.active() || !b.currency().equals(r.currency())) {
                throw new ConflictException("B2C account " + c + " is not an active " + r.currency() + " account");
            }
            target = b.gl();
            targetBranch = b.branch();
        } else {
            if (ref.length() < 4 || ref.length() > 40) {
                throw new IllegalArgumentException("give the bank's transfer reference (4 to 40 characters)");
            }
            target = r.bank();
            targetBranch = r.branch();
        }
        LocalDate today = businessDates.current();
        String key = "closure:" + closureId + ":PAYOUT";
        UUID entryId = UUID.nameUUIDFromBytes((tenantId + "|" + key).getBytes(StandardCharsets.UTF_8));
        journal.post(new JournalEntry(entryId, tenantId, key, today, "CLOSURE_PAYOUT", "closure:" + r.number(), null, null, List.of(
                JournalLine.debit(r.payable(), amount, r.branch()),
                JournalLine.credit(target, amount, targetBranch))), actor);
        jdbc.sql("""
                UPDATE savings.account_closure SET paid_reference = :r, short_code = :c, paid_by = :a, paid_on = :d, payment_entry_id = :e
                 WHERE closure_id = :id
                """).param("r", ref).param("c", code).param("a", actor).param("d", today).param("e", entryId).param("id", closureId)
            .update();
        outbox.record(tenantId, "SavingsClosurePayoutPaid", "deposit_account", r.number(),
                "{\"accountNumber\":\"%s\",\"payout\":\"%s\",\"method\":\"%s\"}".formatted(r.number(), plain(r.payout()), method),
                "closure-payout:" + closureId);
        return view(closureId, false);
    }

    // ------------------------------------------------------------------ settings

    @Transactional(readOnly = true)
    public ClosureSettingsView settings(UUID tenantId) {
        session.bind(tenantId);
        record A(int count, BigDecimal amount, int overdue) { }
        A a = jdbc.sql("""
                SELECT count(*), COALESCE(sum(payout), 0),
                       (SELECT count(*) FROM savings.closure_payouts_overdue(tenancy.current_tenant()))
                  FROM savings.account_closure
                 WHERE status = 'APPROVED' AND gl_payouts_payable IS NOT NULL AND payout > 0 AND payment_entry_id IS NULL
                """).query((rs, i) -> new A(rs.getInt(1), rs.getBigDecimal(2), rs.getInt(3))).single();
        return jdbc.sql("""
                SELECT gl_payouts_payable, gl_bank, fee, gl_fee_income, updated_by, updated_at, max_payout_days FROM savings.closure_settings
                """).query((rs, i) -> new ClosureSettingsView(rs.getString(1), rs.getString(2), plain(rs.getBigDecimal(3)), rs.getString(4),
                    rs.getString(5), rs.getObject(6, OffsetDateTime.class), a.count(), plain(a.amount()), rs.getInt(7), a.overdue()))
            .optional().orElse(new ClosureSettingsView(null, null, "0.00", null, null, null, a.count(), plain(a.amount()), 5, a.overdue()));
    }

    @Transactional
    public ClosureSettingsView saveSettings(UUID tenantId, String payable, String bank, BigDecimal fee, String feeIncome,
                                            Integer maxPayoutDays, String actor) {
        session.bind(tenantId);
        int days = maxPayoutDays != null ? maxPayoutDays
            : jdbc.sql("SELECT max_payout_days FROM savings.closure_settings").query(Integer.class).optional().orElse(5);
        if (days < 1 || days > 60) {
            throw new IllegalArgumentException("a closure payout may wait 1 to 60 business days");
        }
        String p = blankToNull(payable);
        String b = blankToNull(bank);
        String fi = blankToNull(feeIncome);
        BigDecimal f = fee == null ? BigDecimal.ZERO : fee;
        if (f.signum() < 0 || f.compareTo(BigDecimal.valueOf(100_000)) > 0 || f.scale() > 2) {
            throw new IllegalArgumentException("the closure fee is 0 to 100,000 with at most two decimals");
        }
        if (b != null && p == null) {
            throw new IllegalArgumentException("bank payouts wait in the payouts payable account: name it too");
        }
        if (f.signum() > 0 && fi == null) {
            throw new IllegalArgumentException("name the income account the closure fee goes to");
        }
        String current = jdbc.sql("SELECT gl_payouts_payable FROM savings.closure_settings").query(String.class).optional().orElse(null);
        if (current != null && !current.equals(p) && jdbc.sql("""
                SELECT count(*) FROM savings.account_closure
                 WHERE gl_payouts_payable = :c AND (status = 'REQUESTED' OR (status = 'APPROVED' AND payout > 0 AND payment_entry_id IS NULL))
                """).param("c", current).query(Integer.class).single() > 0) {
            throw new ConflictException("finish the closures waiting in " + current + " before changing the payouts payable account");
        }
        jdbc.sql("""
                INSERT INTO savings.closure_settings (tenant_id, gl_payouts_payable, gl_bank, fee, gl_fee_income, max_payout_days, updated_by)
                VALUES (tenancy.current_tenant(), :p, :b, :f, :fi, :days, :a)
                ON CONFLICT (tenant_id) DO UPDATE SET gl_payouts_payable = EXCLUDED.gl_payouts_payable, gl_bank = EXCLUDED.gl_bank,
                    fee = EXCLUDED.fee, gl_fee_income = EXCLUDED.gl_fee_income, max_payout_days = EXCLUDED.max_payout_days,
                    updated_by = EXCLUDED.updated_by
                """).param("p", p).param("b", b).param("f", f).param("fi", f.signum() > 0 ? fi : null).param("days", days)
            .param("a", actor).update();
        return settings(tenantId);
    }

    /** A bank account to pay a closure into. */
    public record BankDetails(String bankName, String accountNumber, String accountName) {
        BankDetails cleaned() {
            return new BankDetails(strip(bankName), accountNumber == null ? null : accountNumber.replace(" ", ""), strip(accountName));
        }

        boolean valid() {
            return bankName != null && bankName.length() >= 2 && bankName.length() <= 60 && accountNumber != null
                    && accountNumber.matches("^[A-Za-z0-9-]{4,34}$") && accountName != null && accountName.length() >= 3
                    && accountName.length() <= 100;
        }

        private static String strip(String v) {
            return v == null ? null : v.strip();
        }
    }

    @Transactional(readOnly = true)
    public ClosureView closure(UUID tenantId, UUID closureId) {
        session.bind(tenantId);
        return view(closureId, false);
    }

    // ------------------------------------------------------------------ internals

    private record Waiting(String accountNumber, Method method, UUID payoutAccount, UUID sessionId, String requestedBy, BigDecimal feeSet,
                           String feeIncome, String payable) { }

    private Waiting lockWaiting(UUID closureId) {
        record Row(String number, String method, UUID payout, UUID sessionId, String requestedBy, String status, BigDecimal feeSet,
                   String feeIncome, String payable) { }
        Row r = jdbc.sql("""
                SELECT a.account_number, c.payout_method, c.payout_account_id, c.session_id, c.requested_by, c.status, c.fee_set,
                       c.gl_fee_income, c.gl_payouts_payable
                  FROM savings.account_closure c JOIN savings.deposit_account a ON a.tenant_id = c.tenant_id AND a.account_id = c.account_id
                 WHERE c.closure_id = :id FOR UPDATE OF c
                """).param("id", closureId)
            .query((rs, i) -> new Row(rs.getString(1), rs.getString(2), rs.getObject(3, UUID.class), rs.getObject(4, UUID.class),
                    rs.getString(5), rs.getString(6), rs.getBigDecimal(7), rs.getString(8), rs.getString(9)))
            .optional().orElseThrow(() -> new NotFoundException("account closure not found"));
        if (!"REQUESTED".equals(r.status())) {
            throw new ConflictException("the closure is already " + r.status());
        }
        return new Waiting(r.number(), Method.valueOf(r.method()), r.payout(), r.sessionId(), r.requestedBy(), r.feeSet(),
                r.feeIncome(), r.payable());
    }

    private Figures figures(String accountNumber, boolean lock) {
        return jdbc.sql("""
                SELECT a.account_id, a.account_number, a.customer_ref, a.customer_id, a.status, a.gl_control_account, a.branch_code,
                       a.currency, b.ledger_balance, membership.unposted_interest(a.tenant_id, a.account_id) AS interest,
                       savings.tax_rate_for(a.tenant_id, a.account_id,
                           (SELECT bd.current_date_ FROM tenancy.business_date bd WHERE bd.tenant_id = a.tenant_id)) AS withholding_tax_rate,
                       p.gl_interest_payable, p.gl_withholding_tax,
                       (SELECT c.msisdn FROM customer.customer c WHERE c.tenant_id = a.tenant_id AND c.customer_id = a.customer_id) AS msisdn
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
                        rs.getString("gl_interest_payable"), rs.getString("gl_withholding_tax"), rs.getString("msisdn"));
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
                       c.business_date, c.balance, c.interest_gross, c.interest_tax, c.fee, c.payout, c.entry_id, c.msisdn_masked,
                       c.bank_name, c.bank_account, c.bank_account_name,
                       CASE WHEN c.status <> 'APPROVED' OR c.gl_payouts_payable IS NULL OR c.payout = 0 THEN NULL
                            WHEN c.payment_entry_id IS NULL THEN 'AWAITING_PAYMENT' ELSE 'PAID' END,
                       c.paid_reference, c.short_code, c.paid_by, c.paid_on, c.fee_set,
                       CASE WHEN c.status = 'APPROVED' AND c.gl_payouts_payable IS NOT NULL AND c.payout > 0 AND c.payment_entry_id IS NULL
                            THEN (SELECT current_date_ FROM tenancy.business_date) - c.business_date END,
                       EXISTS (SELECT 1 FROM savings.closure_payouts_overdue(c.tenant_id) o WHERE o.closure_id = c.closure_id)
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
                    plainOrNull(rs.getBigDecimal(18)), plainOrNull(rs.getBigDecimal(19)), plainOrNull(rs.getBigDecimal(20)),
                    rs.getObject(21, UUID.class), List.of(), rs.getString(22), rs.getString(23), rs.getString(24), rs.getString(25),
                    rs.getString(26), rs.getString(27), rs.getString(28), rs.getString(29), rs.getObject(30, LocalDate.class),
                    rs.getObject(32, Integer.class), rs.getBoolean(33), replayed))
            .optional().orElseThrow(() -> new NotFoundException("account closure not found"));
        if (!"REQUESTED".equals(v.status())) {
            return v;
        }
        // a waiting closure shows what it would pay today (with the fee it was asked with) and what stops it
        Figures f = figures(v.accountNumber(), false);
        BigDecimal feeSet = jdbc.sql("SELECT fee_set FROM savings.account_closure WHERE closure_id = :id").param("id", id)
            .query(BigDecimal.class).single();
        return new ClosureView(v.closureId(), v.accountNumber(), v.customerNumber(), v.currency(), v.reason(), v.payoutMethod(),
                v.payoutAccountNumber(), v.tillCode(), v.status(), v.requestedBy(), v.requestedAt(), null, null, null, null,
                plain(f.balance()), plain(f.interest()), plain(f.tax()), plain(f.fee(feeSet)), plain(f.payout(feeSet)), null, blockers(f),
                v.msisdnMasked(), v.bankName(), v.bankAccount(), v.bankAccountName(), null, null, null, null, null, null, false, replayed);
    }

    private Settings currentSettings() {
        return jdbc.sql("SELECT gl_payouts_payable, gl_bank, fee, gl_fee_income FROM savings.closure_settings")
            .query((rs, i) -> new Settings(rs.getString(1), rs.getString(2), rs.getBigDecimal(3), rs.getString(4)))
            .optional().orElse(Settings.NONE);
    }

    /** The bank account bank payouts at a branch are paid from: the branch's own or the institution's (ADR-0078). */
    private String bankFor(String branch) {
        return jdbc.sql("SELECT savings.bank_account_for(tenancy.current_tenant(), :b, 'CLOSURE')").param("b", branch)
            .query(String.class).optional().orElse(null);
    }

    private static String mask(String msisdn) {
        return msisdn == null || msisdn.length() < 8 ? null
            : msisdn.substring(0, 4) + "*****" + msisdn.substring(msisdn.length() - 3);
    }

    private static String blankToNull(String v) {
        return v == null || v.isBlank() ? null : v.strip();
    }

    private static String plainOrNull(BigDecimal v) {
        return v == null ? null : plain(v);
    }

    private static String plain(BigDecimal v) {
        return v.setScale(2, RoundingMode.HALF_EVEN).toPlainString();
    }
}
