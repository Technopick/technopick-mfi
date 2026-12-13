package ke.co.technopick.mfi.core.regulatory.application;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.util.List;
import java.util.Locale;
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
 * The insider register and the off-balance-sheet register behind SASRA Form 8 parts 2 and 3 (ADR-0076, V69).
 * Entries are recorded by one person, confirmed or rejected by another, and ended with a last day and a reason; what
 * was recorded never changes. Insiders may not guarantee loans unless finance allows it.
 */
@Service
public class DisclosureRegisterService {

    public enum InsiderCategory { DIRECTOR, EMPLOYEE }

    public enum OffBalanceCategory { GUARANTEE_COMMITMENT, OTHER_CONTINGENT }

    public record InsiderView(UUID insiderId, String customerNumber, String memberName, InsiderCategory category, String position,
                              String reason, LocalDate fromDate, String status, String recordedBy, OffsetDateTime recordedAt,
                              String decidedBy, String decisionReason, String endedBy, LocalDate lastDay, String endReason,
                              int loans, String outstandingPrincipal, LocalDate loansAsOf, int guaranteesPledged, String staffLogin) { }

    public record OffBalanceItemView(UUID itemId, OffBalanceCategory category, String description, String counterparty,
                                     String reference, String amount, String currency, LocalDate fromDate, String status,
                                     String recordedBy, OffsetDateTime recordedAt, String decidedBy, String decisionReason,
                                     String endedBy, LocalDate lastDay, String endReason) { }

    public record InsiderSettingsView(boolean insidersMayGuarantee, String updatedBy, OffsetDateTime updatedAt) { }

    private final JdbcClient jdbc;
    private final TenantSession session;
    private final BusinessDates businessDates;
    private final Outbox outbox;

    public DisclosureRegisterService(JdbcClient jdbc, TenantSession session, BusinessDates businessDates, Outbox outbox) {
        this.jdbc = jdbc;
        this.session = session;
        this.businessDates = businessDates;
        this.outbox = outbox;
    }

    // ------------------------------------------------------------------ insiders

    @Transactional(readOnly = true)
    public List<InsiderView> insiders(UUID tenantId, boolean openOnly) {
        session.bind(tenantId);
        return insidersWhere(openOnly ? "i.status IN ('PENDING', 'ACTIVE')" : "true", null);
    }

    @Transactional
    public InsiderView recordInsider(UUID tenantId, String customerNumber, InsiderCategory category, String position, String reason,
                                     LocalDate fromDate, String staffLogin, String actor) {
        session.bind(tenantId);
        LocalDate today = businessDates.current();
        if (category == null) {
            throw new IllegalArgumentException("say whether the insider is a director or an employee");
        }
        String pos = text(position, 2, 80, "give the position (2 to 80 characters)");
        String why = text(reason, 5, 300, "give a reason of at least 5 characters");
        if (fromDate == null || fromDate.isAfter(today)) {
            throw new IllegalArgumentException("give the date the member became an insider, no later than the business date " + today);
        }
        String number = customerNumber == null ? "" : customerNumber.strip().toUpperCase(Locale.ROOT);
        UUID customerId = jdbc.sql("SELECT customer_id FROM customer.customer WHERE customer_number = :n").param("n", number)
            .query(UUID.class).optional().orElseThrow(() -> new NotFoundException("member " + number + " not found"));
        if (jdbc.sql("""
                SELECT count(*) FROM membership.insider WHERE customer_id = :c AND category = :k AND status IN ('PENDING', 'ACTIVE')
                """).param("c", customerId).param("k", category.name()).query(Integer.class).single() > 0) {
            throw new ConflictException("member " + number + " is already registered as " + category.name().toLowerCase(Locale.ROOT));
        }
        String login = staffLogin(staffLogin);
        UUID id = UUID.randomUUID();
        jdbc.sql("""
                INSERT INTO membership.insider (tenant_id, insider_id, customer_id, category, position, reason, from_date, recorded_by,
                    staff_login)
                VALUES (tenancy.current_tenant(), :id, :c, :k, :p, :r, :f, :a, :login)
                """).param("id", id).param("c", customerId).param("k", category.name()).param("p", pos).param("r", why)
            .param("f", fromDate).param("a", actor).param("login", login).update();
        outbox.record(tenantId, "InsiderRecorded", "insider", id.toString(),
                "{\"insiderId\":\"%s\",\"customerNumber\":\"%s\",\"category\":\"%s\"}".formatted(id, number, category), "insider:" + id);
        return insider(id);
    }

