package ke.co.technopick.mfi.core.savings.application;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.util.Currency;
import java.util.HashSet;
import java.util.List;
import java.util.Set;
import java.util.UUID;
import ke.co.technopick.mfi.canonical.Money;
import ke.co.technopick.mfi.core.accounting.application.JournalPosting;
import ke.co.technopick.mfi.core.accounting.domain.JournalEntry;
import ke.co.technopick.mfi.core.accounting.domain.JournalLine;
import ke.co.technopick.mfi.core.common.ConflictException;
import ke.co.technopick.mfi.core.common.NotFoundException;
import ke.co.technopick.mfi.core.messaging.persistence.Outbox;
import ke.co.technopick.mfi.core.savings.application.TillService.CountLine;
import ke.co.technopick.mfi.core.tenancy.persistence.BusinessDates;
import ke.co.technopick.mfi.core.tenancy.persistence.TenantSession;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.security.access.AccessDeniedException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * Branch vault counts (ADR-0055). One person counts a vault note by note; a branch manager or supervisor who
 * did not count confirms it on the same business day, or rejects it to be counted again. A difference from
 * the ledger is posted only on confirmation, with a reason, to the branch's cash shortage or overage
 * account, and only while the vault still holds what it held when counted. The database checks all of it (V48).
 */
@Service
public class VaultCountService {

    public record VaultView(String branchCode, String currency, String cashHeld, UUID pendingCountId, LocalDate lastConfirmedDate,
                            String lastConfirmedBy, String lastVariance) { }

    public record VaultCountView(UUID countId, String branchCode, String currency, LocalDate businessDate, String countedAmount,
                                 String expectedAmount, String variance, String status, String countedBy, OffsetDateTime countedAt,
                                 String decidedBy, OffsetDateTime decidedAt, String decisionReason, UUID entryId, List<CountLine> lines,
                                 boolean replayed) { }

    private final JdbcClient jdbc;
    private final TenantSession session;
    private final BusinessDates businessDates;
    private final JournalPosting journal;
    private final Outbox outbox;

    public VaultCountService(JdbcClient jdbc, TenantSession session, BusinessDates businessDates, JournalPosting journal, Outbox outbox) {
        this.jdbc = jdbc;
        this.session = session;
        this.businessDates = businessDates;
        this.journal = journal;
        this.outbox = outbox;
    }

    /** Every branch vault: cash on the ledger, a count waiting, and the last confirmed count. */
    @Transactional(readOnly = true)
    public List<VaultView> vaults(UUID tenantId) {
        session.bind(tenantId);
        return jdbc.sql("""
                SELECT b.branch_code, b.currency, savings.vault_cash(b.tenant_id, b.branch_code, b.currency) AS cash,
                       (SELECT count_id FROM savings.vault_count p WHERE p.branch_code = b.branch_code AND p.currency = b.currency
                           AND p.status = 'PENDING') AS pending,
                       c.business_date, c.decided_by, c.variance
                  FROM savings.branch_cash_account b
                  LEFT JOIN LATERAL (SELECT business_date, decided_by, variance FROM savings.vault_count v
                                      WHERE v.branch_code = b.branch_code AND v.currency = b.currency AND v.status = 'CONFIRMED'
                                      ORDER BY v.decided_at DESC LIMIT 1) c ON true
                 ORDER BY b.branch_code, b.currency
                """)
            .query((rs, i) -> new VaultView(rs.getString(1), rs.getString(2), plain(rs.getBigDecimal(3)), rs.getObject(4, UUID.class),
                    rs.getObject(5, LocalDate.class), rs.getString(6), rs.getBigDecimal(7) == null ? null : plain(rs.getBigDecimal(7))))
            .list();
    }

    @Transactional(readOnly = true)
    public List<VaultCountView> counts(UUID tenantId, String branchCode) {
        session.bind(tenantId);
        return jdbc.sql("SELECT count_id FROM savings.vault_count WHERE (:b = '' OR branch_code = :b) ORDER BY counted_at DESC LIMIT 50")
            .param("b", branchCode == null ? "" : branchCode.strip()).query(UUID.class).list()
            .stream().map(id -> view(id, false)).toList();
    }

    @Transactional(readOnly = true)
    public VaultCountView count(UUID tenantId, UUID countId) {
        session.bind(tenantId);
        return view(countId, false);
    }

