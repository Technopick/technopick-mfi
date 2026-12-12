package ke.co.technopick.mfi.core.payments.application;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.nio.charset.StandardCharsets;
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
import ke.co.technopick.mfi.core.payments.domain.MpesaStatement.AccountKind;
import ke.co.technopick.mfi.core.tenancy.persistence.BusinessDates;
import ke.co.technopick.mfi.core.tenancy.persistence.TenantSession;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * Posting M-Pesa charges and bank transfers from the statement, and statement days not signed off (ADR-0066).
 *
 * <p>For each M-Pesa account finance names the expense account for M-Pesa charges and the bank account that
 * transfers go to (paybill) or funding comes from (B2C). The open CHARGE, TRANSFER and FUNDING lines of a
 * statement are then posted as one entry per category, dated the statement date, against the clearing
 * account, and the lines are linked to it - automatically at upload when the account's auto_post is on, or
 * when finance asks. The person who signs the day off reviews them with everything else; withdrawing the
 * statement reverses them. The database (V59) checks every posting against the settings and its lines.
 */
@Service
public class StatementPostingService {

    public record StatementPostingSettingsView(String accountKind, String shortCode, String clearingAccount, String chargesAccount,
                                               String bankAccount, boolean autoPost, String setBy, OffsetDateTime setAt) { }

    public record StatementPostingView(String category, UUID entryId, String counterAccount, String amount, int lineCount,
                                       String postedBy, OffsetDateTime postedAt, UUID reversalEntryId, String reversedBy) { }

    public record StatementOverdueDay(String accountKind, String shortCode, LocalDate statementDate, String uploadStatus) { }

    public record StatementOverdue(int graceDays, LocalDate trackFrom, String setBy, LocalDate lastClosedDay,
                                   List<StatementOverdueDay> days) { }

    static final int DEFAULT_GRACE_DAYS = 2;

    private final JdbcClient jdbc;
    private final TenantSession session;
    private final BusinessDates businessDates;
    private final JournalPosting journal;

    public StatementPostingService(JdbcClient jdbc, TenantSession session, BusinessDates businessDates, JournalPosting journal) {
        this.jdbc = jdbc;
        this.session = session;
        this.businessDates = businessDates;
        this.journal = journal;
    }

    // ------------------------------------------------------------------ settings

    @Transactional(readOnly = true)
    public List<StatementPostingSettingsView> settings(UUID tenantId) {
        session.bind(tenantId);
        return jdbc.sql("""
                SELECT s.account_kind, s.short_code, payments.statement_clearing_account(s.tenant_id, s.account_kind, s.short_code),
                       s.gl_charges, s.gl_bank, s.auto_post, s.set_by, s.set_at
                  FROM payments.statement_posting_settings s ORDER BY s.account_kind, s.short_code
                """)
            .query((rs, n) -> new StatementPostingSettingsView(rs.getString(1), rs.getString(2), rs.getString(3), rs.getString(4),
                    rs.getString(5), rs.getBoolean(6), rs.getString(7), rs.getObject(8, OffsetDateTime.class)))
            .list();
    }

    @Transactional
    public StatementPostingSettingsView saveSettings(UUID tenantId, AccountKind kind, String shortCode, String chargesAccount,
                                                     String bankAccount, boolean autoPost, String actor) {
        session.bind(tenantId);
        String clearing = jdbc.sql("SELECT payments.statement_clearing_account(tenancy.current_tenant(), :k, :s)")
            .param("k", kind.name()).param("s", shortCode).query(String.class).optional().orElse(null);
        if (clearing == null) {
            throw new IllegalArgumentException("no " + kind + " short code " + shortCode + " is configured");
        }
        requireAccount(chargesAccount, "EXPENSE", "M-Pesa charges");
        requireAccount(bankAccount, "ASSET", "the bank");
        if (bankAccount.equals(clearing)) {
            throw new IllegalArgumentException("the bank account cannot be the M-Pesa clearing account " + clearing);
        }
        jdbc.sql("""
                INSERT INTO payments.statement_posting_settings (tenant_id, account_kind, short_code, gl_charges, gl_bank, auto_post, set_by)
                VALUES (tenancy.current_tenant(), :k, :s, :c, :b, :auto, :actor)
                ON CONFLICT (tenant_id, account_kind, short_code)
                DO UPDATE SET gl_charges = EXCLUDED.gl_charges, gl_bank = EXCLUDED.gl_bank, auto_post = EXCLUDED.auto_post,
                              set_by = EXCLUDED.set_by
                """)
            .param("k", kind.name()).param("s", shortCode).param("c", chargesAccount).param("b", bankAccount).param("auto", autoPost)
            .param("actor", actor).update();
        return settings(tenantId).stream().filter(v -> v.accountKind().equals(kind.name()) && v.shortCode().equals(shortCode))
            .findFirst().orElseThrow();
    }

