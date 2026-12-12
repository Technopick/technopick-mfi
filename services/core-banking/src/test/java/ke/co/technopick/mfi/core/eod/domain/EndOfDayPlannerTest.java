package ke.co.technopick.mfi.core.eod.domain;

import static ke.co.technopick.mfi.core.lending.domain.LoanFixtures.kes;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.math.RoundingMode;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import ke.co.technopick.mfi.canonical.Money;
import ke.co.technopick.mfi.core.accounting.domain.JournalEntry;
import ke.co.technopick.mfi.core.collections.domain.ArrearsCalculator;
import ke.co.technopick.mfi.core.eod.domain.EndOfDayPlanner.InstallmentState;
import ke.co.technopick.mfi.core.eod.domain.EndOfDayPlanner.Plan;
import ke.co.technopick.mfi.core.lending.domain.DueComponent;
import ke.co.technopick.mfi.core.lending.domain.InstallmentDue;
import ke.co.technopick.mfi.core.lending.domain.LoanFixtures;
import ke.co.technopick.mfi.core.lending.domain.PenaltyRule;
import org.junit.jupiter.api.Test;

/** First two installments of the design example loan, disbursed 2026-11-18, no payments made. */
class EndOfDayPlannerTest {

    private static final LocalDate DISBURSED = LocalDate.of(2026, 11, 18);
    private static final LocalDate DUE1 = LocalDate.of(2026, 12, 18);
    private static final LocalDate DUE2 = LocalDate.of(2027, 1, 18);
    private static final PenaltyRule FLAT_200 = new PenaltyRule(PenaltyRule.Method.FLAT_ONCE, 3, kes("200"), null,
            null, RoundingMode.HALF_EVEN);

    private static List<InstallmentState> state(Map<Integer, Money> accrued, Map<Integer, Money> penalties) {
        return List.of(
                new InstallmentState(new InstallmentDue(1, DUE1, Map.of(DueComponent.PRINCIPAL, kes("7455.96"),
                        DueComponent.INTEREST, kes("2000.00"))), DISBURSED, kes("2000.00"),
                        accrued.getOrDefault(1, kes("0")), penalties.getOrDefault(1, kes("0"))),
                new InstallmentState(new InstallmentDue(2, DUE2, Map.of(DueComponent.PRINCIPAL, kes("7605.08"),
                        DueComponent.INTEREST, kes("1850.88"))), DUE1, kes("1850.88"),
                        accrued.getOrDefault(2, kes("0")), penalties.getOrDefault(2, kes("0"))));
    }

    @Test
    void firstDayAccruesOnlyTheCurrentPeriod() {
        Plan p = EndOfDayPlanner.plan(LoanFixtures.context(), DISBURSED.plusDays(1), state(Map.of(), Map.of()),
                FLAT_200, kes("0"), "eod-2026-11-19");
        assertEquals(1, p.accruals().size());
        assertEquals(kes("66.67"), p.accruals().get(0).amount());
        assertEquals("loan:" + LoanFixtures.LOAN + ":ACCRUE:2026-11-19", p.accrualEntry().idempotencyKey());
        assertTrue(p.penaltyEntries().isEmpty());
        assertEquals(0, p.arrears().daysPastDue());
    }

    /** Runs EOD every day from disbursement to 2027-01-20, feeding each plan back as state. */
    @Test
    void sixtyThreeDaysOfEodWithoutPayment() {
        Map<Integer, Money> accrued = new HashMap<>();
        Map<Integer, Money> penalties = new HashMap<>();
        Set<String> keys = new HashSet<>();
        List<LocalDate> penaltyDates = new ArrayList<>();
        Plan last = null;
        for (LocalDate d = DISBURSED.plusDays(1); !d.isAfter(LocalDate.of(2027, 1, 20)); d = d.plusDays(1)) {
            last = EndOfDayPlanner.plan(LoanFixtures.context(), d, state(accrued, penalties), FLAT_200, kes("0"), "eod");
            last.accruals().forEach(a -> accrued.merge(a.installmentNumber(), a.amount(), Money::plus));
            for (EndOfDayPlanner.InstallmentAmount pen : last.penalties()) {
                penalties.merge(pen.installmentNumber(), pen.amount(), Money::plus);
            }
            if (!last.penalties().isEmpty()) {
                penaltyDates.add(d);
            }
            if (last.accrualEntry() != null) {
                assertTrue(keys.add(last.accrualEntry().idempotencyKey()), "unique accrual key per day");
            }
            for (JournalEntry e : last.penaltyEntries()) {
                assertTrue(keys.add(e.idempotencyKey()), "unique penalty key");
            }
        }
        assertEquals(kes("2000.00"), accrued.get(1));
        assertEquals(kes("1850.88"), accrued.get(2));
        assertEquals(kes("200"), penalties.get(1));
        assertNull(penalties.get(2)); // due 2027-01-18, grace runs to 2027-01-21
        assertEquals(List.of(LocalDate.of(2026, 12, 22)), penaltyDates);
        assertEquals(33, last.arrears().daysPastDue());
        assertEquals(ArrearsCalculator.Bucket.DPD_31_60, last.arrears().bucket());
        assertEquals(kes("18911.92"), last.arrears().arrearsAmount());
    }

