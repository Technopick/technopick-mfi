package ke.co.technopick.mfi.core.savings.api;

import jakarta.validation.Valid;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;
import jakarta.validation.constraints.Size;
import java.util.List;
import java.util.UUID;
import ke.co.technopick.mfi.core.identity.api.CurrentCaller;
import ke.co.technopick.mfi.core.savings.application.AccountClosureService;
import ke.co.technopick.mfi.core.savings.application.AccountClosureService.ClosureQuote;
import ke.co.technopick.mfi.core.savings.application.AccountClosureService.ClosureView;
import ke.co.technopick.mfi.core.savings.application.AccountClosureService.Method;
import org.springframework.security.access.prepost.PreAuthorize;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

/**
 * Closing one savings account while the member stays (ADR-0057): staff ask; a branch manager or supervisor who did not
 * ask approves, paying the balance and interest less tax into another of the member's accounts or in cash.
 */
@RestController
@RequestMapping(path = "/api/v1/savings", produces = "application/json")
public class AccountClosureController {

    public record ClosureRequest(@NotBlank @Size(max = 80) String idempotencyKey, @NotBlank @Size(max = 34) String accountNumber,
                                 @NotBlank @Size(min = 3, max = 300) String reason, @NotNull Method payoutMethod,
                                 @Size(max = 34) String payoutAccountNumber) { }

    public record ClosureDecision(@NotBlank @Size(min = 3, max = 300) String reason) { }

    private final AccountClosureService service;
    private final CurrentCaller caller;

    public AccountClosureController(AccountClosureService service, CurrentCaller caller) {
        this.service = service;
        this.caller = caller;
    }

    @GetMapping("/accounts/{accountNumber}/closure-quote")
    @PreAuthorize("hasAnyRole('TELLER', 'BRANCH_MANAGER', 'SUPERVISOR')")
    public ClosureQuote quote(@PathVariable @Size(max = 34) String accountNumber) {
        return service.quote(caller.tenantId(), accountNumber);
    }

    @PostMapping("/account-closures")
    @PreAuthorize("hasAnyRole('TELLER', 'BRANCH_MANAGER', 'SUPERVISOR')")
    public ClosureView request(@Valid @RequestBody ClosureRequest r) {
        return service.request(caller.tenantId(), r.idempotencyKey(), r.accountNumber(), r.reason(), r.payoutMethod(),
                r.payoutAccountNumber(), caller.actor());
    }

    @GetMapping("/account-closures")
    @PreAuthorize("hasAnyRole('TELLER', 'BRANCH_MANAGER', 'SUPERVISOR')")
    public List<ClosureView> closures(@RequestParam(required = false) @Pattern(regexp = "REQUESTED|APPROVED|REJECTED|CANCELLED")
                                      String status) {
        return service.closures(caller.tenantId(), status);
    }

    @GetMapping("/account-closures/{closureId}")
    @PreAuthorize("hasAnyRole('TELLER', 'BRANCH_MANAGER', 'SUPERVISOR')")
    public ClosureView closure(@PathVariable UUID closureId) {
        return service.closure(caller.tenantId(), closureId);
    }

    @PostMapping("/account-closures/{closureId}/approve")
    @PreAuthorize("hasAnyRole('BRANCH_MANAGER', 'SUPERVISOR')")
    public ClosureView approve(@PathVariable UUID closureId) {
        return service.approve(caller.tenantId(), closureId, caller.actor());
    }

    @PostMapping("/account-closures/{closureId}/reject")
    @PreAuthorize("hasAnyRole('BRANCH_MANAGER', 'SUPERVISOR')")
    public ClosureView reject(@PathVariable UUID closureId, @Valid @RequestBody ClosureDecision d) {
        return service.end(caller.tenantId(), closureId, true, d.reason(), caller.actor());
    }

    @PostMapping("/account-closures/{closureId}/cancel")
    @PreAuthorize("hasAnyRole('TELLER', 'BRANCH_MANAGER', 'SUPERVISOR')")
    public ClosureView cancel(@PathVariable UUID closureId, @Valid @RequestBody ClosureDecision d) {
        return service.end(caller.tenantId(), closureId, false, d.reason(), caller.actor());
    }
}
