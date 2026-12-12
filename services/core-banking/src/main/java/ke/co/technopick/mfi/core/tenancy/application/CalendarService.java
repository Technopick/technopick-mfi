package ke.co.technopick.mfi.core.tenancy.application;

import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.util.List;
import java.util.UUID;
import ke.co.technopick.mfi.core.common.ConflictException;
import ke.co.technopick.mfi.core.common.NotFoundException;
import ke.co.technopick.mfi.core.tenancy.persistence.BusinessDates;
import ke.co.technopick.mfi.core.tenancy.persistence.TenantSession;
import org.springframework.dao.DuplicateKeyException;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * The institution's calendar of closed days (ADR-0058): public holidays, and whether Saturdays and Sundays are closed.
 * An installment due on a closed day may be paid on the next open day without penalty, arrears or a missed-payment
 * message. Holidays are added or removed only for dates after the business date (V51).
 */
@Service
public class CalendarService {

    public record Holiday(UUID holidayId, LocalDate date, String name, String addedBy, OffsetDateTime addedAt, String removedBy,
                          OffsetDateTime removedAt, String removalReason) { }

    public record Calendar(LocalDate businessDate, boolean saturdayClosed, boolean sundayClosed, String settingsUpdatedBy,
                           LocalDate nextBusinessDay, List<Holiday> holidays) { }

    private final JdbcClient jdbc;
    private final TenantSession session;
    private final BusinessDates businessDates;

    public CalendarService(JdbcClient jdbc, TenantSession session, BusinessDates businessDates) {
        this.jdbc = jdbc;
        this.session = session;
        this.businessDates = businessDates;
    }

    /** Settings and holidays from 60 days before the business date onwards, removed ones included. */
    @Transactional(readOnly = true)
    public Calendar calendar(UUID tenantId) {
        session.bind(tenantId);
        LocalDate today = businessDates.current();
        record Settings(boolean sat, boolean sun, String by) { }
        Settings s = jdbc.sql("SELECT saturday_closed, sunday_closed, updated_by FROM tenancy.calendar_settings")
            .query((rs, i) -> new Settings(rs.getBoolean(1), rs.getBoolean(2), rs.getString(3))).optional()
            .orElse(new Settings(false, false, null));
        List<Holiday> holidays = jdbc.sql("""
                SELECT holiday_id, holiday_date, name, added_by, added_at, removed_by, removed_at, removal_reason
                  FROM tenancy.holiday WHERE holiday_date >= :from ORDER BY holiday_date, added_at
                """).param("from", today.minusDays(60))
            .query((rs, i) -> new Holiday(rs.getObject(1, UUID.class), rs.getObject(2, LocalDate.class), rs.getString(3),
                    rs.getString(4), rs.getObject(5, OffsetDateTime.class), rs.getString(6), rs.getObject(7, OffsetDateTime.class),
                    rs.getString(8)))
            .list();
        LocalDate next = jdbc.sql("SELECT tenancy.next_business_day(tenancy.current_tenant(), :d)").param("d", today.plusDays(1))
            .query(LocalDate.class).single();
        return new Calendar(today, s.sat(), s.sun(), s.by(), next, holidays);
    }

    @Transactional
    public Holiday add(UUID tenantId, LocalDate date, String name, String actor) {
        session.bind(tenantId);
        LocalDate today = businessDates.current();
        if (!date.isAfter(today) || date.isAfter(today.plusDays(731))) {
            throw new IllegalArgumentException("holidays are added for dates after the business date " + today + " and within two years");
        }
        if (name == null || name.strip().length() < 3) {
            throw new IllegalArgumentException("name the holiday");
        }
        UUID id = UUID.randomUUID();
        try {
            jdbc.sql("INSERT INTO tenancy.holiday (tenant_id, holiday_id, holiday_date, name, added_by) "
                    + "VALUES (tenancy.current_tenant(), :id, :d, :n, :a)")
                .param("id", id).param("d", date).param("n", name.strip()).param("a", actor).update();
        } catch (DuplicateKeyException e) {
            throw new ConflictException(date + " is already a holiday");
        }
        return holiday(id);
    }

    @Transactional
    public Holiday remove(UUID tenantId, UUID holidayId, String reason, String actor) {
        session.bind(tenantId);
        Holiday h = holiday(holidayId);
        if (h.removedAt() != null) {
            throw new ConflictException("the holiday was already removed");
        }
        if (!h.date().isAfter(businessDates.current())) {
            throw new ConflictException(h.date() + " has already been reached; past holidays stay as they were");
        }
        if (reason == null || reason.strip().length() < 3) {
            throw new IllegalArgumentException("say why the holiday is removed");
        }
        jdbc.sql("UPDATE tenancy.holiday SET removed_by = :a, removed_at = clock_timestamp(), removal_reason = :r WHERE holiday_id = :id")
            .param("a", actor).param("r", reason.strip()).param("id", holidayId).update();
        return holiday(holidayId);
    }

    /** Whether Saturdays and Sundays are closed; applies from the next end of day. */
    @Transactional
    public Calendar settings(UUID tenantId, boolean saturdayClosed, boolean sundayClosed, String actor) {
        session.bind(tenantId);
        jdbc.sql("""
                INSERT INTO tenancy.calendar_settings (tenant_id, saturday_closed, sunday_closed, updated_by)
                VALUES (tenancy.current_tenant(), :sat, :sun, :a)
                ON CONFLICT (tenant_id) DO UPDATE SET saturday_closed = EXCLUDED.saturday_closed,
                    sunday_closed = EXCLUDED.sunday_closed, updated_by = EXCLUDED.updated_by, updated_at = clock_timestamp()
                """).param("sat", saturdayClosed).param("sun", sundayClosed).param("a", actor).update();
        return calendar(tenantId);
    }

    private Holiday holiday(UUID id) {
        return jdbc.sql("""
                SELECT holiday_id, holiday_date, name, added_by, added_at, removed_by, removed_at, removal_reason
                  FROM tenancy.holiday WHERE holiday_id = :id
                """).param("id", id)
            .query((rs, i) -> new Holiday(rs.getObject(1, UUID.class), rs.getObject(2, LocalDate.class), rs.getString(3),
                    rs.getString(4), rs.getObject(5, OffsetDateTime.class), rs.getString(6), rs.getObject(7, OffsetDateTime.class),
                    rs.getString(8)))
            .optional().orElseThrow(() -> new NotFoundException("holiday not found"));
    }
}