    /**
     * Installment 1 falls due on Friday 18 Dec, a holiday in this example, with Saturday and Sunday closed: it may be
     * paid on Monday 21 Dec. Arrears start on the 22nd and the 3 grace days run from the 21st (ADR-0058); interest
     * still accrues to the contractual due date.
     */
    @Test
    void anInstallmentDueOnAClosedDayMayBePaidOnTheNextOpenDay() {
        LocalDate monday = LocalDate.of(2026, 12, 21);
        java.util.function.UnaryOperator<LocalDate> payBy = d -> d.equals(DUE1) ? monday : d;
        Map<Integer, Money> accrued = new HashMap<>();
        Map<Integer, Money> penalties = new HashMap<>();
        List<LocalDate> penaltyDates = new ArrayList<>();
        Map<LocalDate, Long> dpd = new HashMap<>();
        for (LocalDate d = DISBURSED.plusDays(1); !d.isAfter(LocalDate.of(2026, 12, 28)); d = d.plusDays(1)) {
            Plan p = EndOfDayPlanner.plan(LoanFixtures.context(), d, state(accrued, penalties), FLAT_200, kes("0"), "eod", payBy);
            p.accruals().forEach(a -> accrued.merge(a.installmentNumber(), a.amount(), Money::plus));
            p.penalties().forEach(pen -> penalties.merge(pen.installmentNumber(), pen.amount(), Money::plus));
            if (!p.penalties().isEmpty()) {
                penaltyDates.add(d);
            }
            dpd.put(d, p.arrears().daysPastDue());
        }
        assertEquals(kes("2000.00"), accrued.get(1), "interest accrues to the contractual due date");
        assertEquals(0L, dpd.get(DUE1));
        assertEquals(0L, dpd.get(monday));
        assertEquals(1L, dpd.get(monday.plusDays(1)));
        assertEquals(List.of(LocalDate.of(2026, 12, 25)), penaltyDates, "grace counted from Monday, not Friday");
    }

    @Test
    void replanningTheSameDateAfterPostingIsANoOp() {
        LocalDate d = DISBURSED.plusDays(10);
        Plan first = EndOfDayPlanner.plan(LoanFixtures.context(), d, state(Map.of(), Map.of()), FLAT_200, kes("0"), "c");
        Plan again = EndOfDayPlanner.plan(LoanFixtures.context(), d,
                state(Map.of(1, first.accruals().get(0).amount()), Map.of()), FLAT_200, kes("0"), "c");
        assertNull(again.accrualEntry());
        assertTrue(again.accruals().isEmpty());
    }

    /**
     * The customer pays 1,000 of installment 1's interest on day 5, before it has accrued.
     * Repayment takes the unaccrued part straight to income; EOD must then post only what goes
     * beyond the paid amount, so income over the period is exactly the scheduled 2,000.00.
     */
    @Test
    void interestPaidBeforeAccrualIsNotRecognisedTwice() {
        Money accrued = kes("0");
        Money posted = kes("0");
        Money recognisedAtRepayment = kes("0");
        Money paid = kes("0");
        for (LocalDate d = DISBURSED.plusDays(1); !d.isAfter(DUE1); d = d.plusDays(1)) {
            if (d.equals(DISBURSED.plusDays(5))) {
                paid = kes("1000.00");
                recognisedAtRepayment = paid.minus(accrued); // what LoanRepaymentService credits to income
            }
            InstallmentState one = new InstallmentState(new InstallmentDue(1, DUE1, Map.of(DueComponent.PRINCIPAL,
                    kes("7455.96"), DueComponent.INTEREST, kes("2000.00").minus(paid))), DISBURSED, kes("2000.00"), accrued,
                    kes("0"), paid);
            Plan p = EndOfDayPlanner.plan(LoanFixtures.context(), d, List.of(one), PenaltyRule.none(), kes("0"), "c");
            for (EndOfDayPlanner.Accrual a : p.accruals()) {
                accrued = accrued.plus(a.amount());
                posted = posted.plus(a.toPost());
                assertTrue(!a.toPost().isNegative() && !a.recognizedEarlier().isNegative());
            }
            Money entry = p.accrualEntry() == null ? kes("0") : p.accrualEntry().lines().get(0).amount();
            assertEquals(p.accruals().stream().map(EndOfDayPlanner.Accrual::toPost).reduce(kes("0"), Money::plus), entry);
        }
        assertEquals(kes("2000.00"), accrued);
        assertEquals(kes("2000.00"), posted.plus(recognisedAtRepayment));
    }
}