    /** Records a count note by note against what the ledger holds in the vault now. */
    @Transactional
    public VaultCountView record(UUID tenantId, String idempotencyKey, String branchCode, String currencyCode, List<CountLine> lines,
                                 String actor) {
        session.bind(tenantId);
        if (idempotencyKey == null || idempotencyKey.isBlank() || idempotencyKey.strip().length() > 80) {
            throw new IllegalArgumentException("idempotencyKey (up to 80 characters) is required");
        }
        UUID existing = jdbc.sql("SELECT count_id FROM savings.vault_count WHERE idempotency_key = :k").param("k", idempotencyKey.strip())
            .query(UUID.class).optional().orElse(null);
        if (existing != null) {
            return view(existing, true);
        }
        String branch = branchCode == null ? "" : branchCode.strip();
        String currency = currencyCode == null ? "" : currencyCode.strip().toUpperCase();
        if (!jdbc.sql("SELECT EXISTS (SELECT 1 FROM savings.branch_cash_account WHERE branch_code = :b AND currency = :c)")
            .param("b", branch).param("c", currency).query(Boolean.class).single()) {
            throw new NotFoundException("no " + currency + " vault at branch " + branch);
        }
        if (lines == null || lines.isEmpty()) {
            throw new IllegalArgumentException("count the vault note by note");
        }
        Set<BigDecimal> known = new HashSet<>(jdbc.sql("SELECT value FROM savings.denomination WHERE currency = :c AND active")
            .param("c", currency).query(BigDecimal.class).list().stream().map(BigDecimal::stripTrailingZeros).toList());
        Set<BigDecimal> seen = new HashSet<>();
        BigDecimal total = BigDecimal.ZERO;
        for (CountLine l : lines) {
            BigDecimal value;
            try {
                value = new BigDecimal(l.denomination().strip()).stripTrailingZeros();
            } catch (RuntimeException e) {
                throw new IllegalArgumentException("denomination '" + l.denomination() + "' is not a number");
            }
            if (!known.contains(value)) {
                throw new IllegalArgumentException(value.toPlainString() + " is not a " + currency + " note or coin in circulation");
            }
            if (!seen.add(value)) {
                throw new IllegalArgumentException(value.toPlainString() + " is listed twice");
            }
            if (l.quantity() < 0 || l.quantity() > 10_000_000) {
                throw new IllegalArgumentException("the number of " + value.toPlainString() + " must be 0 to 10,000,000");
            }
            total = total.add(value.multiply(BigDecimal.valueOf(l.quantity())));
        }
        if (jdbc.sql("SELECT EXISTS (SELECT 1 FROM savings.vault_count WHERE branch_code = :b AND currency = :c AND status = 'PENDING')")
            .param("b", branch).param("c", currency).query(Boolean.class).single()) {
            throw new ConflictException("a count of this vault is already waiting for confirmation");
        }
        int digits = Currency.getInstance(currency).getDefaultFractionDigits();
        BigDecimal expected = jdbc.sql("SELECT savings.vault_cash(tenancy.current_tenant(), :b, :c)").param("b", branch)
            .param("c", currency).query(BigDecimal.class).single().setScale(digits, RoundingMode.UNNECESSARY);
        UUID id = UUID.randomUUID();
        jdbc.sql("""
                INSERT INTO savings.vault_count (tenant_id, count_id, idempotency_key, branch_code, currency, business_date,
                                                 counted_amount, expected_amount, counted_by)
                VALUES (tenancy.current_tenant(), :id, :k, :b, :c, :d, :counted, :expected, :actor)
                """).param("id", id).param("k", idempotencyKey.strip()).param("b", branch).param("c", currency)
            .param("d", businessDates.current()).param("counted", total.setScale(digits, RoundingMode.UNNECESSARY))
            .param("expected", expected).param("actor", actor).update();
        for (CountLine l : lines) {
            jdbc.sql("INSERT INTO savings.vault_count_line (tenant_id, count_id, denomination, quantity) "
                    + "VALUES (tenancy.current_tenant(), :id, :d, :q)")
                .param("id", id).param("d", new BigDecimal(l.denomination().strip())).param("q", l.quantity()).update();
        }
        outbox.record(tenantId, "VaultCounted", "vault_count", id.toString(),
                "{\"countId\":\"%s\",\"branchCode\":\"%s\",\"variance\":\"%s\"}".formatted(id, branch, plain(total.subtract(expected))),
                "vault-count:" + id);
        return view(id, false);
    }