    /**
     * The insider's own sign-in to this system, as staff actions record it (user:&lt;login&gt;), or null when they do not
     * sign in. With it, the database stops them submitting or approving their own loan application (ADR-0081).
     */
    static String staffLogin(String login) {
        if (login == null || login.isBlank()) {
            return null;
        }
        String v = login.strip();
        v = v.startsWith("user:") ? v : "user:" + v;
        if (v.length() > 100 || v.chars().anyMatch(Character::isWhitespace) || v.length() == "user:".length()) {
            throw new IllegalArgumentException("the sign-in name has no spaces and is at most 95 characters");
        }
        return v;
    }

    @Transactional
    public InsiderView decideInsider(UUID tenantId, UUID insiderId, boolean confirm, String reason, String actor) {
        session.bind(tenantId);
        Entry e = lock("membership.insider", "insider_id", insiderId, "insider entry");
        decide("membership.insider", "insider_id", insiderId, e, confirm, reason, actor);
        outbox.record(tenantId, confirm ? "InsiderConfirmed" : "InsiderRejected", "insider", insiderId.toString(),
                "{\"insiderId\":\"%s\"}".formatted(insiderId), "insider-decision:" + insiderId);
        return insider(insiderId);
    }

    @Transactional
    public InsiderView endInsider(UUID tenantId, UUID insiderId, LocalDate lastDay, String reason, String actor) {
        session.bind(tenantId);
        Entry e = lock("membership.insider", "insider_id", insiderId, "insider entry");
        end("membership.insider", "insider_id", insiderId, e, lastDay, reason, actor);
        outbox.record(tenantId, "InsiderEnded", "insider", insiderId.toString(),
                "{\"insiderId\":\"%s\",\"lastDay\":\"%s\"}".formatted(insiderId, lastDay), "insider-end:" + insiderId);
        return insider(insiderId);
    }

    @Transactional(readOnly = true)
    public InsiderSettingsView insiderSettings(UUID tenantId) {
        session.bind(tenantId);
        return jdbc.sql("SELECT insiders_may_guarantee, updated_by, updated_at FROM membership.insider_settings")
            .query((rs, i) -> new InsiderSettingsView(rs.getBoolean(1), rs.getString(2), rs.getObject(3, OffsetDateTime.class)))
            .optional().orElse(new InsiderSettingsView(false, null, null));
    }

    @Transactional
    public InsiderSettingsView saveInsiderSettings(UUID tenantId, boolean insidersMayGuarantee, String actor) {
        session.bind(tenantId);
        jdbc.sql("""
                INSERT INTO membership.insider_settings (tenant_id, insiders_may_guarantee, updated_by)
                VALUES (tenancy.current_tenant(), :g, :a)
                ON CONFLICT (tenant_id) DO UPDATE SET insiders_may_guarantee = EXCLUDED.insiders_may_guarantee,
                    updated_by = EXCLUDED.updated_by, updated_at = clock_timestamp()
                """).param("g", insidersMayGuarantee).param("a", actor).update();
        return insiderSettings(tenantId);
    }

    // ------------------------------------------------------------------ off-balance-sheet items

    @Transactional(readOnly = true)
    public List<OffBalanceItemView> offBalanceItems(UUID tenantId, boolean openOnly) {
        session.bind(tenantId);
        return itemsWhere(openOnly ? "status IN ('PENDING', 'ACTIVE')" : "true", null);
    }

