package ke.co.technopick.mfi.core.savings.application;

import java.math.BigDecimal;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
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
 * Savings interest rates that change from a date, tiered by balance, and withholding tax exemptions (ADR-0069).
 * Finance proposes a schedule for a product with a start after the business date; someone else approves or rejects
 * it; an approved schedule can be cancelled until it starts. From its date it replaces the product's flat rate:
 * the whole balance earns the rate of the highest tier it reaches. A member's tax exemption is requested by one
 * person and approved by another, and revoked from the business date. The database enforces all of it (V62).
 */
@Service
public class SavingsRateService {

    public static final int MAX_TIERS = 10;

    public record SavingsRateTier(String minBalance, String rate) { }

    public record SavingsRateScheduleView(UUID rateId, String productCode, LocalDate effectiveFrom, String reason, String status,
                                          List<SavingsRateTier> tiers, String requestedBy, OffsetDateTime requestedAt,
                                          String decidedBy, OffsetDateTime decidedAt, String decisionReason, String cancelledBy,
                                          String cancelReason, boolean inForce, String tierMethod) { }

    /** A product's flat rate (V18) and the rate schedules proposed for it. */
    public record SavingsProductRatesView(String productCode, String productName, String flatRate, String flatMinBalance,
                                          String withholdingTaxRate, boolean interestGlsSet,
                                          List<SavingsRateScheduleView> schedules) { }

    /** {@code accountNumber} is null when the exemption covers all the member's savings accounts (ADR-0085). */
    public record TaxExemptionView(UUID exemptionId, String customerNumber, String memberName, String accountNumber,
                                   String certificateRef,
                                   String reason, LocalDate validFrom, LocalDate validTo, String status, String requestedBy,
                                   OffsetDateTime requestedAt, String decidedBy, String decisionReason, String revokedBy,
                                   LocalDate revokedOn, String revokeReason, boolean exemptToday) { }

    private final JdbcClient jdbc;
    private final TenantSession session;
    private final BusinessDates businessDates;
    private final Outbox outbox;

    public SavingsRateService(JdbcClient jdbc, TenantSession session, BusinessDates businessDates, Outbox outbox) {
        this.jdbc = jdbc;
        this.session = session;
        this.businessDates = businessDates;
        this.outbox = outbox;
    }

    // ---------------------------------------------------------------- rate schedules

    @Transactional(readOnly = true)
    public List<SavingsProductRatesView> products(UUID tenantId) {
        session.bind(tenantId);
        LocalDate today = businessDates.current();
        record Product(String code, String name, BigDecimal rate, BigDecimal min, BigDecimal tax, boolean gls) { }
        List<Product> products = jdbc.sql("""
                SELECT product_code, name, interest_rate, interest_min_balance, withholding_tax_rate,
                       gl_interest_expense IS NOT NULL AND gl_interest_payable IS NOT NULL
                  FROM savings.deposit_product ORDER BY product_code
                """)
            .query((rs, i) -> new Product(rs.getString(1), rs.getString(2), rs.getBigDecimal(3), rs.getBigDecimal(4),
                    rs.getBigDecimal(5), rs.getBoolean(6)))
            .list();
        List<SavingsRateScheduleView> all = schedules(null, today);
        List<SavingsProductRatesView> out = new ArrayList<>();
        for (Product p : products) {
            out.add(new SavingsProductRatesView(p.code(), p.name(), plain(p.rate()), plain(p.min()), plain(p.tax()), p.gls(),
                    all.stream().filter(s -> s.productCode().equals(p.code())).toList()));
        }
        return out;
    }

    public SavingsRateScheduleView propose(UUID tenantId, String productCode, LocalDate effectiveFrom, String reason,
                                           List<SavingsRateTier> tiers, String actor) {
        return propose(tenantId, productCode, effectiveFrom, reason, tiers, null, actor);
    }

