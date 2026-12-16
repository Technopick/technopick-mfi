package ke.co.technopick.mfi.core.savings.api;

import jakarta.validation.Valid;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotEmpty;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;
import jakarta.validation.constraints.Size;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;
import ke.co.technopick.mfi.core.identity.api.CurrentCaller;
import ke.co.technopick.mfi.core.savings.application.SavingsRateService;
import ke.co.technopick.mfi.core.savings.application.SavingsRateService.SavingsProductRatesView;
import ke.co.technopick.mfi.core.savings.application.SavingsRateService.SavingsRateScheduleView;
import ke.co.technopick.mfi.core.savings.application.SavingsRateService.SavingsRateTier;
import ke.co.technopick.mfi.core.savings.application.SavingsRateService.TaxExemptionView;
import org.springframework.security.access.prepost.PreAuthorize;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

/**
 * Savings interest rate schedules and withholding tax exemptions (ADR-0069). FINANCE proposes rate changes and requests
 * exemptions; FINANCE or a SUPERVISOR who did not propose decides; FINANCE or a SUPERVISOR cancels or revokes.
 */
@RestController
@RequestMapping(path = "/api/v1/savings", produces = "application/json")
public class SavingsRateController {

    public record SavingsRateTierRequest(@NotBlank @Pattern(regexp = "^\\d{1,15}(\\.\\d{1,2})?$") String minBalance,
                                         @NotBlank @Pattern(regexp = "^\\d{1,3}(\\.\\d{1,6})?$") String rate) { }

    public record SavingsRateProposalRequest(@NotBlank @Size(max = 32) String productCode, @NotNull LocalDate effectiveFrom,
                                             @NotBlank @Size(min = 10, max = 300) String reason,
                                             @NotEmpty @Size(max = SavingsRateService.MAX_TIERS) List<@Valid SavingsRateTierRequest> tiers,
                                             @Pattern(regexp = "^(WHOLE_BALANCE|BANDED)$") String tierMethod) { }

    public record SavingsRateReasonRequest(@Size(max = 300) String reason) { }

    public record TaxExemptionRequest(@NotBlank @Size(max = 12) String customerNumber,
                                      @NotBlank @Size(min = 3, max = 60) String certificateRef,
                                      @NotBlank @Size(min = 10, max = 300) String reason, @NotNull LocalDate validFrom,
                                      LocalDate validTo, @Size(max = 34) String accountNumber) { }

    private final SavingsRateService service;
    private final CurrentCaller caller;

    public SavingsRateController(SavingsRateService service, CurrentCaller caller) {
        this.service = service;
        this.caller = caller;
    }

    @GetMapping("/rates")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR', 'OPERATIONS')")
    public List<SavingsProductRatesView> products() {
        return service.products(caller.tenantId());
    }

    @PostMapping(path = "/rates", consumes = "application/json")
    @PreAuthorize("hasRole('FINANCE')")
    public SavingsRateScheduleView propose(@Valid @RequestBody SavingsRateProposalRequest r) {
        return service.propose(caller.tenantId(), r.productCode(), r.effectiveFrom(), r.reason(),
                r.tiers().stream().map(t -> new SavingsRateTier(t.minBalance(), t.rate())).toList(), r.tierMethod(), caller.actor());
    }

    @PostMapping("/rates/{rateId}/approve")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public SavingsRateScheduleView approve(@PathVariable UUID rateId,
                                           @Valid @RequestBody(required = false) SavingsRateReasonRequest r) {
        return service.decide(caller.tenantId(), rateId, true, r == null ? null : r.reason(), caller.actor());
    }

    @PostMapping(path = "/rates/{rateId}/reject", consumes = "application/json")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public SavingsRateScheduleView reject(@PathVariable UUID rateId, @Valid @RequestBody SavingsRateReasonRequest r) {
        return service.decide(caller.tenantId(), rateId, false, r.reason(), caller.actor());
    }

    @PostMapping(path = "/rates/{rateId}/cancel", consumes = "application/json")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public SavingsRateScheduleView cancel(@PathVariable UUID rateId, @Valid @RequestBody SavingsRateReasonRequest r) {
        return service.cancel(caller.tenantId(), rateId, r.reason(), caller.actor());
    }

    @GetMapping("/tax-exemptions")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR', 'OPERATIONS')")
    public List<TaxExemptionView> exemptions() {
        return service.exemptions(caller.tenantId());
    }

    @PostMapping(path = "/tax-exemptions", consumes = "application/json")
    @PreAuthorize("hasRole('FINANCE')")
    public TaxExemptionView request(@Valid @RequestBody TaxExemptionRequest r) {
        return service.requestExemption(caller.tenantId(), r.customerNumber(), r.certificateRef(), r.reason(), r.validFrom(),
                r.validTo(), r.accountNumber(), caller.actor());
    }

    @PostMapping("/tax-exemptions/{exemptionId}/approve")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public TaxExemptionView approveExemption(@PathVariable UUID exemptionId,
                                             @Valid @RequestBody(required = false) SavingsRateReasonRequest r) {
        return service.decideExemption(caller.tenantId(), exemptionId, true, r == null ? null : r.reason(), caller.actor());
    }

    @PostMapping(path = "/tax-exemptions/{exemptionId}/reject", consumes = "application/json")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public TaxExemptionView rejectExemption(@PathVariable UUID exemptionId, @Valid @RequestBody SavingsRateReasonRequest r) {
        return service.decideExemption(caller.tenantId(), exemptionId, false, r.reason(), caller.actor());
    }

    @PostMapping(path = "/tax-exemptions/{exemptionId}/revoke", consumes = "application/json")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public TaxExemptionView revokeExemption(@PathVariable UUID exemptionId, @Valid @RequestBody SavingsRateReasonRequest r) {
        return service.revokeExemption(caller.tenantId(), exemptionId, r.reason(), caller.actor());
    }
}
