package ke.co.technopick.mfi.core.regulatory.application;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import ke.co.technopick.mfi.core.common.NotFoundException;
import ke.co.technopick.mfi.core.tenancy.persistence.TenantSession;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * Form 3, statement of deposit return (LN 95/2010 Reg 24; ADR-0063): every member deposit at a closed day, with its
 * accrued interest, in five size bands and three kinds (non-withdrawable, savings, term). A band includes its lower
 * bound: 50,000.00 is in "50,000 to 100,000". Accounts at zero or overdrawn are not counted; overdrawn ones are listed.
 */
@Service
public class DepositReturnService {

    public enum DepositType { NON_WITHDRAWABLE, SAVINGS, TERM }

    /** Lower bounds of the bands (the last is open-ended), as printed on the form. */
    private static final BigDecimal[] BOUNDS = {BigDecimal.ZERO, new BigDecimal("50000"), new BigDecimal("100000"),
        new BigDecimal("300000"), new BigDecimal("1000000")};
    private static final String[] BAND_LABELS = {"Less than 50,000", "50,000 to 100,000", "100,000 to 300,000",
        "300,000 to 1,000,000", "Over 1,000,000"};

    public record DepositRow(int band, String range, String depositType, int accounts, String amount, String amountThousands) { }

    public record DepositTypeTotal(String depositType, int accounts, String amount, String amountThousands) { }

    public record OverdrawnAccount(String accountNumber, String productCode, String balance) { }

    public record DepositReturn(LocalDate asOf, String currency, List<DepositRow> rows, List<DepositTypeTotal> totals, int totalAccounts,
                                String totalAmount, String totalAmountThousands, String accruedInterestIncluded,
                                List<OverdrawnAccount> overdrawn, List<String> notes) { }

    public record DepositProductType(String productCode, String name, String depositType, String setBy, OffsetDateTime setAt) { }

    private record Holding(DepositType type, BigDecimal amount, BigDecimal interest) { }

    private final JdbcClient jdbc;
    private final TenantSession session;

    public DepositReturnService(JdbcClient jdbc, TenantSession session) {
        this.jdbc = jdbc;
        this.session = session;
    }

    @Transactional(readOnly = true)
    public DepositReturn depositReturn(UUID tenantId, LocalDate asOf) {
        session.bind(tenantId);
        return compute(requireClosed(asOf));
    }

    /** For the submission register: the same figures, inside the caller's transaction. */
    DepositReturn compute(LocalDate d) {
        String currency = jdbc.sql("SELECT base_currency FROM tenancy.tenant").query(String.class).single();
        List<Holding> holdings = new ArrayList<>();
        List<OverdrawnAccount> overdrawn = new ArrayList<>();
        // Savings and non-withdrawable deposits: the account's ledger balance plus interest accrued and not yet credited.
        jdbc.sql("""
                WITH bal AS (
                    SELECT a.account_id, a.account_number, a.product_code, a.status, p.sasra_deposit_type AS t,
                           COALESCE(sum(CASE WHEN l.side = 'C' THEN l.amount ELSE -l.amount END)
                                    FILTER (WHERE e.business_date <= :d), 0) AS balance
                      FROM savings.deposit_account a
                      JOIN savings.deposit_product p ON p.tenant_id = a.tenant_id AND p.product_code = a.product_code
                      LEFT JOIN ledger.journal_line l ON l.tenant_id = a.tenant_id AND l.subledger_account_id = a.account_id
                      LEFT JOIN ledger.journal_entry e ON e.tenant_id = l.tenant_id AND e.entry_id = l.entry_id
                     WHERE a.opened_on <= :d AND a.currency = :c
                     GROUP BY a.account_id, a.account_number, a.product_code, a.status, p.sasra_deposit_type),
                acc AS (SELECT account_id, sum(posted) AS accrued FROM savings.interest_accrual WHERE business_date <= :d GROUP BY 1),
                cre AS (SELECT account_id, sum(gross) AS credited FROM savings.interest_posting WHERE period_end <= :d GROUP BY 1)
                SELECT b.account_number, b.product_code, b.t, b.balance,
                       GREATEST(COALESCE(acc.accrued, 0) - COALESCE(cre.credited, 0), 0) AS interest, b.status
                  FROM bal b LEFT JOIN acc ON acc.account_id = b.account_id LEFT JOIN cre ON cre.account_id = b.account_id
                """).param("d", d).param("c", currency)
            .query((rs, i) -> {
                BigDecimal balance = rs.getBigDecimal(4);
                BigDecimal interest = rs.getBigDecimal(5);
                if (balance.signum() < 0) {
                    overdrawn.add(new OverdrawnAccount(rs.getString(1), rs.getString(2), m(balance)));
                } else if (!("CLOSED".equals(rs.getString(6)) && balance.signum() == 0) && balance.add(interest).signum() > 0) {
                    holdings.add(new Holding(DepositType.valueOf(rs.getString(3)), balance.add(interest), interest));
                }
                return null;
            }).list();
        // Term deposits: principal of deposits running on d, plus interest accrued to d.
        jdbc.sql("""
                SELECT d.principal, COALESCE((SELECT x.cumulative FROM termdep.accrual x
                                               WHERE x.tenant_id = d.tenant_id AND x.deposit_id = d.deposit_id AND x.business_date <= :d
                                               ORDER BY x.business_date DESC LIMIT 1), 0)
                  FROM termdep.deposit d
                 WHERE d.start_date <= :d AND d.currency = :c
                   AND NOT EXISTS (SELECT 1 FROM termdep.closure c WHERE c.tenant_id = d.tenant_id AND c.deposit_id = d.deposit_id
                                                                    AND c.business_date <= :d)
                """).param("d", d).param("c", currency)
            .query((rs, i) -> holdings.add(new Holding(DepositType.TERM, rs.getBigDecimal(1).add(rs.getBigDecimal(2)), rs.getBigDecimal(2))))
            .list();

        int[][] count = new int[BOUNDS.length][DepositType.values().length];
        BigDecimal[][] amount = new BigDecimal[BOUNDS.length][DepositType.values().length];
        for (BigDecimal[] row : amount) {
            java.util.Arrays.fill(row, BigDecimal.ZERO);
        }
        BigDecimal interest = BigDecimal.ZERO;
        for (Holding h : holdings) {
            int b = band(h.amount());
            count[b][h.type().ordinal()]++;
            amount[b][h.type().ordinal()] = amount[b][h.type().ordinal()].add(h.amount());
            interest = interest.add(h.interest());
        }
        List<DepositRow> rows = new ArrayList<>();
        int totalAccounts = 0;
        BigDecimal total = BigDecimal.ZERO;
        int[] typeCount = new int[DepositType.values().length];
        BigDecimal[] typeAmount = {BigDecimal.ZERO, BigDecimal.ZERO, BigDecimal.ZERO};
        for (int b = 0; b < BOUNDS.length; b++) {
            for (DepositType t : DepositType.values()) {
                BigDecimal a = amount[b][t.ordinal()];
                rows.add(new DepositRow(b + 1, BAND_LABELS[b], t.name(), count[b][t.ordinal()], m(a), thousands(a)));
                totalAccounts += count[b][t.ordinal()];
                total = total.add(a);
                typeCount[t.ordinal()] += count[b][t.ordinal()];
                typeAmount[t.ordinal()] = typeAmount[t.ordinal()].add(a);
            }
        }
        List<DepositTypeTotal> totals = new ArrayList<>();
        for (DepositType t : DepositType.values()) {
            totals.add(new DepositTypeTotal(t.name(), typeCount[t.ordinal()], m(typeAmount[t.ordinal()]), thousands(typeAmount[t.ordinal()])));
        }
        List<String> notes = new ArrayList<>();
        notes.add("Amounts include interest accrued and not yet credited (" + m(interest) + "), as the form's footnote asks.");
        if (!overdrawn.isEmpty()) {
            notes.add(overdrawn.size() + " overdrawn account(s) are not deposits and are left out (listed).");
        }
        if (typeCount[DepositType.NON_WITHDRAWABLE.ordinal()] == 0) {
            notes.add("No savings product is marked as non-withdrawable deposits; mark the BOSA deposit products if the Sacco has them.");
        }
        return new DepositReturn(d, currency, rows, totals, totalAccounts, m(total), thousands(total), m(interest), overdrawn, notes);
    }