    /**
     * {@code tierMethod} WHOLE_BALANCE (default): the tier the balance reaches sets the rate for the whole balance;
     * BANDED: each slice of the balance earns its own tier's rate (ADR-0084).
     */
    @Transactional
    public SavingsRateScheduleView propose(UUID tenantId, String productCode, LocalDate effectiveFrom, String reason,
                                           List<SavingsRateTier> tiers, String tierMethod, String actor) {
        session.bind(tenantId);
        String method = tierMethod == null || tierMethod.isBlank() ? "WHOLE_BALANCE" : tierMethod.strip();
        if (!method.equals("WHOLE_BALANCE") && !method.equals("BANDED")) {
            throw new IllegalArgumentException("tierMethod is WHOLE_BALANCE or BANDED");
        }
        LocalDate today = businessDates.current();
        if (effectiveFrom == null || !effectiveFrom.isAfter(today)) {
            throw new IllegalArgumentException("a new rate takes effect after the business date " + today);
        }
        if (reason == null || reason.strip().length() < 10) {
            throw new IllegalArgumentException("give a reason of at least 10 characters (for example the board resolution)");
        }
        if (tiers == null || tiers.isEmpty() || tiers.size() > MAX_TIERS) {
            throw new IllegalArgumentException("a rate schedule has 1 to " + MAX_TIERS + " tiers");
        }
        List<BigDecimal[]> parsed = new ArrayList<>();
        BigDecimal previous = null;
        boolean anyRate = false;
        for (SavingsRateTier t : tiers) {
            BigDecimal min = decimal(t.minBalance(), 2, "minimum balance");
            BigDecimal rate = decimal(t.rate(), 6, "rate");
            if (rate.compareTo(BigDecimal.valueOf(100)) > 0) {
                throw new IllegalArgumentException("a rate is a percentage a year from 0 to 100");
            }
            if (previous != null && min.compareTo(previous) <= 0) {
                throw new IllegalArgumentException("tier minimum balances must increase");
            }
            previous = min;
            anyRate |= rate.signum() > 0;
            parsed.add(new BigDecimal[] {min, rate});
        }
        Boolean gls = jdbc.sql("""
                SELECT gl_interest_expense IS NOT NULL AND gl_interest_payable IS NOT NULL
                  FROM savings.deposit_product WHERE product_code = :p
                """).param("p", productCode).query(Boolean.class).optional()
            .orElseThrow(() -> new NotFoundException("savings product " + productCode + " not found"));
        if (anyRate && !gls) {
            throw new ConflictException("product " + productCode + " has no interest expense and payable accounts; set them first");
        }
        Integer pending = jdbc.sql("SELECT count(*) FROM savings.product_rate WHERE product_code = :p AND status = 'PENDING'")
            .param("p", productCode).query(Integer.class).single();
        if (pending > 0) {
            throw new ConflictException("a rate change for " + productCode + " is already waiting for a decision");
        }
        Integer sameDay = jdbc.sql("""
                SELECT count(*) FROM savings.product_rate WHERE product_code = :p AND status = 'APPROVED' AND effective_from = :d
                """).param("p", productCode).param("d", effectiveFrom).query(Integer.class).single();
        if (sameDay > 0) {
            throw new ConflictException("an approved rate already starts on " + effectiveFrom + "; cancel it first");
        }
        UUID id = UUID.randomUUID();
        jdbc.sql("""
                INSERT INTO savings.product_rate (tenant_id, rate_id, product_code, effective_from, reason, requested_by, tier_method)
                VALUES (tenancy.current_tenant(), :id, :p, :d, :r, :a, :m)
                """).param("id", id).param("p", productCode).param("d", effectiveFrom).param("r", reason.strip())
            .param("a", actor).param("m", method).update();
        for (BigDecimal[] t : parsed) {
            jdbc.sql("""
                    INSERT INTO savings.product_rate_tier (tenant_id, rate_id, min_balance, rate)
                    VALUES (tenancy.current_tenant(), :id, :m, :r)
                    """).param("id", id).param("m", t[0]).param("r", t[1]).update();
        }
        outbox.record(tenantId, "SavingsRateProposed", "savings_rate", id.toString(),
                "{\"rateId\":\"%s\",\"productCode\":\"%s\",\"effectiveFrom\":\"%s\",\"tiers\":%d,\"tierMethod\":\"%s\"}"
                    .formatted(id, productCode, effectiveFrom, parsed.size(), method), "savings-rate:" + id);
        return schedule(id, today);
    }

