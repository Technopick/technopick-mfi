package ke.co.technopick.mfi.core.accounting.api;

import jakarta.validation.Valid;
import jakarta.validation.constraints.Max;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import java.math.BigDecimal;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;
import ke.co.technopick.mfi.core.accounting.api.FinanceController.JournalLineRequest;
import ke.co.technopick.mfi.core.accounting.application.ManualJournalService.LineInput;
import ke.co.technopick.mfi.core.accounting.application.RecurringJournalService;
import ke.co.technopick.mfi.core.accounting.application.RecurringJournalService.RecurringJournalView;
import ke.co.technopick.mfi.core.accounting.application.RecurringJournalService.ScheduledJournalFailure;
import ke.co.technopick.mfi.core.identity.api.CurrentCaller;
import org.springframework.security.access.prepost.PreAuthorize;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

/**
 * Recurring journals (ADR-0065). FINANCE proposes a template; FINANCE or SUPERVISOR - never the proposer -
 * activates or rejects it, and either can end an active one. End of day posts each occurrence and each
 * reversal; what could not be posted is listed under scheduled-journal-failures.
 */
@RestController
@RequestMapping(path = "/api/v1/accounting", produces = "application/json")
public class RecurringJournalController {

    public record RecurringJournalRequest(@NotBlank @Size(max = 80) String idempotencyKey,
                                          @NotBlank @Size(min = 10, max = 300) String narrative,
                                          @NotNull Integer intervalMonths,
                                          @NotNull @Min(1) @Max(31) Integer dayOfMonth,
                                          @NotNull LocalDate startDate, LocalDate endDate, boolean reverseNextDay,
                                          @NotNull @Size(min = 2, max = 50) List<@Valid JournalLineRequest> lines) { }

    public record RecurringJournalReason(@Size(max = 300) String reason) { }

    private final RecurringJournalService recurring;
    private final CurrentCaller caller;

    public RecurringJournalController(RecurringJournalService recurring, CurrentCaller caller) {
        this.recurring = recurring;
        this.caller = caller;
    }

    @PostMapping("/recurring-journals")
    @PreAuthorize("hasRole('FINANCE')")
    public RecurringJournalView propose(@Valid @RequestBody RecurringJournalRequest r) {
        return recurring.propose(caller.tenantId(), r.idempotencyKey(), r.narrative(), r.intervalMonths(), r.dayOfMonth(),
                r.startDate(), r.endDate(), r.reverseNextDay(),
                r.lines().stream().map(l -> new LineInput(l.accountCode().strip(), l.side(), new BigDecimal(l.amount()),
                        l.branchCode().strip(), l.narrative())).toList(),
                caller.actor());
    }

    @GetMapping("/recurring-journals")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR', 'OPERATIONS')")
    public List<RecurringJournalView> list() {
        return recurring.list(caller.tenantId());
    }

    @PostMapping("/recurring-journals/{recurringId}/activate")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public RecurringJournalView activate(@PathVariable UUID recurringId, @Valid @RequestBody(required = false) RecurringJournalReason r) {
        return recurring.decide(caller.tenantId(), recurringId, true, r == null ? null : r.reason(), caller.actor());
    }

    @PostMapping("/recurring-journals/{recurringId}/reject")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public RecurringJournalView reject(@PathVariable UUID recurringId, @Valid @RequestBody RecurringJournalReason r) {
        return recurring.decide(caller.tenantId(), recurringId, false, r.reason(), caller.actor());
    }

    @PostMapping("/recurring-journals/{recurringId}/end")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public RecurringJournalView end(@PathVariable UUID recurringId, @Valid @RequestBody RecurringJournalReason r) {
        return recurring.end(caller.tenantId(), recurringId, r.reason(), caller.actor());
    }

    @GetMapping("/scheduled-journal-failures")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR', 'OPERATIONS')")
    public List<ScheduledJournalFailure> failures() {
        return recurring.failures(caller.tenantId());
    }
}
