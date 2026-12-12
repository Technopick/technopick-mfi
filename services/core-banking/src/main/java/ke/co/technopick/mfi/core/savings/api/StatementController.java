package ke.co.technopick.mfi.core.savings.api;

import ke.co.technopick.mfi.core.identity.api.CurrentCaller;
import ke.co.technopick.mfi.core.savings.application.StatementPdfService;
import ke.co.technopick.mfi.core.savings.application.StatementPdfService.StatementIssue;
import org.springframework.security.access.prepost.PreAuthorize;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

/**
 * The register of issued PDF statements (ADR-0060): look one up by the reference printed on it, or check that a file
 * someone was given is an unaltered copy of a statement issued here.
 */
@RestController
@RequestMapping(path = "/api/v1/savings/statements", produces = "application/json")
public class StatementController {

    private final StatementPdfService service;
    private final CurrentCaller caller;

    public StatementController(StatementPdfService service, CurrentCaller caller) {
        this.service = service;
        this.caller = caller;
    }

    @GetMapping("/{reference}")
    @PreAuthorize("hasAnyRole('TELLER', 'LOAN_OFFICER', 'OPERATIONS', 'BRANCH_MANAGER', 'SUPERVISOR')")
    public StatementIssue byReference(@PathVariable String reference) {
        return service.byReference(caller.tenantId(), reference);
    }

    @PostMapping(path = "/verify", consumes = "application/pdf")
    @PreAuthorize("hasAnyRole('TELLER', 'LOAN_OFFICER', 'OPERATIONS', 'BRANCH_MANAGER', 'SUPERVISOR')")
    public StatementIssue verify(@RequestBody byte[] pdf) {
        return service.verify(caller.tenantId(), pdf);
    }
}