    @Transactional
    public SavingsRateScheduleView decide(UUID tenantId, UUID rateId, boolean approve, String reason, String actor) {
        session.bind(tenantId);
        LocalDate today = businessDates.current();
        SavingsRateScheduleView s = lockSchedule(rateId, today);
        if (!s.status().equals("PENDING")) {
            throw new ConflictException("this rate change is already " + s.status());
        }
        if (s.requestedBy().equals(actor)) {
            throw new AccessDeniedException("the person who proposed a rate change cannot decide it");
        }
        if (approve && !s.effectiveFrom().isAfter(today)) {
            throw new ConflictException(s.effectiveFrom() + " has passed; reject this proposal and propose a later date");
        }
        if (!approve && (reason == null || reason.strip().length() < 3)) {
            throw new IllegalArgumentException("give a reason for rejecting");
        }
        if (approve) {
            Integer sameDay = jdbc.sql("""
                    SELECT count(*) FROM savings.product_rate
                     WHERE product_code = :p AND status = 'APPROVED' AND effective_from = :d
                    """).param("p", s.productCode()).param("d", s.effectiveFrom()).query(Integer.class).single();
            if (sameDay > 0) {
                throw new ConflictException("an approved rate already starts on " + s.effectiveFrom() + "; cancel it first");
            }
        }
        jdbc.sql("UPDATE savings.product_rate SET status = :st, decided_by = :a, decision_reason = :r WHERE rate_id = :id")
            .param("st", approve ? "APPROVED" : "REJECTED").param("a", actor)
            .param("r", reason == null || reason.isBlank() ? null : reason.strip()).param("id", rateId).update();
        outbox.record(tenantId, approve ? "SavingsRateApproved" : "SavingsRateRejected", "savings_rate", rateId.toString(),
                "{\"rateId\":\"%s\",\"productCode\":\"%s\",\"effectiveFrom\":\"%s\"}"
                    .formatted(rateId, s.productCode(), s.effectiveFrom()), "savings-rate:" + rateId);
        return schedule(rateId, today);
    }

    @Transactional
    public SavingsRateScheduleView cancel(UUID tenantId, UUID rateId, String reason, String actor) {
        session.bind(tenantId);
        LocalDate today = businessDates.current();
        SavingsRateScheduleView s = lockSchedule(rateId, today);
        if (!s.status().equals("APPROVED")) {
            throw new ConflictException("only an approved rate change can be cancelled; this one is " + s.status());
        }
        if (!s.effectiveFrom().isAfter(today)) {
            throw new ConflictException("the rate took effect on " + s.effectiveFrom() + "; propose a new one instead");
        }
        if (reason == null || reason.strip().length() < 3) {
            throw new IllegalArgumentException("give a reason for cancelling");
        }
        jdbc.sql("UPDATE savings.product_rate SET status = 'CANCELLED', cancelled_by = :a, cancel_reason = :r WHERE rate_id = :id")
            .param("a", actor).param("r", reason.strip()).param("id", rateId).update();
        outbox.record(tenantId, "SavingsRateCancelled", "savings_rate", rateId.toString(),
                "{\"rateId\":\"%s\",\"productCode\":\"%s\",\"effectiveFrom\":\"%s\"}"
                    .formatted(rateId, s.productCode(), s.effectiveFrom()), "savings-rate:" + rateId);
        return schedule(rateId, today);
    }

