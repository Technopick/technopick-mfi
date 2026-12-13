package ke.co.technopick.mfi.core.savings.api;

import jakarta.validation.Valid;
import jakarta.validation.constraints.Size;
import java.util.List;
import ke.co.technopick.mfi.core.identity.api.CurrentCaller;
import ke.co.technopick.mfi.core.savings.application.BranchBankService;
import ke.co.technopick.mfi.core.savings.application.BranchBankService.BranchBankAccountView;
import ke.co.technopick.mfi.core.savings.application.BranchBankService.BranchBankChange;
import org.springframework.security.access.prepost.PreAuthorize;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

/**
 * A bank account per branch for cash orders and closure bank payouts (ADR-0078). Finance sets it; without one a branch
 * uses the institution's accounts.
 */
@RestController
@RequestMapping(path = "/api/v1/savings", produces = "application/json")
public class BranchBankController {

    /** The branch's own bank account; empty or null returns the branch to the institution's accounts. */
    public record BranchBankAccountRequest(@Size(max = 40) String bankAccount) { }

    private final BranchBankService service;
    private final CurrentCaller caller;

    public BranchBankController(BranchBankService service, CurrentCaller caller) {
        this.service = service;
        this.caller = caller;
    }

    @GetMapping("/branch-bank-accounts")
    @PreAuthorize("hasAnyRole('FINANCE', 'OPERATIONS', 'SUPERVISOR', 'BRANCH_MANAGER')")
    public List<BranchBankAccountView> branches() {
        return service.branches(caller.tenantId());
    }

    @PutMapping(path = "/branch-bank-accounts/{branchCode}", consumes = "application/json")
    @PreAuthorize("hasRole('FINANCE')")
    public BranchBankAccountView set(@PathVariable String branchCode, @Valid @RequestBody BranchBankAccountRequest r) {
        return service.set(caller.tenantId(), branchCode, r.bankAccount(), caller.actor());
    }

    @GetMapping("/branch-bank-accounts/history")
    @PreAuthorize("hasAnyRole('FINANCE', 'OPERATIONS', 'SUPERVISOR', 'BRANCH_MANAGER')")
    public List<BranchBankChange> history() {
        return service.history(caller.tenantId());
    }
}