    @Transactional
    public OffBalanceItemView recordItem(UUID tenantId, OffBalanceCategory category, String description, String counterparty,
                                         String reference, BigDecimal amount, LocalDate fromDate, String actor) {
        session.bind(tenantId);
        LocalDate today = businessDates.current();
        if (category == null) {
            throw new IllegalArgumentException("say whether the item is a guarantee or commitment, or another contingent liability");
        }
        String desc = text(description, 5, 200, "describe the item (5 to 200 characters)");
        String party = text(counterparty, 2, 120, "name the counterparty");
        String ref = text(reference, 2, 60, "give the item's reference (contract, guarantee or case number)");
        if (amount == null || amount.signum() <= 0 || amount.scale() > 2) {
            throw new IllegalArgumentException("the amount is above 0 with at most two decimals");
        }
        if (fromDate == null || fromDate.isAfter(today)) {
            throw new IllegalArgumentException("give the date the item started, no later than the business date " + today);
        }
        if (jdbc.sql("SELECT count(*) FROM ledger.off_balance_item WHERE reference = :r AND status IN ('PENDING', 'ACTIVE')")
                .param("r", ref).query(Integer.class).single() > 0) {
            throw new ConflictException("an open item with reference " + ref + " is already registered");
        }
        String currency = jdbc.sql("SELECT base_currency FROM tenancy.tenant").query(String.class).single();
        UUID id = UUID.randomUUID();
        jdbc.sql("""
                INSERT INTO ledger.off_balance_item (tenant_id, item_id, category, description, counterparty, reference, amount, currency,
                    from_date, recorded_by)
                VALUES (tenancy.current_tenant(), :id, :k, :d, :p, :r, :m, :c, :f, :a)
                """).param("id", id).param("k", category.name()).param("d", desc).param("p", party).param("r", ref).param("m", amount)
            .param("c", currency).param("f", fromDate).param("a", actor).update();
        outbox.record(tenantId, "OffBalanceItemRecorded", "off_balance_item", id.toString(),
                "{\"itemId\":\"%s\",\"reference\":\"%s\"}".formatted(id, ref.replace("\"", "")), "off-balance:" + id);
        return item(id);
    }

    @Transactional
    public OffBalanceItemView decideItem(UUID tenantId, UUID itemId, boolean confirm, String reason, String actor) {
        session.bind(tenantId);
        Entry e = lock("ledger.off_balance_item", "item_id", itemId, "off-balance-sheet item");
        decide("ledger.off_balance_item", "item_id", itemId, e, confirm, reason, actor);
        outbox.record(tenantId, confirm ? "OffBalanceItemConfirmed" : "OffBalanceItemRejected", "off_balance_item", itemId.toString(),
                "{\"itemId\":\"%s\"}".formatted(itemId), "off-balance-decision:" + itemId);
        return item(itemId);
    }

    @Transactional
    public OffBalanceItemView endItem(UUID tenantId, UUID itemId, LocalDate lastDay, String reason, String actor) {
        session.bind(tenantId);
        Entry e = lock("ledger.off_balance_item", "item_id", itemId, "off-balance-sheet item");
        end("ledger.off_balance_item", "item_id", itemId, e, lastDay, reason, actor);
        outbox.record(tenantId, "OffBalanceItemEnded", "off_balance_item", itemId.toString(),
                "{\"itemId\":\"%s\",\"lastDay\":\"%s\"}".formatted(itemId, lastDay), "off-balance-end:" + itemId);
        return item(itemId);
    }

    // ------------------------------------------------------------------ Form 8 figures

    /** Form 8 part 2 at a closed date: director and employee loans (outstanding principal), and how many entries wait. */
    BigDecimal[] insiderLoans(UUID tenantId, LocalDate d) {
        BigDecimal[] out = {BigDecimal.ZERO, BigDecimal.ZERO};
        jdbc.sql("SELECT category, outstanding_principal FROM membership.insider_loans(:t, :d)").param("t", tenantId).param("d", d)
            .query((rs, i) -> {
                out["DIRECTOR".equals(rs.getString(1)) ? 0 : 1] = rs.getBigDecimal(2).setScale(2, RoundingMode.HALF_UP);
                return null;
            }).list();
        return out;
    }

