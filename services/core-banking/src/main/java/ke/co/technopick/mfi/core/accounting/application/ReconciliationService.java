package ke.co.technopick.mfi.core.accounting.application;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.util.List;
import java.util.UUID;
import ke.co.technopick.mfi.core.tenancy.persistence.TenantSession;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Subledger-to-control reconciliation (ADR-0024). Each check compares a control account's ledger
 * balance with the same figure built independently from the business records:
 * <ul>
 *   <li>SAVINGS_CONTROL - sum of deposit account balances per control account;</li>
 *   <li>SAVINGS_INTEREST_PAYABLE - interest accrued (V18) less interest credited or paid out by exits and account closures, per payable account;</li>
 *   <li>LOAN_PRINCIPAL - principal disbursed less principal repaid and written off;</li>
 *   <li>LOAN_INTEREST_RECEIVABLE - per installment, interest accrued less paid, less amounts written off;</li>
 *   <li>LOAN_PENALTY_RECEIVABLE - penalties charged less paid and written off;</li>
 *   <li>LOAN_OVERPAYMENT - credit held for customers (overpayments less credit applied);</li>
 *   <li>LOAN_INTEREST_SUSPENSE - interest in suspense on non-performing loans (ADR-0031);</li>
 *   <li>LOAN_LOSS_ALLOWANCE - the IFRS 9 allowance, equal to the approved provision runs (ADR-0036);</li>
 *   <li>SHARE_CAPITAL - members' share capital, equal to the share register (ADR-0040);</li>
 *   <li>TERM_DEPOSIT_PRINCIPAL and TERM_DEPOSIT_INTEREST - fixed deposits held and the interest accrued on them
 *       (ADR-0041);</li>
 *   <li>MEMBER_REFUNDS_PAYABLE - refunds owed to members who have left, not yet paid (ADR-0042);</li>
 *   <li>CASH_IN_TRANSIT - cash orders dispatched and not yet received (ADR-0072);</li>
 *   <li>CLOSURE_PAYOUTS_PAYABLE - account closures paid by M-Pesa or bank, approved and not yet paid (ADR-0075).</li>
 * </ul>
 * A difference means a posting reached the ledger without its business record (or the reverse),
 * and finance must investigate. Balances are in the account's natural sign.
 */
@Service
public class ReconciliationService {

    public record CheckResult(String checkCode, String accountCode, String currency, String ledgerBalance,
                              String subledgerBalance, String difference, int items, boolean reconciled) { }

    public record Reconciliation(LocalDate businessDate, boolean recorded, OffsetDateTime checkedAt, List<CheckResult> results,
                                 int differences) { }