    private SavingsRateScheduleView lockSchedule(UUID rateId, LocalDate today) {
        jdbc.sql("SELECT rate_id FROM savings.product_rate WHERE rate_id = :id FOR UPDATE").param("id", rateId)
            .query(UUID.class).optional().orElseThrow(() -> new NotFoundException("rate change not found"));
        return schedule(rateId, today);
    }

    private SavingsRateScheduleView schedule(UUID rateId, LocalDate today) {
        return schedules(rateId, today).stream().findFirst().orElseThrow(() -> new NotFoundException("rate change not found"));
    }

    private List<SavingsRateScheduleView> schedules(UUID onlyId, LocalDate today) {
        record Tier(UUID rateId, BigDecimal min, BigDecimal rate) { }
        List<Tier> tiers = jdbc.sql("""
                SELECT rate_id, min_balance, rate FROM savings.product_rate_tier
                 WHERE (CAST(:id AS uuid) IS NULL OR rate_id = :id) ORDER BY rate_id, min_balance
                """).param("id", onlyId)
            .query((rs, i) -> new Tier(rs.getObject(1, UUID.class), rs.getBigDecimal(2), rs.getBigDecimal(3))).list();
        return jdbc.sql("""
                SELECT r.*, r.rate_id = (SELECT x.rate_id FROM savings.product_rate x
                                          WHERE x.product_code = r.product_code AND x.status = 'APPROVED' AND x.effective_from <= :today
                                          ORDER BY x.effective_from DESC LIMIT 1) AS in_force
                  FROM savings.product_rate r
                 WHERE (CAST(:id AS uuid) IS NULL OR r.rate_id = :id)
                 ORDER BY r.product_code, r.effective_from DESC, r.requested_at DESC
                """).param("id", onlyId).param("today", today)
            .query((rs, i) -> {
                UUID id = rs.getObject("rate_id", UUID.class);
                return new SavingsRateScheduleView(id, rs.getString("product_code"), rs.getObject("effective_from", LocalDate.class),
                        rs.getString("reason"), rs.getString("status"),
                        tiers.stream().filter(t -> t.rateId().equals(id))
                            .map(t -> new SavingsRateTier(plain(t.min()), plain(t.rate()))).toList(),
                        rs.getString("requested_by"), rs.getObject("requested_at", OffsetDateTime.class), rs.getString("decided_by"),
                        rs.getObject("decided_at", OffsetDateTime.class), rs.getString("decision_reason"),
                        rs.getString("cancelled_by"), rs.getString("cancel_reason"), rs.getBoolean("in_force"),
                        rs.getString("tier_method"));
            })
            .list();
    }

    // ---------------------------------------------------------------- tax exemptions

    @Transactional(readOnly = true)
    public List<TaxExemptionView> exemptions(UUID tenantId) {
        session.bind(tenantId);
        return exemptionsWhere(null, businessDates.current());
    }