    /** Form 8 part 3 at a date: guarantees and commitments, and other contingent liabilities. */
    BigDecimal[] offBalance(UUID tenantId, LocalDate d, String currency) {
        BigDecimal[] out = {BigDecimal.ZERO, BigDecimal.ZERO};
        jdbc.sql("SELECT category, amount FROM ledger.off_balance_totals(:t, :d, :c)").param("t", tenantId).param("d", d)
            .param("c", currency).query((rs, i) -> {
                out["GUARANTEE_COMMITMENT".equals(rs.getString(1)) ? 0 : 1] = rs.getBigDecimal(2);
                return null;
            }).list();
        return out;
    }

    /** Counts used in Form 8's notes: confirmed insiders ever registered and entries waiting for a decision. */
    int[] registerCounts() {
        return jdbc.sql("""
                SELECT (SELECT count(*) FROM membership.insider WHERE status IN ('ACTIVE', 'ENDED')),
                       (SELECT count(*) FROM membership.insider WHERE status = 'PENDING'),
                       (SELECT count(*) FROM ledger.off_balance_item WHERE status = 'PENDING')
                """).query((rs, i) -> new int[] {rs.getInt(1), rs.getInt(2), rs.getInt(3)}).single();
    }

    // ------------------------------------------------------------------ shared life of an entry

    private record Entry(String status, String recordedBy, LocalDate fromDate) { }

    private Entry lock(String table, String idColumn, UUID id, String what) {
        return jdbc.sql("SELECT status, recorded_by, from_date FROM " + table + " WHERE " + idColumn + " = :id FOR UPDATE")
            .param("id", id).query((rs, i) -> new Entry(rs.getString(1), rs.getString(2), rs.getObject(3, LocalDate.class)))
            .optional().orElseThrow(() -> new NotFoundException(what + " not found"));
    }

    private void decide(String table, String idColumn, UUID id, Entry e, boolean confirm, String reason, String actor) {
        if (!"PENDING".equals(e.status())) {
            throw new ConflictException("this entry is already " + e.status());
        }
        if (e.recordedBy().equals(actor)) {
            throw new AccessDeniedException("the person who recorded an entry cannot confirm or reject it");
        }
        String why = reason == null || reason.isBlank() ? null : reason.strip();
        if (!confirm && (why == null || why.length() < 3)) {
            throw new IllegalArgumentException("give a reason for rejecting it");
        }
        jdbc.sql("UPDATE " + table + " SET status = :s, decided_by = :a, decision_reason = :r WHERE " + idColumn + " = :id")
            .param("s", confirm ? "ACTIVE" : "REJECTED").param("a", actor).param("r", why).param("id", id).update();
    }

    private void end(String table, String idColumn, UUID id, Entry e, LocalDate lastDay, String reason, String actor) {
        if (!"ACTIVE".equals(e.status())) {
            throw new ConflictException("only a confirmed entry is ended; this one is " + e.status());
        }
        LocalDate today = businessDates.current();
        if (lastDay == null || lastDay.isBefore(e.fromDate()) || lastDay.isAfter(today)) {
            throw new IllegalArgumentException("the last day is between " + e.fromDate() + " and the business date " + today);
        }
        String why = text(reason, 3, 300, "give a reason for ending it");
        jdbc.sql("UPDATE " + table + " SET status = 'ENDED', ended_by = :a, last_day = :d, end_reason = :r WHERE " + idColumn + " = :id")
            .param("a", actor).param("d", lastDay).param("r", why).param("id", id).update();
    }

    private static String text(String v, int min, int max, String message) {
        String s = v == null ? "" : v.strip();
        if (s.length() < min || s.length() > max) {
            throw new IllegalArgumentException(message);
        }
        return s;
    }

    private InsiderView insider(UUID id) {
        return insidersWhere("i.insider_id = :id", id).stream().findFirst().orElseThrow(() -> new NotFoundException("insider entry not found"));
    }