    private static final String CHECKS = """
            WITH gl AS (
                SELECT l.account_code, sum(CASE l.side WHEN 'D' THEN l.amount ELSE -l.amount END) AS debit_positive
                  FROM ledger.journal_line l GROUP BY l.account_code),
            loans AS (
                SELECT l.tenant_id, l.loan_id, l.currency, v.gl_principal, v.gl_interest_receivable, v.gl_penalty_receivable,
                       v.gl_overpayment, w.principal AS wo_principal, w.interest AS wo_interest, w.penalty AS wo_penalty
                  FROM lending.loan l
                  JOIN lending.loan_product_version v ON v.tenant_id = l.tenant_id AND v.version_id = l.product_version_id
                  LEFT JOIN lending.write_off w ON w.tenant_id = l.tenant_id AND w.loan_id = l.loan_id AND w.status = 'APPROVED'
                 WHERE l.status <> 'APPROVED'),
            sub AS (
                SELECT 'SAVINGS_CONTROL' AS check_code, a.gl_control_account AS account_code, a.currency,
                       sum(b.ledger_balance) AS amount, count(*) AS items
                  FROM savings.deposit_account a
                  JOIN savings.account_balance b ON b.tenant_id = a.tenant_id AND b.account_id = a.account_id
                 GROUP BY a.gl_control_account, a.currency
                UNION ALL
                SELECT 'SAVINGS_INTEREST_PAYABLE', p.gl_interest_payable, p.currency,
                       COALESCE((SELECT sum(i.posted) FROM savings.interest_accrual i
                                   JOIN savings.deposit_product q ON q.tenant_id = i.tenant_id AND q.product_code = i.product_code
                                  WHERE q.gl_interest_payable = p.gl_interest_payable), 0)
                     - COALESCE((SELECT sum(x.gross) FROM savings.interest_posting x
                                   JOIN savings.deposit_account a ON a.tenant_id = x.tenant_id AND a.account_id = x.account_id
                                   JOIN savings.deposit_product q ON q.tenant_id = a.tenant_id AND q.product_code = a.product_code
                                  WHERE q.gl_interest_payable = p.gl_interest_payable), 0)
                     - COALESCE((SELECT sum(x.interest_gross) FROM membership.exit_account x
                                   JOIN savings.deposit_account a ON a.tenant_id = x.tenant_id AND a.account_id = x.account_id
                                   JOIN savings.deposit_product q ON q.tenant_id = a.tenant_id AND q.product_code = a.product_code
                                  WHERE q.gl_interest_payable = p.gl_interest_payable), 0)
                     - COALESCE((SELECT sum(c.interest_gross) FROM savings.account_closure c
                                   JOIN savings.deposit_account a ON a.tenant_id = c.tenant_id AND a.account_id = c.account_id
                                   JOIN savings.deposit_product q ON q.tenant_id = a.tenant_id AND q.product_code = a.product_code
                                  WHERE c.status = 'APPROVED' AND q.gl_interest_payable = p.gl_interest_payable), 0),
                       (SELECT count(DISTINCT i.account_id) FROM savings.interest_accrual i
                          JOIN savings.deposit_product q ON q.tenant_id = i.tenant_id AND q.product_code = i.product_code
                         WHERE q.gl_interest_payable = p.gl_interest_payable)
                  FROM (SELECT DISTINCT gl_interest_payable, currency FROM savings.deposit_product
                         WHERE gl_interest_payable IS NOT NULL) p
                UNION ALL
                SELECT 'LOAN_PRINCIPAL', gl_principal, currency,
                       sum(lending.loan_principal_outstanding(tenant_id, loan_id) - COALESCE(wo_principal, 0)), count(*)
                  FROM loans GROUP BY gl_principal, currency
                UNION ALL
                SELECT 'LOAN_INTEREST_RECEIVABLE', gl_interest_receivable, currency,
                       sum(lending.loan_interest_receivable(tenant_id, loan_id) - COALESCE(wo_interest, 0)), count(*)
                  FROM loans GROUP BY gl_interest_receivable, currency
                UNION ALL
                SELECT 'LOAN_PENALTY_RECEIVABLE', gl_penalty_receivable, currency,
                       sum(lending.loan_penalty_unpaid(tenant_id, loan_id) - COALESCE(wo_penalty, 0)), count(*)
                  FROM loans GROUP BY gl_penalty_receivable, currency
                UNION ALL
                SELECT 'LOAN_OVERPAYMENT', gl_overpayment, currency, sum(lending.loan_credit_held(tenant_id, loan_id)), count(*)
                  FROM loans GROUP BY gl_overpayment, currency
                UNION ALL
                -- Interest in suspense (ADR-0031): a contra asset, so its ledger balance is the negative of what the loans hold.
                SELECT 'LOAN_INTEREST_SUSPENSE', a.account_code, a.currency,
                       -COALESCE((SELECT sum(m.amount) FROM lending.interest_suspense m WHERE m.account_code = a.account_code), 0),
                       (SELECT count(*) FROM (SELECT m.loan_id FROM lending.interest_suspense m WHERE m.account_code = a.account_code
                                               GROUP BY m.loan_id HAVING sum(m.amount) <> 0) held)
                  FROM ledger.gl_account a
                 WHERE a.account_code IN (SELECT interest_suspense_account FROM ledger.prudential_settings
                                           WHERE interest_suspense_account IS NOT NULL
                                          UNION SELECT account_code FROM lending.interest_suspense)
                UNION ALL
                -- Loan loss allowance (ADR-0036): a contra asset holding exactly what approved provision runs put there.
                SELECT 'LOAN_LOSS_ALLOWANCE', a.account_code, a.currency,
                       -COALESCE((SELECT sum(r.change) FROM ledger.ecl_run r
                                   WHERE r.status = 'POSTED' AND r.allowance_account = a.account_code), 0),
                       COALESCE((SELECT r.loans FROM ledger.ecl_run r WHERE r.status = 'POSTED' AND r.allowance_account = a.account_code
                                  ORDER BY r.as_of DESC LIMIT 1), 0)
                  FROM ledger.gl_account a
                 WHERE a.account_code IN (SELECT allowance_account FROM ledger.ecl_settings
                                          UNION SELECT allowance_account FROM ledger.ecl_run WHERE status = 'POSTED')
                UNION ALL
                -- Share capital (ADR-0040): equity holding exactly the members' shares in the register.
                SELECT 'SHARE_CAPITAL', a.account_code, a.currency,
                       COALESCE((SELECT sum(CASE t.kind WHEN 'TRANSFER_OUT' THEN -t.amount ELSE t.amount END)
                                   FROM shares.share_transaction t), 0),
                       (SELECT count(*) FROM (SELECT t.customer_id FROM shares.share_transaction t GROUP BY t.customer_id
                                              HAVING sum(CASE t.kind WHEN 'TRANSFER_OUT' THEN -t.amount ELSE t.amount END) > 0) x)
                  FROM shares.share_settings s
                  JOIN ledger.gl_account a ON a.account_code = s.gl_share_capital
                UNION ALL
                -- Fixed deposits (ADR-0041): principal of active deposits, and the interest accrued on them.
                SELECT 'TERM_DEPOSIT_PRINCIPAL', a.account_code, a.currency,
                       COALESCE((SELECT sum(d.principal) FROM termdep.deposit d
                                   JOIN termdep.product p ON p.product_code = d.product_code
                                  WHERE d.status = 'ACTIVE' AND p.gl_principal = a.account_code), 0),
                       (SELECT count(*) FROM termdep.deposit d JOIN termdep.product p ON p.product_code = d.product_code
                         WHERE d.status = 'ACTIVE' AND p.gl_principal = a.account_code)
                  FROM ledger.gl_account a
                 WHERE a.account_code IN (SELECT gl_principal FROM termdep.product)
                UNION ALL
                SELECT 'TERM_DEPOSIT_INTEREST', a.account_code, a.currency,
                       COALESCE((SELECT sum(x.posted) FROM termdep.accrual x
                                   JOIN termdep.deposit d ON d.deposit_id = x.deposit_id
                                   JOIN termdep.product p ON p.product_code = d.product_code
                                  WHERE d.status = 'ACTIVE' AND p.gl_interest_payable = a.account_code), 0),
                       (SELECT count(*) FROM termdep.deposit d JOIN termdep.product p ON p.product_code = d.product_code
                         WHERE d.status = 'ACTIVE' AND p.gl_interest_payable = a.account_code)
                  FROM ledger.gl_account a
                 WHERE a.account_code IN (SELECT gl_interest_payable FROM termdep.product)
                UNION ALL
                -- Member exits (ADR-0042): refunds owed to members who have left and not yet paid.
                SELECT 'MEMBER_REFUNDS_PAYABLE', a.account_code, a.currency,
                       COALESCE((SELECT sum(r.refund_total) FROM membership.exit_request r
                                  WHERE r.status = 'APPROVED' AND r.gl_refunds_payable = a.account_code
                                    AND NOT EXISTS (SELECT 1 FROM membership.refund_payment p
                                                     WHERE p.exit_id = r.exit_id AND p.status = 'APPROVED')), 0),
                       (SELECT count(*) FROM membership.exit_request r
                         WHERE r.status = 'APPROVED' AND r.gl_refunds_payable = a.account_code AND r.refund_total > 0
                           AND NOT EXISTS (SELECT 1 FROM membership.refund_payment p
                                            WHERE p.exit_id = r.exit_id AND p.status = 'APPROVED'))
                  FROM ledger.gl_account a
                 WHERE a.account_code IN (SELECT gl_refunds_payable FROM membership.exit_settings
                                          UNION SELECT gl_refunds_payable FROM membership.exit_request WHERE status = 'APPROVED')
                UNION ALL
                -- Cash orders (ADR-0072): cash dispatched and not yet received.
                SELECT 'CASH_IN_TRANSIT', a.account_code, a.currency,
                       COALESCE((SELECT sum(o.amount) FROM savings.cash_order o
                                  WHERE o.status = 'DISPATCHED' AND o.gl_cash_in_transit = a.account_code), 0),
                       (SELECT count(*) FROM savings.cash_order o WHERE o.status = 'DISPATCHED' AND o.gl_cash_in_transit = a.account_code)
                  FROM ledger.gl_account a
                 WHERE a.account_code IN (SELECT gl_cash_in_transit FROM savings.cash_order_settings
                                          UNION SELECT gl_cash_in_transit FROM savings.cash_order)
                UNION ALL
                -- Account closures paid by M-Pesa or bank (ADR-0075): approved, not yet paid.
                SELECT 'CLOSURE_PAYOUTS_PAYABLE', a.account_code, a.currency,
                       COALESCE((SELECT sum(c.payout) FROM savings.account_closure c
                                  WHERE c.status = 'APPROVED' AND c.payment_entry_id IS NULL AND c.gl_payouts_payable = a.account_code), 0),
                       (SELECT count(*) FROM savings.account_closure c
                         WHERE c.status = 'APPROVED' AND c.payment_entry_id IS NULL AND c.payout > 0
                           AND c.gl_payouts_payable = a.account_code)
                  FROM ledger.gl_account a
                 WHERE a.account_code IN (SELECT gl_payouts_payable FROM savings.closure_settings WHERE gl_payouts_payable IS NOT NULL
                                          UNION SELECT gl_payouts_payable FROM savings.account_closure WHERE gl_payouts_payable IS NOT NULL))
            SELECT s.check_code, s.account_code, s.currency, s.amount AS subledger, s.items,
                   CASE WHEN a.account_class IN ('ASSET', 'EXPENSE') THEN COALESCE(g.debit_positive, 0)
                        ELSE -COALESCE(g.debit_positive, 0) END AS ledger
              FROM sub s
              JOIN ledger.gl_account a ON a.account_code = s.account_code
              LEFT JOIN gl g ON g.account_code = s.account_code
             ORDER BY s.check_code, s.account_code
            """;

