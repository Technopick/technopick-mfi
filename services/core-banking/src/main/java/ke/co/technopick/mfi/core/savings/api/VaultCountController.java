package ke.co.technopick.mfi.core.savings.api;

import jakarta.validation.Valid;
import jakarta.validation.constraints.Max;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotEmpty;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;
import jakarta.validation.constraints.Size;
import java.math.BigDecimal;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;
import ke.co.technopick.mfi.core.identity.api.CurrentCaller;
import ke.co.technopick.mfi.core.savings.application.TillService.CountLine;
import ke.co.technopick.mfi.core.savings.application.VaultCountService;
import ke.co.technopick.mfi.core.savings.application.VaultCountService.VaultCountPolicyView;
import ke.co.technopick.mfi.core.savings.application.VaultCountService.VaultCountView;
import ke.co.technopick.mfi.core.savings.application.VaultCountService.VaultView;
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
 * Branch vault counts (ADR-0055): a teller, branch manager or supervisor counts a vault note by note; a branch
 * manager or supervisor who did not count confirms (posting any difference) or rejects it.
 */
@RestController
@RequestMapping(path = "/api/v1/savings", produces = "application/json")
public class VaultCountController {

    public record VaultNote(@NotBlank @Pattern(regexp = "^\\d{1,9}(\\.\\d{1,2})?$") String denomination,
                            @NotNull @Min(0) @Max(10_000_000) Integer quantity) { }

    public record VaultCountRequest(@NotBlank @Size(max = 80) String idempotencyKey, @NotBlank @Size(max = 16) String branchCode,
                                    @NotBlank @Pattern(regexp = "[A-Z]{3}") String currency,
                                    @NotEmpty @Size(max = 30) List<@Valid VaultNote> denominations) { }

    public record VaultCountDecision(@Size(max = 300) String reason) { }

    public record VaultLimitRequest(@Pattern(regexp = "[A-Z]{3}") String currency,
                                    @NotBlank @Pattern(regexp = "^\\d{1,15}(\\.\\d{1,2})?$") String maxCash) { }

    public record VaultCountPolicyRequest(@NotNull @Min(1) @Max(31) Integer everyDays, LocalDate trackFrom) { }

    private final VaultCountService service;
    private final CurrentCaller caller;

    public VaultCountController(VaultCountService service, CurrentCaller caller) {
        this.service = service;
        this.caller = caller;
    }

    @GetMapping("/vaults")
    @PreAuthorize("hasAnyRole('TELLER', 'BRANCH_MANAGER', 'SUPERVISOR')")
    public List<VaultView> vaults() {
        return service.vaults(caller.tenantId());
    }

    @PutMapping(path = "/vaults/{branchCode}/limit", consumes = "application/json")
    @PreAuthorize("hasRole('SUPERVISOR')")
    public VaultView setLimit(@PathVariable @Size(max = 16) String branchCode, @Valid @RequestBody VaultLimitRequest r) {
        return service.setLimit(caller.tenantId(), branchCode, r.currency(), new BigDecimal(r.maxCash()), caller.actor());
    }

    @GetMapping("/vault-count-policy")
    @PreAuthorize("hasAnyRole('TELLER', 'BRANCH_MANAGER', 'SUPERVISOR', 'OPERATIONS')")
    public VaultCountPolicyView policy() {
        return service.policy(caller.tenantId());
    }

    @PutMapping(path = "/vault-count-policy", consumes = "application/json")
    @PreAuthorize("hasRole('SUPERVISOR')")
    public VaultCountPolicyView savePolicy(@Valid @RequestBody VaultCountPolicyRequest r) {
        return service.savePolicy(caller.tenantId(), r.everyDays(), r.trackFrom(), caller.actor());
    }

    @GetMapping("/vault-counts")
    @PreAuthorize("hasAnyRole('TELLER', 'BRANCH_MANAGER', 'SUPERVISOR')")
    public List<VaultCountView> counts(@RequestParam(required = false) @Size(max = 16) String branchCode) {
        return service.counts(caller.tenantId(), branchCode);
    }

    @GetMapping("/vault-counts/{countId}")
    @PreAuthorize("hasAnyRole('TELLER', 'BRANCH_MANAGER', 'SUPERVISOR')")
    public VaultCountView count(@PathVariable UUID countId) {
        return service.count(caller.tenantId(), countId);
    }

    @PostMapping("/vault-counts")
    @PreAuthorize("hasAnyRole('TELLER', 'BRANCH_MANAGER', 'SUPERVISOR')")
    public VaultCountView record(@Valid @RequestBody VaultCountRequest r) {
        return service.record(caller.tenantId(), r.idempotencyKey(), r.branchCode(), r.currency(),
                r.denominations().stream().map(d -> new CountLine(d.denomination(), d.quantity())).toList(), caller.actor());
    }

    @PostMapping("/vault-counts/{countId}/confirm")
    @PreAuthorize("hasAnyRole('BRANCH_MANAGER', 'SUPERVISOR')")
    public VaultCountView confirm(@PathVariable UUID countId, @Valid @RequestBody(required = false) VaultCountDecision d) {
        return service.decide(caller.tenantId(), countId, true, d == null ? null : d.reason(), caller.actor());
    }

    @PostMapping("/vault-counts/{countId}/reject")
    @PreAuthorize("hasAnyRole('BRANCH_MANAGER', 'SUPERVISOR')")
    public VaultCountView reject(@PathVariable UUID countId, @Valid @RequestBody VaultCountDecision d) {
        return service.decide(caller.tenantId(), countId, false, d.reason(), caller.actor());
    }
}
