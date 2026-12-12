package ke.co.technopick.mfi.core.accounting.domain;

import java.time.LocalDate;
import java.time.YearMonth;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;
import java.util.Set;

/**
 * When a recurring journal falls due (ADR-0065): every 1, 3, 6 or 12 months counted from the start month,
 * on a day of the month clamped to the month's last day, from the start date to an optional end date.
 * The database's {@code ledger.recurring_due} applies the same rule.
 */
public record RecurringSchedule(LocalDate start, int intervalMonths, int dayOfMonth, LocalDate end) {

    public static final Set<Integer> INTERVALS = Set.of(1, 3, 6, 12);

    public RecurringSchedule {
        if (start == null) {
            throw new IllegalArgumentException("a schedule needs a start date");
        }
        if (!INTERVALS.contains(intervalMonths)) {
            throw new IllegalArgumentException("the interval is 1, 3, 6 or 12 months");
        }
        if (dayOfMonth < 1 || dayOfMonth > 31) {
            throw new IllegalArgumentException("the day of the month is 1 to 31 (31 means the last day)");
        }
        if (end != null && end.isBefore(start)) {
            throw new IllegalArgumentException("the end date is before the start date");
        }
    }

    public boolean isDue(LocalDate d) {
        if (d.isBefore(start) || (end != null && d.isAfter(end))) {
            return false;
        }
        long months = monthIndex(YearMonth.from(d)) - monthIndex(YearMonth.from(start));
        return months % intervalMonths == 0 && d.equals(occurrenceIn(YearMonth.from(d)));
    }

    /** The first occurrence on or after {@code from}, if any. */
    public Optional<LocalDate> next(LocalDate from) {
        return upcoming(from, 1).stream().findFirst();
    }

    /** Up to {@code count} occurrences on or after {@code from}. */
    public List<LocalDate> upcoming(LocalDate from, int count) {
        List<LocalDate> out = new ArrayList<>();
        YearMonth m = YearMonth.from(start);
        while (out.size() < count) {
            LocalDate d = occurrenceIn(m);
            if (end != null && d.isAfter(end)) {
                break;
            }
            if (!d.isBefore(start) && !d.isBefore(from)) {
                out.add(d);
            }
            m = m.plusMonths(intervalMonths);
        }
        return out;
    }

    private LocalDate occurrenceIn(YearMonth m) {
        return m.atDay(Math.min(dayOfMonth, m.lengthOfMonth()));
    }

    private static long monthIndex(YearMonth m) {
        return m.getYear() * 12L + m.getMonthValue();
    }
}