    private List<InsiderView> insidersWhere(String where, UUID id) {
        LocalDate asOf = jdbc.sql("""
                SELECT max(r.business_date) FROM ledger.eod_run r WHERE r.status = 'COMPLETED'
                """).query(LocalDate.class).optional().orElse(null);
        return jdbc.sql("""
                SELECT i.insider_id, c.customer_number, concat_ws(' ', c.first_name, c.last_name), i.category, i.position, i.reason,
                       i.from_date, i.status, i.recorded_by, i.recorded_at, i.decided_by, i.decision_reason, i.ended_by, i.last_day,
                       i.end_reason,
                       (SELECT count(*) FROM lending.loan l JOIN lending.arrears_snapshot s ON s.tenant_id = l.tenant_id
                               AND s.loan_id = l.loan_id AND s.as_of = CAST(:asOf AS date) AND s.outstanding_principal > 0
                         WHERE l.customer_id = i.customer_id),
                       (SELECT COALESCE(sum(s.outstanding_principal), 0) FROM lending.loan l JOIN lending.arrears_snapshot s
                               ON s.tenant_id = l.tenant_id AND s.loan_id = l.loan_id AND s.as_of = CAST(:asOf AS date)
                         WHERE l.customer_id = i.customer_id),
                       (SELECT count(*) FROM lending.loan_guarantee g WHERE g.guarantor_customer_id = i.customer_id AND g.status = 'PLEDGED'),
                       i.staff_login
                  FROM membership.insider i JOIN customer.customer c ON c.tenant_id = i.tenant_id AND c.customer_id = i.customer_id
                 WHERE %s
                 ORDER BY CASE i.status WHEN 'PENDING' THEN 0 WHEN 'ACTIVE' THEN 1 ELSE 2 END, i.category, c.customer_number
                 LIMIT 500
                """.formatted(where)).param("id", id).param("asOf", asOf)
            .query((rs, i) -> new InsiderView(rs.getObject(1, UUID.class), rs.getString(2), rs.getString(3),
                    InsiderCategory.valueOf(rs.getString(4)), rs.getString(5), rs.getString(6), rs.getObject(7, LocalDate.class),
                    rs.getString(8), rs.getString(9), rs.getObject(10, OffsetDateTime.class), rs.getString(11), rs.getString(12),
                    rs.getString(13), rs.getObject(14, LocalDate.class), rs.getString(15), rs.getInt(16),
                    rs.getBigDecimal(17).setScale(2, RoundingMode.HALF_UP).toPlainString(), asOf, rs.getInt(18), rs.getString(19)))
            .list();
    }

    private OffBalanceItemView item(UUID id) {
        return itemsWhere("item_id = :id", id).stream().findFirst()
            .orElseThrow(() -> new NotFoundException("off-balance-sheet item not found"));
    }

    private List<OffBalanceItemView> itemsWhere(String where, UUID id) {
        return jdbc.sql("""
                SELECT item_id, category, description, counterparty, reference, amount, currency, from_date, status, recorded_by,
                       recorded_at, decided_by, decision_reason, ended_by, last_day, end_reason
                  FROM ledger.off_balance_item WHERE %s
                 ORDER BY CASE status WHEN 'PENDING' THEN 0 WHEN 'ACTIVE' THEN 1 ELSE 2 END, from_date DESC, reference
                 LIMIT 500
                """.formatted(where)).param("id", id)
            .query((rs, i) -> new OffBalanceItemView(rs.getObject(1, UUID.class), OffBalanceCategory.valueOf(rs.getString(2)),
                    rs.getString(3), rs.getString(4), rs.getString(5), rs.getBigDecimal(6).toPlainString(), rs.getString(7),
                    rs.getObject(8, LocalDate.class), rs.getString(9), rs.getString(10), rs.getObject(11, OffsetDateTime.class),
                    rs.getString(12), rs.getString(13), rs.getString(14), rs.getObject(15, LocalDate.class), rs.getString(16)))
            .list();
    }
}