    private void requireAccount(String code, String accountClass, String what) {
        record A(String cls, boolean postable, String status, boolean control) { }
        A a = jdbc.sql("""
                SELECT account_class, postable, status, ledger.is_control_account(tenant_id, account_code)
                  FROM ledger.gl_account WHERE account_code = :c
                """).param("c", code)
            .query((rs, n) -> new A(rs.getString(1), rs.getBoolean(2), rs.getString(3), rs.getBoolean(4))).optional()
            .orElseThrow(() -> new IllegalArgumentException("GL account " + code + " not found"));
        if (!accountClass.equals(a.cls()) || !a.postable() || !"ACTIVE".equals(a.status()) || a.control()) {
            throw new IllegalArgumentException("the account for " + what + " must be an active, postable " + accountClass.toLowerCase()
                    + " account that is not a control account; " + code + " is not");
        }
    }

    boolean autoPost(AccountKind kind, String shortCode) {
        return jdbc.sql("SELECT auto_post FROM payments.statement_posting_settings WHERE account_kind = :k AND short_code = :s")
            .param("k", kind.name()).param("s", shortCode).query(Boolean.class).optional().orElse(false);
    }

    // ------------------------------------------------------------------ posting (called with the tenant bound and the statement locked)

    /**
     * Posts the statement's open charge, transfer and funding lines, one entry per category. With {@code strict}
     * an account without settings, a closed month or nothing to post is an error; otherwise (at upload) those
     * cases simply leave the lines open for finance.
     */
    int post(UUID uploadId, String actor, boolean strict) {
        record U(String kind, String shortCode, String clearing, LocalDate date, String branch, String currency) { }
        U u = jdbc.sql("""
                SELECT u.account_kind, u.short_code, u.gl_clearing, u.statement_date,
                       COALESCE(p.branch_code, b.branch_code), COALESCE(p.currency, b.currency)
                  FROM payments.statement_upload u
                  LEFT JOIN payments.mpesa_paybill p ON u.account_kind = 'PAYBILL' AND p.tenant_id = u.tenant_id AND p.short_code = u.short_code
                  LEFT JOIN payments.mpesa_b2c_account b ON u.account_kind = 'B2C' AND b.tenant_id = u.tenant_id AND b.short_code = u.short_code
                 WHERE u.upload_id = :id
                """).param("id", uploadId)
            .query((rs, n) -> new U(rs.getString(1), rs.getString(2), rs.getString(3), rs.getObject(4, LocalDate.class), rs.getString(5),
                    rs.getString(6)))
            .single();
        record S(String charges, String bank) { }
        Optional<S> s = jdbc.sql("SELECT gl_charges, gl_bank FROM payments.statement_posting_settings WHERE account_kind = :k AND short_code = :s")
            .param("k", u.kind()).param("s", u.shortCode()).query((rs, n) -> new S(rs.getString(1), rs.getString(2))).optional();
        if (s.isEmpty()) {
            if (strict) {
                throw new IllegalArgumentException("set the charges and bank accounts for " + u.kind() + " " + u.shortCode() + " first");
            }
            return 0;
        }
        boolean open = jdbc.sql("""
                SELECT EXISTS (SELECT 1 FROM ledger.accounting_period WHERE status = 'OPEN' AND :d BETWEEN start_date AND end_date)
                """).param("d", u.date()).query(Boolean.class).single();
        if (!open) {
            if (strict) {
                throw new IllegalArgumentException(u.date() + " is not in an open accounting period; post a manual journal and link it instead");
            }
            return 0;
        }
        List<String> categories = "B2C".equals(u.kind()) ? List.of("CHARGE", "TRANSFER", "FUNDING") : List.of("CHARGE", "TRANSFER");
        Currency ccy = Currency.getInstance(u.currency());
        int posted = 0;
        List<String> zero = new ArrayList<>();
        for (String category : categories) {
            boolean done = jdbc.sql("SELECT EXISTS (SELECT 1 FROM payments.statement_posting WHERE upload_id = :id AND category = :c)")
                .param("id", uploadId).param("c", category).query(Boolean.class).single();
            if (done) {
                continue;
            }
            record T(int count, BigDecimal net) { }
            T t = jdbc.sql("""
                    SELECT count(*), COALESCE(sum(paid_in - withdrawn), 0) FROM payments.statement_line
                     WHERE upload_id = :id AND active AND status = 'EXCEPTION' AND exception_code = 'NOT_IN_LEDGER' AND category = :c
                    """).param("id", uploadId).param("c", category)
                .query((rs, n) -> new T(rs.getInt(1), rs.getBigDecimal(2))).single();
            if (t.count() == 0) {
                continue;
            }
            if (t.net().signum() == 0) {
                zero.add(category.toLowerCase());
                continue;
            }
            String counter = "CHARGE".equals(category) ? s.get().charges() : s.get().bank();
            BigDecimal amount = t.net().abs().setScale(ccy.getDefaultFractionDigits(), RoundingMode.UNNECESSARY);
            Money m = Money.of(amount, ccy);
            boolean intoClearing = t.net().signum() > 0;
            String what = switch (category) {
                case "CHARGE" -> "M-Pesa charges";
                case "TRANSFER" -> "transfers between M-Pesa and the bank";
                default -> "funding from the bank";
            };
            String narrative = what + " on " + u.kind() + " " + u.shortCode() + " for " + u.date() + " (" + t.count() + " lines)";
            String key = "mpesa-statement:" + uploadId + ":" + category;
            UUID entryId = UUID.nameUUIDFromBytes((tenantKey() + "|" + key).getBytes(StandardCharsets.UTF_8));
            List<JournalLine> lines = List.of(
                    new JournalLine(u.clearing(), intoClearing ? Side.DEBIT : Side.CREDIT, m, u.branch(), narrative),
                    new JournalLine(counter, intoClearing ? Side.CREDIT : Side.DEBIT, m, u.branch(), narrative));
            journal.post(new JournalEntry(entryId, currentTenant(), key, u.date(), "MPESA_STATEMENT", "statement:" + uploadId, null,
                    null, lines), actor);
            jdbc.sql("""
                    INSERT INTO payments.statement_posting (tenant_id, upload_id, category, entry_id, gl_counter, amount, line_count, posted_by)
                    VALUES (tenancy.current_tenant(), :id, :c, :e, :gl, :amount, :n, :actor)
                    """)
                .param("id", uploadId).param("c", category).param("e", entryId).param("gl", counter).param("amount", t.net())
                .param("n", t.count()).param("actor", actor).update();
            jdbc.sql("""
                    UPDATE payments.statement_line
                       SET status = 'RESOLVED', resolution = 'LINKED_JOURNAL', journal_entry_id = :e, resolution_note = :note,
                           resolved_by = :actor, resolved_at = clock_timestamp()
                     WHERE upload_id = :id AND active AND status = 'EXCEPTION' AND exception_code = 'NOT_IN_LEDGER' AND category = :c
                    """)
                .param("e", entryId).param("note", "Posted from the statement: " + what).param("actor", actor).param("id", uploadId)
                .param("c", category).update();
            posted++;
        }
        jdbc.sql("SET CONSTRAINTS payments.statement_line_link, payments.statement_posting_lines IMMEDIATE").update();
        if (strict && posted == 0) {
            throw new IllegalArgumentException(zero.isEmpty()
                    ? "there are no open charge, transfer or funding lines on this statement"
                    : "the open " + String.join(" and ", zero) + " lines add up to zero; explain them instead");
        }
        return posted;
    }

