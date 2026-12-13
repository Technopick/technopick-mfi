package ke.co.technopick.mfi.core.regulatory.application;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.util.List;
import java.util.Locale;
import java.util.UUID;
import ke.co.technopick.mfi.core.common.NotFoundException;
import ke.co.technopick.mfi.core.tenancy.persistence.TenantSession;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * Insider lending (ADR-0081, Sacco Societies Act s.35): which loan products are open to all members (insiders may
 * borrow only on those - the database refuses the rest and refuses an insider's own application), and the insider
 * lending report: every confirmed insider's loans on a closed day with rate, arrears and classification.
 */
@Service
public class InsiderLendingService {

    public record LoanProductAccess(String productCode, String name, boolean openToAllMembers, String changedBy,
                                    OffsetDateTime changedAt, String reason) { }

    public record InsiderLoanLine(String customerNumber, String memberName, String category, String staffLogin, String loanNumber,
                                  String productCode, Boolean productOpenToAllMembers, String annualRate, String principal,
                                  String outstandingPrincipal, String arrearsAmount, Integer daysPastDue, String classification,
                                  boolean nonPerforming, String submittedBy, String approvedBy, boolean ownApproval, String currency) { }

    public record InsiderLendingReport(LocalDate asOf, int insiders, int insidersWithLoans, int loans, String outstandingPrincipal,
                                       int nonPerformingLoans, int insidersWithNonPerformingLoans, int restrictedProductLoans,
                                       List<InsiderLoanLine> lines) { }

    private final JdbcClient jdbc;
    private final TenantSession session;

    public InsiderLendingService(JdbcClient jdbc, TenantSession session) {
        this.jdbc = jdbc;
        this.session = session;
    }

    @Transactional(readOnly = true)
    public List<LoanProductAccess> productAccess(UUID tenantId) {
        session.bind(tenantId);
        return jdbc.sql("""
                SELECT p.product_code, p.name, p.open_to_all_members, h.changed_by, h.changed_at, h.reason
                  FROM lending.loan_product p
                  LEFT JOIN LATERAL (SELECT changed_by, changed_at, reason FROM lending.loan_product_access_change c
                                      WHERE c.tenant_id = p.tenant_id AND c.product_code = p.product_code
                                      ORDER BY c.change_id DESC LIMIT 1) h ON true
                 ORDER BY p.product_code
                """)
            .query((rs, i) -> new LoanProductAccess(rs.getString(1), rs.getString(2), rs.getBoolean(3), rs.getString(4),
                    rs.getObject(5, OffsetDateTime.class), rs.getString(6)))
            .list();
    }

    /** Finance marks a product open or not open to all members, with a reason; every change is kept by the database. */
    @Transactional
    public LoanProductAccess setProductAccess(UUID tenantId, String productCode, boolean open, String reason, String actor) {
        session.bind(tenantId);
        String code = productCode == null ? "" : productCode.strip().toUpperCase(Locale.ROOT);
        String why = reason == null ? "" : reason.strip();
        if (why.length() < 5 || why.length() > 300) {
            throw new IllegalArgumentException("give a reason of 5 to 300 characters");
        }
        if (jdbc.sql("SELECT count(*) FROM lending.loan_product WHERE product_code = :c").param("c", code).query(Integer.class).single() == 0) {
            throw new NotFoundException("loan product " + code + " not found");
        }
        jdbc.sql("SELECT lending.set_product_access(:c, :o, :r, :a)").param("c", code).param("o", open).param("r", why)
            .param("a", actor).query((rs, i) -> 1).single();
        return productAccess(tenantId).stream().filter(p -> p.productCode().equals(code)).findFirst().orElseThrow();
    }

    /** The report on a closed day; without a date, the last closed day. */
    @Transactional(readOnly = true)
    public InsiderLendingReport report(UUID tenantId, LocalDate date) {
        session.bind(tenantId);
        LocalDate lastClosed = jdbc.sql("SELECT max(r.business_date) FROM ledger.eod_run r WHERE r.status = 'COMPLETED'")
            .query(LocalDate.class).optional().orElse(null);
        LocalDate asOf = date == null ? lastClosed : date;
        if (asOf == null) {
            throw new IllegalArgumentException("no day has been closed yet; the report uses a closed day's end-of-day figures");
        }
        if (lastClosed == null || asOf.isAfter(lastClosed)) {
            throw new IllegalArgumentException("choose a closed day, no later than " + lastClosed);
        }
        List<InsiderLoanLine> lines = jdbc.sql("""
                SELECT customer_number, member_name, category, staff_login, loan_number, product_code, product_open, annual_rate,
                       principal, outstanding_principal, arrears_amount, days_past_due, classification,
                       COALESCE(non_performing, false), submitted_by, approved_by,
                       staff_login IS NOT NULL AND staff_login IN (submitted_by, approved_by), currency
                  FROM membership.insider_lending(tenancy.current_tenant(), :d)
                 ORDER BY COALESCE(non_performing, false) DESC, category, customer_number, loan_number
                """).param("d", asOf)
            .query((rs, i) -> new InsiderLoanLine(rs.getString(1), rs.getString(2), rs.getString(3), rs.getString(4),
                    rs.getString(5), rs.getString(6), (Boolean) rs.getObject(7), rate(rs.getBigDecimal(8)), money(rs.getBigDecimal(9)),
                    money(rs.getBigDecimal(10)), money(rs.getBigDecimal(11)), (Integer) rs.getObject(12), rs.getString(13),
                    rs.getBoolean(14), rs.getString(15), rs.getString(16), rs.getBoolean(17), rs.getString(18)))
            .list();
        List<InsiderLoanLine> loans = lines.stream().filter(l -> l.loanNumber() != null).toList();
        BigDecimal outstanding = loans.stream().map(l -> new BigDecimal(l.outstandingPrincipal())).reduce(BigDecimal.ZERO, BigDecimal::add);
        return new InsiderLendingReport(asOf,
                (int) lines.stream().map(InsiderLoanLine::customerNumber).distinct().count(),
                (int) loans.stream().map(InsiderLoanLine::customerNumber).distinct().count(),
                loans.size(), outstanding.setScale(2, RoundingMode.HALF_UP).toPlainString(),
                (int) loans.stream().filter(InsiderLoanLine::nonPerforming).count(),
                (int) loans.stream().filter(InsiderLoanLine::nonPerforming).map(InsiderLoanLine::customerNumber).distinct().count(),
                (int) loans.stream().filter(l -> Boolean.FALSE.equals(l.productOpenToAllMembers())).count(),
                lines);
    }

    private static String money(BigDecimal v) {
        return v == null ? null : v.setScale(2, RoundingMode.HALF_UP).toPlainString();
    }

    private static String rate(BigDecimal v) {
        return v == null ? null : v.multiply(BigDecimal.valueOf(100)).setScale(2, RoundingMode.HALF_UP).toPlainString();
    }
}
