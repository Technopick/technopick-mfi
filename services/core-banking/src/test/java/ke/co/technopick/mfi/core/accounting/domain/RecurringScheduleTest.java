package ke.co.technopick.mfi.core.accounting.domain;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.time.LocalDate;
import java.util.List;
import java.util.Optional;
import org.junit.jupiter.api.Test;

class RecurringScheduleTest {

    private static LocalDate d(String s) {
        return LocalDate.parse(s);
    }

    @Test
    void monthEndAccrualFallsOnEachMonthsLastDay() {
        RecurringSchedule s = new RecurringSchedule(d("2026-12-12"), 1, 31, null);
        assertEquals(List.of(d("2026-12-31"), d("2027-01-31"), d("2027-02-28"), d("2027-03-31")), s.upcoming(d("2026-12-12"), 4));
        assertTrue(s.isDue(d("2027-02-28")));
        assertFalse(s.isDue(d("2027-02-27")));
    }

    @Test
    void anOccurrenceBeforeTheStartIsSkipped() {
        RecurringSchedule s = new RecurringSchedule(d("2026-12-20"), 1, 15, null);
        assertEquals(Optional.of(d("2027-01-15")), s.next(d("2026-12-20")));
        assertFalse(s.isDue(d("2026-12-15")));
    }

    @Test
    void quarterlyCountsFromTheStartMonthAndStopsAtTheEnd() {
        RecurringSchedule s = new RecurringSchedule(d("2026-01-15"), 3, 15, d("2026-10-14"));
        assertEquals(List.of(d("2026-04-15"), d("2026-07-15")), s.upcoming(d("2026-02-01"), 10));
        assertFalse(s.isDue(d("2026-05-15")));
        assertFalse(s.isDue(d("2026-10-15")));
        assertEquals(Optional.empty(), s.next(d("2026-07-16")));
    }

    @Test
    void refusesBadSchedules() {
        assertThrows(IllegalArgumentException.class, () -> new RecurringSchedule(d("2026-01-01"), 2, 1, null));
        assertThrows(IllegalArgumentException.class, () -> new RecurringSchedule(d("2026-01-01"), 1, 32, null));
        assertThrows(IllegalArgumentException.class, () -> new RecurringSchedule(d("2026-01-01"), 1, 1, d("2025-12-31")));
    }
}