    /** Reverses every standing posting of a statement (before it is withdrawn), dated the business date. */
    void reverseAll(UUID uploadId, String actor) {
        List<UUID> entries = jdbc.sql("SELECT entry_id FROM payments.statement_posting WHERE upload_id = :id AND reversal_entry_id IS NULL")
            .param("id", uploadId).query(UUID.class).list();
        LocalDate today = businessDates.current();
        for (UUID entryId : entries) {
            List<JournalLine> mirror = jdbc.sql("""
                    SELECT account_code, side, amount, currency, branch_code, narrative FROM ledger.journal_line WHERE entry_id = :e ORDER BY line_no
                    """).param("e", entryId)
                .query((rs, n) -> {
                    Currency c = Currency.getInstance(rs.getString(4));
                    Money m = Money.of(rs.getBigDecimal(3).setScale(c.getDefaultFractionDigits(), RoundingMode.UNNECESSARY), c);
                    return new JournalLine(rs.getString(1), "D".equals(rs.getString(2)) ? Side.CREDIT : Side.DEBIT, m, rs.getString(5),
                            "Reversed: statement withdrawn");
                })
                .list();
            String key = "mpesa-statement-reversal:" + entryId;
            UUID reversalId = UUID.nameUUIDFromBytes((tenantKey() + "|" + key).getBytes(StandardCharsets.UTF_8));
            journal.post(new JournalEntry(reversalId, currentTenant(), key, today, "MPESA_STATEMENT", "statement:" + uploadId, null,
                    entryId, mirror), actor);
            jdbc.sql("""
                    UPDATE payments.statement_posting SET reversal_entry_id = :r, reversed_by = :actor, reversed_at = clock_timestamp()
                     WHERE entry_id = :e
                    """).param("r", reversalId).param("actor", actor).param("e", entryId).update();
        }
    }

