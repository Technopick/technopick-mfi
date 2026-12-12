package ke.co.technopick.mfi.core.accounting.api;

import jakarta.validation.Valid;
import jakarta.validation.constraints.Max;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotEmpty;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import java.math.BigDecimal;
import java.util.List;
import java.util.UUID;
import ke.co.technopick.mfi.core.accounting.application.AppropriationService;
import ke.co.technopick.mfi.core.accounting.application.AppropriationService.AppropriationLineInput;
import ke.co.technopick.mfi.core.accounting.application.AppropriationService.AppropriationPreview;
import ke.co.technopick.mfi.core.accounting.application.AppropriationService.AppropriationSettings;
import ke.co.technopick.mfi.core.accounting.application.AppropriationService.AppropriationView;
import ke.co.technopick.mfi.core.identity.api.CurrentCaller;
import org.springframework.security.access.prepost.PreAuthorize;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

/**
 * Appropriations of a closed year's result (ADR-0062): FINANCE sets the statutory reserve and asks; FINANCE or a
 * SUPERVISOR who did not ask approves (posting the entry) or rejects with a reason.
 */
@RestController
@RequestMapping(path = "/api/v1/accounting/appropriations", produces = "application/json")
public class AppropriationController {

    public record AppropriationSettingsRequest(@NotBlank @Size(max = 40) String statutoryReserveAccount,
                                               @NotNull @Min(0) @Max(100) BigDecimal statutoryPct) { }

    public record AppropriationRequest(@NotBlank @Size(max = 80) String idempotencyKey, @NotNull @Min(2000) @Max(2200) Integer fiscalYear,
                                       @NotBlank @Size(max = 16) String branchCode, @NotBlank @Size(min = 5, max = 300) String resolution,
                                       @NotEmpty @Size(max = 20) List<@Valid AppropriationLineInput> lines) { }

    public record AppropriationDecision(@Size(max = 300) String reason) { }

    private final AppropriationService appropriations;
    private final CurrentCaller caller;

    public AppropriationController(AppropriationService appropriations, CurrentCaller caller) {
        this.appropriations = appropriations;
        this.caller = caller;
    }

    @GetMapping("/settings")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public AppropriationSettings settings() {
        return appropriations.settings(caller.tenantId());
    }

    @PutMapping("/settings")
    @PreAuthorize("hasRole('FINANCE')")
    public AppropriationSettings saveSettings(@Valid @RequestBody AppropriationSettingsRequest r) {
        return appropriations.saveSettings(caller.tenantId(), r.statutoryReserveAccount(), r.statutoryPct(), caller.actor());
    }

    @GetMapping("/preview")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public AppropriationPreview preview(@RequestParam @Min(2000) @Max(2200) Integer fiscalYear) {
        return appropriations.preview(caller.tenantId(), fiscalYear);
    }

    @GetMapping
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public List<AppropriationView> list() {
        return appropriations.appropriations(caller.tenantId());
    }

    @PostMapping
    @PreAuthorize("hasRole('FINANCE')")
    public AppropriationView request(@Valid @RequestBody AppropriationRequest r) {
        return appropriations.request(caller.tenantId(), r.idempotencyKey(), r.fiscalYear(), r.branchCode(), r.resolution(), r.lines(),
                caller.actor());
    }

    @GetMapping("/{appropriationId}")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public AppropriationView appropriation(@PathVariable UUID appropriationId) {
        return appropriations.appropriation(caller.tenantId(), appropriationId);
    }

    @PostMapping("/{appropriationId}/approve")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public AppropriationView approve(@PathVariable UUID appropriationId, @Valid @RequestBody(required = false) AppropriationDecision d) {
        return appropriations.decide(caller.tenantId(), appropriationId, true, d == null ? null : d.reason(), caller.actor());
    }

    @PostMapping("/{appropriationId}/reject")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public AppropriationView reject(@PathVariable UUID appropriationId, @Valid @RequestBody AppropriationDecision d) {
        return appropriations.decide(caller.tenantId(), appropriationId, false, d.reason(), caller.actor());
    }
}