    // ------------------------------------------------------------------ which products are non-withdrawable deposits

    @Transactional(readOnly = true)
    public List<DepositProductType> productTypes(UUID tenantId) {
        session.bind(tenantId);
        return jdbc.sql("""
                SELECT product_code, name, sasra_deposit_type, sasra_type_set_by, sasra_type_set_at
                  FROM savings.deposit_product ORDER BY product_code
                """).query((rs, i) -> new DepositProductType(rs.getString(1), rs.getString(2), rs.getString(3), rs.getString(4),
                    rs.getObject(5, OffsetDateTime.class))).list();
    }

    @Transactional
    public DepositProductType setProductType(UUID tenantId, String productCode, String depositType, String actor) {
        session.bind(tenantId);
        if (!"SAVINGS".equals(depositType) && !"NON_WITHDRAWABLE".equals(depositType)) {
            throw new IllegalArgumentException("depositType is SAVINGS or NON_WITHDRAWABLE (fixed deposits are always term deposits)");
        }
        int n = jdbc.sql("""
                UPDATE savings.deposit_product SET sasra_deposit_type = :t, sasra_type_set_by = :a, sasra_type_set_at = clock_timestamp()
                 WHERE product_code = :p
                """).param("t", depositType).param("a", actor).param("p", productCode).update();
        if (n == 0) {
            throw new NotFoundException("savings product " + productCode + " not found");
        }
        return productTypes(tenantId).stream().filter(p -> p.productCode().equals(productCode)).findFirst().orElseThrow();
    }

    // ------------------------------------------------------------------

    LocalDate requireClosed(LocalDate asOf) {
        LocalDate lastClosed = jdbc.sql("SELECT max(business_date) FROM ledger.eod_run WHERE status = 'COMPLETED'")
            .query(LocalDate.class).optional().orElse(null);
        if (lastClosed == null) {
            throw new IllegalArgumentException("no business day has been closed yet; returns are prepared for closed days");
        }
        LocalDate d = asOf == null ? lastClosed : asOf;
        if (d.isAfter(lastClosed)) {
            throw new IllegalArgumentException("asOf " + d + " is not closed yet; the last closed business day is " + lastClosed);
        }
        return d;
    }

    static int band(BigDecimal amount) {
        for (int b = BOUNDS.length - 1; b > 0; b--) {
            if (amount.compareTo(BOUNDS[b]) >= 0) {
                return b;
            }
        }
        return 0;
    }

    private static String m(BigDecimal v) {
        return v.setScale(2, RoundingMode.HALF_UP).toPlainString();
    }

    /** KShs '000, as the form prints amounts. */
    private static String thousands(BigDecimal v) {
        return v.movePointLeft(3).setScale(0, RoundingMode.HALF_UP).toPlainString();
    }
}