    @Transactional
    public TaxExemptionView requestExemption(UUID tenantId, String customerNumber, String certificateRef, String reason,
                                             LocalDate validFrom, LocalDate validTo, String accountNumber, String actor) {
        session.bind(tenantId);
        LocalDate today = businessDates.current();
        if (certificateRef == null || certificateRef.strip().length() < 3) {
            throw new IllegalArgumentException("give the exemption certificate reference");
        }
        if (reason == null || reason.strip().length() < 10) {
            throw new IllegalArgumentException("give a reason of at least 10 characters");
        }
        if (validFrom == null) {
            throw new IllegalArgumentException("give the date the exemption starts");
        }
        if (validTo != null && validTo.isBefore(validFrom)) {
            throw new IllegalArgumentException("the exemption cannot end before it starts");
        }
        UUID customerId = jdbc.sql("SELECT customer_id FROM customer.customer WHERE customer_number = :n")
            .param("n", customerNumber).query(UUID.class).optional()
            .orElseThrow(() -> new NotFoundException("member " + customerNumber + " not found"));
        UUID accountId = null;
        if (accountNumber != null && !accountNumber.isBlank()) {
            record Acct(UUID id, UUID customerId, String status) { }
            Acct a = jdbc.sql("SELECT account_id, customer_id, status FROM savings.deposit_account WHERE account_number = :n")
                .param("n", accountNumber.strip())
                .query((rs, i) -> new Acct(rs.getObject(1, UUID.class), rs.getObject(2, UUID.class), rs.getString(3))).optional()
                .orElseThrow(() -> new NotFoundException("account " + accountNumber.strip() + " not found"));
            if (!customerId.equals(a.customerId())) {
                throw new IllegalArgumentException("account " + accountNumber.strip() + " is not member " + customerNumber + "'s");
            }
            if (a.status().equals("CLOSED")) {
                throw new IllegalArgumentException("account " + accountNumber.strip() + " is closed");
            }
            accountId = a.id();
        }
        // One open exemption per account; a member-wide one excludes account ones (V78 enforces the same).
        Integer open = jdbc.sql("""
                SELECT count(*) FROM savings.tax_exemption
                 WHERE customer_id = :c AND status IN ('PENDING', 'ACTIVE')
                   AND (CAST(:acct AS uuid) IS NULL OR account_id IS NULL OR account_id = :acct)
                """).param("c", customerId).param("acct", accountId).query(Integer.class).single();
        if (open > 0) {
            throw new ConflictException(accountId == null
                    ? "member " + customerNumber + " already has an exemption pending or active"
                    : "account " + accountNumber.strip() + " is already covered by an exemption pending or active");
        }
        UUID id = UUID.randomUUID();
        jdbc.sql("""
                INSERT INTO savings.tax_exemption (tenant_id, exemption_id, customer_id, account_id, certificate_ref, reason,
                    valid_from, valid_to, requested_by)
                VALUES (tenancy.current_tenant(), :id, :c, :acct, :ref, :r, :f, :t, :a)
                """).param("id", id).param("c", customerId).param("acct", accountId).param("ref", certificateRef.strip())
            .param("r", reason.strip()).param("f", validFrom).param("t", validTo).param("a", actor).update();
        outbox.record(tenantId, "TaxExemptionRequested", "tax_exemption", id.toString(),
                "{\"exemptionId\":\"%s\",\"customerNumber\":\"%s\"}".formatted(id, customerNumber), "tax-exemption:" + id);
        return exemption(id, today);
    }

    @Transactional
    public TaxExemptionView decideExemption(UUID tenantId, UUID exemptionId, boolean approve, String reason, String actor) {
        session.bind(tenantId);
        LocalDate today = businessDates.current();
        TaxExemptionView x = lockExemption(exemptionId, today);
        if (!x.status().equals("PENDING")) {
            throw new ConflictException("this exemption is already " + x.status());
        }
        if (x.requestedBy().equals(actor)) {
            throw new AccessDeniedException("the person who requested an exemption cannot decide it");
        }
        if (!approve && (reason == null || reason.strip().length() < 3)) {
            throw new IllegalArgumentException("give a reason for rejecting");
        }
        jdbc.sql("UPDATE savings.tax_exemption SET status = :st, decided_by = :a, decision_reason = :r WHERE exemption_id = :id")
            .param("st", approve ? "ACTIVE" : "REJECTED").param("a", actor)
            .param("r", reason == null || reason.isBlank() ? null : reason.strip()).param("id", exemptionId).update();
        outbox.record(tenantId, approve ? "TaxExemptionApproved" : "TaxExemptionRejected", "tax_exemption", exemptionId.toString(),
                "{\"exemptionId\":\"%s\",\"customerNumber\":\"%s\"}".formatted(exemptionId, x.customerNumber()),
                "tax-exemption:" + exemptionId);
        return exemption(exemptionId, today);
    }