    private final JdbcClient jdbc;
    private final TenantSession session;

    public ReconciliationService(JdbcClient jdbc, TenantSession session) {
        this.jdbc = jdbc;
        this.session = session;
    }

    /** Runs the checks now, inside the caller's tenant-bound transaction. */
    @Transactional(propagation = Propagation.MANDATORY, readOnly = true)
    public List<CheckResult> check() {
        return jdbc.sql(CHECKS)
            .query((rs, i) -> {
                BigDecimal ledger = rs.getBigDecimal("ledger");
                BigDecimal sub = rs.getBigDecimal("subledger");
                BigDecimal diff = ledger.subtract(sub);
                return new CheckResult(rs.getString("check_code"), rs.getString("account_code"), rs.getString("currency"),
                        plain(ledger), plain(sub), plain(diff), rs.getInt("items"), diff.signum() == 0);
            })
            .list();
    }

    /** End of day: run the checks and record them for the business date being closed. */
    @Transactional(propagation = Propagation.MANDATORY)
    public List<CheckResult> record(UUID tenantId, LocalDate businessDate) {
        List<CheckResult> results = check();
        for (CheckResult r : results) {
            jdbc.sql("""
                    INSERT INTO ledger.reconciliation_result (tenant_id, business_date, check_code, account_code, currency,
                        ledger_balance, subledger_balance, items)
                    VALUES (:t, :d, :c, :a, :ccy, :l, :s, :n)
                    ON CONFLICT DO NOTHING
                    """)
                .param("t", tenantId).param("d", businessDate).param("c", r.checkCode()).param("a", r.accountCode())
                .param("ccy", r.currency()).param("l", new BigDecimal(r.ledgerBalance()))
                .param("s", new BigDecimal(r.subledgerBalance())).param("n", r.items()).update();
        }
        return results;
    }