    List<StatementPostingView> postings(UUID uploadId) {
        return jdbc.sql("""
                SELECT p.category, p.entry_id, p.gl_counter, p.amount, p.line_count, p.posted_by, p.posted_at, p.reversal_entry_id, p.reversed_by
                  FROM payments.statement_posting p WHERE p.upload_id = :id ORDER BY p.posted_at, p.category
                """).param("id", uploadId)
            .query((rs, n) -> new StatementPostingView(rs.getString(1), rs.getObject(2, UUID.class), rs.getString(3),
                    rs.getBigDecimal(4).setScale(2, RoundingMode.HALF_UP).toPlainString(), rs.getInt(5), rs.getString(6),
                    rs.getObject(7, OffsetDateTime.class), rs.getObject(8, UUID.class), rs.getString(9)))
            .list();
    }

    // ------------------------------------------------------------------ overdue days

    @Transactional(readOnly = true)
    public StatementOverdue overdue(UUID tenantId) {
        session.bind(tenantId);
        record Cfg(int grace, LocalDate from, String by) { }
        Cfg cfg = jdbc.sql("SELECT grace_days, track_from, set_by FROM payments.statement_alert_settings")
            .query((rs, n) -> new Cfg(rs.getInt(1), rs.getObject(2, LocalDate.class), rs.getString(3))).optional()
            .orElse(new Cfg(DEFAULT_GRACE_DAYS, null, null));
        LocalDate lastClosed = jdbc.sql("SELECT max(business_date) FROM ledger.eod_run WHERE status = 'COMPLETED'")
            .query(LocalDate.class).optional().orElse(null);
        List<StatementOverdueDay> days = jdbc.sql("""
                SELECT account_kind, short_code, statement_date, upload_status
                  FROM payments.statement_days_overdue(tenancy.current_tenant())
                 ORDER BY statement_date, account_kind, short_code LIMIT 1000
                """)
            .query((rs, n) -> new StatementOverdueDay(rs.getString(1), rs.getString(2), rs.getObject(3, LocalDate.class), rs.getString(4)))
            .list();
        return new StatementOverdue(cfg.grace(), cfg.from(), cfg.by(), lastClosed, days);
    }

    @Transactional
    public StatementOverdue saveAlertSettings(UUID tenantId, int graceDays, LocalDate trackFrom, String actor) {
        session.bind(tenantId);
        if (graceDays < 1 || graceDays > 30) {
            throw new IllegalArgumentException("the grace period is 1 to 30 days");
        }
        if (trackFrom != null && trackFrom.isAfter(businessDates.current())) {
            throw new IllegalArgumentException("tracking cannot start after the business date " + businessDates.current());
        }
        jdbc.sql("""
                INSERT INTO payments.statement_alert_settings (tenant_id, grace_days, track_from, set_by)
                VALUES (tenancy.current_tenant(), :g, :f, :actor)
                ON CONFLICT (tenant_id) DO UPDATE SET grace_days = EXCLUDED.grace_days, track_from = EXCLUDED.track_from,
                                                      set_by = EXCLUDED.set_by, set_at = clock_timestamp()
                """).param("g", graceDays).param("f", trackFrom).param("actor", actor).update();
        return overdue(tenantId);
    }

    private UUID currentTenant() {
        return jdbc.sql("SELECT tenancy.current_tenant()").query(UUID.class).single();
    }

    private String tenantKey() {
        return currentTenant().toString();
    }
}