    /** A branch manager or supervisor who did not count confirms it (posting any difference) or rejects it. */
    @Transactional
    public VaultCountView decide(UUID tenantId, UUID countId, boolean confirm, String reason, String actor) {
        session.bind(tenantId);
        record Count(String status, String countedBy, String branch, String currency, LocalDate date, BigDecimal expected,
                     BigDecimal variance) { }
        Count c = jdbc.sql("""
                SELECT status, counted_by, branch_code, currency, business_date, expected_amount, variance
                  FROM savings.vault_count WHERE count_id = :id FOR UPDATE
                """).param("id", countId)
            .query((rs, i) -> new Count(rs.getString(1), rs.getString(2), rs.getString(3), rs.getString(4),
                    rs.getObject(5, LocalDate.class), rs.getBigDecimal(6), rs.getBigDecimal(7)))
            .optional().orElseThrow(() -> new NotFoundException("vault count not found"));
        if (!"PENDING".equals(c.status())) {
            throw new ConflictException("this vault count is already " + c.status());
        }
        if (c.countedBy().equals(actor)) {
            throw new AccessDeniedException("the person who counted the vault cannot confirm or reject the count");
        }
        String why = reason == null || reason.isBlank() ? null : reason.strip();
        if (why != null && why.length() > 300) {
            throw new IllegalArgumentException("reason is at most 300 characters");
        }
        boolean differs = c.variance().signum() != 0;
        if ((!confirm || differs) && (why == null || why.length() < 3)) {
            throw new IllegalArgumentException(confirm ? "confirming a difference needs a reason" : "a rejection needs a reason");
        }
        if (!confirm) {
            jdbc.sql("UPDATE savings.vault_count SET status = 'REJECTED', decided_by = :a, decided_at = clock_timestamp(), "
                    + "decision_reason = :w WHERE count_id = :id")
                .param("a", actor).param("w", why).param("id", countId).update();
            return view(countId, false);
        }
        if (!c.date().equals(businessDates.current())) {
            throw new ConflictException("the vault was counted on " + c.date() + ", an earlier business day; count it again");
        }
        BigDecimal now = jdbc.sql("SELECT savings.vault_cash(tenancy.current_tenant(), :b, :c)").param("b", c.branch())
            .param("c", c.currency()).query(BigDecimal.class).single();
        if (now.compareTo(c.expected()) != 0) {
            throw new ConflictException("cash moved in or out of the vault since the count (" + plain(c.expected()) + " then, "
                    + plain(now) + " now); count it again");
        }
        UUID entryId = UUID.randomUUID();
        // the count names its entry before the entry is posted (V48 VC4)
        jdbc.sql("UPDATE savings.vault_count SET status = 'CONFIRMED', decided_by = :a, decided_at = clock_timestamp(), "
                + "decision_reason = :w, entry_id = " + (differs ? "CAST(:e AS uuid)" : "NULL") + " WHERE count_id = :id")
            .param("a", actor).param("w", why).param("e", entryId.toString()).param("id", countId).update();
        if (differs) {
            record Accounts(String vault, String shortage, String overage) { }
            Accounts acc = jdbc.sql("SELECT gl_cash, gl_shortage, gl_overage FROM savings.branch_cash_account WHERE branch_code = :b "
                    + "AND currency = :c").param("b", c.branch()).param("c", c.currency())
                .query((rs, i) -> new Accounts(rs.getString(1), rs.getString(2), rs.getString(3))).single();
            Money amount = Money.of(c.variance().abs(), Currency.getInstance(c.currency()));
            List<JournalLine> lines = c.variance().signum() > 0
                ? List.of(JournalLine.debit(acc.vault(), amount, c.branch()), JournalLine.credit(acc.overage(), amount, c.branch()))
                : List.of(JournalLine.debit(acc.shortage(), amount, c.branch()), JournalLine.credit(acc.vault(), amount, c.branch()));
            journal.post(new JournalEntry(entryId, tenantId, "vault-count:" + countId, c.date(), "VAULT_COUNT", "vault-count:" + countId,
                    null, null, lines), actor);
        }
        outbox.record(tenantId, "VaultCountConfirmed", "vault_count", countId.toString(),
                "{\"countId\":\"%s\",\"branchCode\":\"%s\",\"variance\":\"%s\",\"confirmedBy\":\"%s\"}".formatted(countId, c.branch(),
                        plain(c.variance()), actor), "vault-count:" + countId + ":confirmed");
        return view(countId, false);
    }

    private VaultCountView view(UUID id, boolean replayed) {
        List<CountLine> lines = jdbc.sql("SELECT denomination, quantity FROM savings.vault_count_line WHERE count_id = :id "
                + "ORDER BY denomination DESC").param("id", id)
            .query((rs, i) -> new CountLine(face(rs.getBigDecimal(1)), rs.getInt(2))).list();
        return jdbc.sql("""
                SELECT branch_code, currency, business_date, counted_amount, expected_amount, variance, status, counted_by, counted_at,
                       decided_by, decided_at, decision_reason, entry_id
                  FROM savings.vault_count WHERE count_id = :id
                """).param("id", id)
            .query((rs, i) -> new VaultCountView(id, rs.getString(1), rs.getString(2), rs.getObject(3, LocalDate.class),
                    plain(rs.getBigDecimal(4)), plain(rs.getBigDecimal(5)), plain(rs.getBigDecimal(6)), rs.getString(7), rs.getString(8),
                    rs.getObject(9, OffsetDateTime.class), rs.getString(10), rs.getObject(11, OffsetDateTime.class), rs.getString(12),
                    rs.getObject(13, UUID.class), lines, replayed))
            .optional().orElseThrow(() -> new NotFoundException("vault count not found"));
    }

    private static String plain(BigDecimal v) {
        return v.setScale(2, RoundingMode.HALF_EVEN).toPlainString();
    }

    private static String face(BigDecimal value) {
        BigDecimal v = value.stripTrailingZeros();
        return (v.scale() < 0 ? v.setScale(0) : v).toPlainString();
    }
}
