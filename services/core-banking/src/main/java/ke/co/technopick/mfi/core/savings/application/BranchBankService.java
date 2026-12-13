package ke.co.technopick.mfi.core.savings.application;

import java.time.OffsetDateTime;
import java.util.List;
import java.util.UUID;
import ke.co.technopick.mfi.core.common.NotFoundException;
import ke.co.technopick.mfi.core.messaging.persistence.Outbox;
import ke.co.technopick.mfi.core.tenancy.persistence.TenantSession;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * A bank account per branch (ADR-0078, V71). A branch with its own account uses it for cash orders and closure bank
 * payouts asked for from then on; a branch without one uses the institution's accounts. Every change is kept.
 */
@Service
public class BranchBankService {

    public record BranchBankAccountView(String branchCode, String branchName, String bankAccount, String cashOrderBank,
                                        String closureBank, String updatedBy, OffsetDateTime updatedAt) { }

    public record BranchBankChange(long changeNo, String branchCode, String from, String to, String changedBy, OffsetDateTime changedAt) { }

    private final JdbcClient jdbc;
    private final TenantSession session;
    private final Outbox outbox;

    public BranchBankService(JdbcClient jdbc, TenantSession session, Outbox outbox) {
        this.jdbc = jdbc;
        this.session = session;
        this.outbox = outbox;
    }

    @Transactional(readOnly = true)
    public List<BranchBankAccountView> branches(UUID tenantId) {
        session.bind(tenantId);
        return jdbc.sql("""
                SELECT b.branch_code, b.name, x.gl_bank,
                       savings.bank_account_for(b.tenant_id, b.branch_code, 'CASH_ORDER'),
                       savings.bank_account_for(b.tenant_id, b.branch_code, 'CLOSURE'), x.updated_by, x.updated_at
                  FROM tenancy.branch b
                  LEFT JOIN savings.branch_bank_account x ON x.tenant_id = b.tenant_id AND x.branch_code = b.branch_code
                 WHERE b.tenant_id = tenancy.current_tenant() AND b.status = 'ACTIVE'
                 ORDER BY b.branch_code
                """).query((rs, i) -> new BranchBankAccountView(rs.getString(1), rs.getString(2), rs.getString(3), rs.getString(4),
                    rs.getString(5), rs.getString(6), rs.getObject(7, OffsetDateTime.class))).list();
    }

    /** Sets a branch's own bank account, or with none returns the branch to the institution's accounts. */
    @Transactional
    public BranchBankAccountView set(UUID tenantId, String branchCode, String bankAccount, String actor) {
        session.bind(tenantId);
        String branch = branchCode == null ? "" : branchCode.strip();
        if (jdbc.sql("SELECT count(*) FROM tenancy.branch WHERE tenant_id = tenancy.current_tenant() AND branch_code = :b AND status = 'ACTIVE'")
                .param("b", branch).query(Integer.class).single() == 0) {
            throw new NotFoundException("branch " + branch + " not found");
        }
        String account = bankAccount == null || bankAccount.isBlank() ? null : bankAccount.strip();
        if (account != null && jdbc.sql("SELECT count(*) FROM ledger.gl_account WHERE account_code = :a").param("a", account)
                .query(Integer.class).single() == 0) {
            throw new IllegalArgumentException("ledger account " + account + " not found");
        }
        jdbc.sql("""
                INSERT INTO savings.branch_bank_account (tenant_id, branch_code, gl_bank, updated_by)
                VALUES (tenancy.current_tenant(), :b, :g, :a)
                ON CONFLICT (tenant_id, branch_code) DO UPDATE SET gl_bank = EXCLUDED.gl_bank, updated_by = EXCLUDED.updated_by
                """).param("b", branch).param("g", account).param("a", actor).update();
        outbox.record(tenantId, "BranchBankAccountSet", "branch", branch,
                "{\"branchCode\":\"%s\",\"bankAccount\":%s}".formatted(branch, account == null ? "null" : "\"" + account + "\""),
                "branch-bank:" + branch + ":" + UUID.randomUUID());
        return branches(tenantId).stream().filter(v -> v.branchCode().equals(branch)).findFirst().orElseThrow();
    }

    @Transactional(readOnly = true)
    public List<BranchBankChange> history(UUID tenantId) {
        session.bind(tenantId);
        return jdbc.sql("""
                SELECT change_no, branch_code, gl_bank_from, gl_bank_to, changed_by, changed_at FROM savings.branch_bank_account_change
                 ORDER BY change_no DESC LIMIT 200
                """).query((rs, i) -> new BranchBankChange(rs.getLong(1), rs.getString(2), rs.getString(3), rs.getString(4), rs.getString(5),
                    rs.getObject(6, OffsetDateTime.class))).list();
    }
}