    /** Live check now, or the results recorded by the end of day of a past date. */
    @Transactional(readOnly = true)
    public Reconciliation view(UUID tenantId, LocalDate businessDate) {
        session.bind(tenantId);
        if (businessDate == null) {
            List<CheckResult> live = check();
            return new Reconciliation(null, false, OffsetDateTime.now(), live,
                    (int) live.stream().filter(r -> !r.reconciled()).count());
        }
        List<CheckResult> stored = jdbc.sql("""
                SELECT check_code, account_code, currency, ledger_balance, subledger_balance, difference, items
                  FROM ledger.reconciliation_result WHERE business_date = :d ORDER BY check_code, account_code
                """)
            .param("d", businessDate)
            .query((rs, i) -> new CheckResult(rs.getString(1), rs.getString(2), rs.getString(3), plain(rs.getBigDecimal(4)),
                    plain(rs.getBigDecimal(5)), plain(rs.getBigDecimal(6)), rs.getInt(7), rs.getBigDecimal(6).signum() == 0))
            .list();
        OffsetDateTime at = jdbc.sql("SELECT max(checked_at) FROM ledger.reconciliation_result WHERE business_date = :d")
            .param("d", businessDate).query(OffsetDateTime.class).optional().orElse(null);
        return new Reconciliation(businessDate, true, at, stored, (int) stored.stream().filter(r -> !r.reconciled()).count());
    }

    private static String plain(BigDecimal v) {
        return v.setScale(2, RoundingMode.HALF_EVEN).toPlainString();
    }
}