    @Transactional
    public TaxExemptionView revokeExemption(UUID tenantId, UUID exemptionId, String reason, String actor) {
        session.bind(tenantId);
        LocalDate today = businessDates.current();
        TaxExemptionView x = lockExemption(exemptionId, today);
        if (!x.status().equals("ACTIVE")) {
            throw new ConflictException("only an active exemption can be revoked; this one is " + x.status());
        }
        if (reason == null || reason.strip().length() < 3) {
            throw new IllegalArgumentException("give a reason for revoking");
        }
        jdbc.sql("""
                UPDATE savings.tax_exemption SET status = 'REVOKED', revoked_by = :a, revoked_on = :d, revoke_reason = :r
                 WHERE exemption_id = :id
                """).param("a", actor).param("d", today).param("r", reason.strip()).param("id", exemptionId).update();
        outbox.record(tenantId, "TaxExemptionRevoked", "tax_exemption", exemptionId.toString(),
                "{\"exemptionId\":\"%s\",\"customerNumber\":\"%s\",\"revokedOn\":\"%s\"}"
                    .formatted(exemptionId, x.customerNumber(), today), "tax-exemption:" + exemptionId);
        return exemption(exemptionId, today);
    }

    private TaxExemptionView lockExemption(UUID id, LocalDate today) {
        jdbc.sql("SELECT exemption_id FROM savings.tax_exemption WHERE exemption_id = :id FOR UPDATE").param("id", id)
            .query(UUID.class).optional().orElseThrow(() -> new NotFoundException("exemption not found"));
        return exemption(id, today);
    }

    private TaxExemptionView exemption(UUID id, LocalDate today) {
        return exemptionsWhere(id, today).stream().findFirst().orElseThrow(() -> new NotFoundException("exemption not found"));
    }

    private List<TaxExemptionView> exemptionsWhere(UUID onlyId, LocalDate today) {
        return jdbc.sql("""
                SELECT x.*, c.customer_number, concat_ws(' ', c.first_name, c.middle_name, c.last_name) AS member_name,
                       (SELECT a.account_number FROM savings.deposit_account a
                         WHERE a.tenant_id = x.tenant_id AND a.account_id = x.account_id) AS account_number,
                       (x.status = 'ACTIVE' OR (x.status = 'REVOKED' AND :today < x.revoked_on))
                         AND :today >= x.valid_from AND (x.valid_to IS NULL OR :today <= x.valid_to) AS exempt_today
                  FROM savings.tax_exemption x
                  JOIN customer.customer c ON c.tenant_id = x.tenant_id AND c.customer_id = x.customer_id
                 WHERE (CAST(:id AS uuid) IS NULL OR x.exemption_id = :id)
                 ORDER BY x.requested_at DESC
                """).param("id", onlyId).param("today", today)
            .query((rs, i) -> new TaxExemptionView(rs.getObject("exemption_id", UUID.class), rs.getString("customer_number"),
                    rs.getString("member_name"), rs.getString("account_number"), rs.getString("certificate_ref"), rs.getString("reason"),
                    rs.getObject("valid_from", LocalDate.class), rs.getObject("valid_to", LocalDate.class), rs.getString("status"),
                    rs.getString("requested_by"), rs.getObject("requested_at", OffsetDateTime.class), rs.getString("decided_by"),
                    rs.getString("decision_reason"), rs.getString("revoked_by"), rs.getObject("revoked_on", LocalDate.class),
                    rs.getString("revoke_reason"), rs.getBoolean("exempt_today")))
            .list();
    }

    // ---------------------------------------------------------------- helpers

    private static BigDecimal decimal(String text, int scale, String what) {
        if (text == null || !text.matches("^\\d{1,15}(\\.\\d{1," + scale + "})?$")) {
            throw new IllegalArgumentException(what + " must be a number with at most " + scale + " decimals");
        }
        return new BigDecimal(text);
    }

    private static String plain(BigDecimal v) {
        return v == null ? null : v.stripTrailingZeros().toPlainString();
    }
}
