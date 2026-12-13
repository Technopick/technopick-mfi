package ke.co.technopick.mfi.core.regulatory.api;

import jakarta.validation.Valid;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import java.time.LocalDate;
import java.util.List;
import ke.co.technopick.mfi.core.identity.api.CurrentCaller;
import ke.co.technopick.mfi.core.regulatory.application.InsiderLendingService;
import ke.co.technopick.mfi.core.regulatory.application.InsiderLendingService.InsiderLendingReport;
import ke.co.technopick.mfi.core.regulatory.application.InsiderLendingService.LoanProductAccess;
import org.springframework.format.annotation.DateTimeFormat;
import org.springframework.security.access.prepost.PreAuthorize;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

/**
 * Insider lending (ADR-0081): which loan products are open to all members (finance sets it, with a reason) and the
 * insider lending report for finance and supervisors.
 */
@RestController
@RequestMapping(path = "/api/v1/regulatory", produces = "application/json")
public class InsiderLendingController {

    public record LoanProductAccessRequest(@NotNull Boolean openToAllMembers, @NotBlank @Size(min = 5, max = 300) String reason) { }

    private final InsiderLendingService service;
    private final CurrentCaller caller;

    public InsiderLendingController(InsiderLendingService service, CurrentCaller caller) {
        this.service = service;
        this.caller = caller;
    }

    @GetMapping("/loan-product-access")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public List<LoanProductAccess> productAccess() {
        return service.productAccess(caller.tenantId());
    }

    @PutMapping(path = "/loan-product-access/{productCode}", consumes = "application/json")
    @PreAuthorize("hasRole('FINANCE')")
    public LoanProductAccess setProductAccess(@PathVariable String productCode, @Valid @RequestBody LoanProductAccessRequest r) {
        return service.setProductAccess(caller.tenantId(), productCode, r.openToAllMembers(), r.reason(), caller.actor());
    }

    @GetMapping("/insider-lending")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public InsiderLendingReport report(@RequestParam(required = false) @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) LocalDate date) {
        return service.report(caller.tenantId(), date);
    }
}
