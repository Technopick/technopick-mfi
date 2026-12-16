package ke.co.technopick.mfi.core.simswap.api;

import jakarta.validation.Valid;
import jakarta.validation.constraints.Max;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import java.util.List;
import java.util.UUID;
import ke.co.technopick.mfi.core.identity.api.CurrentCaller;
import ke.co.technopick.mfi.core.simswap.application.SimSwapService;
import ke.co.technopick.mfi.core.simswap.application.SimSwapService.SimSwapCheckView;
import ke.co.technopick.mfi.core.simswap.application.SimSwapService.SimSwapSettings;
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
 * SIM-swap checks for staff (ADR-0080): a supervisor switches them on and sets the hold period; branch
 * managers, supervisors and operations see the checks and release or block a held one, never one
 * for an action they asked for or approved.
 */
@RestController
@RequestMapping(path = "/api/v1/sim-swap", produces = "application/json")
public class SimSwapController {

    /** {@code checkLogins} defaults to false and {@code loginValidHours} to 24 (ADR-0086). */
    public record SimSwapSettingsRequest(@NotNull Boolean enabled, @NotNull @Min(1) @Max(90) Integer holdDays, Boolean checkLogins,
                                         @Min(1) @Max(168) Integer loginValidHours) { }

    public record SimSwapDecision(@NotBlank @Size(min = 10, max = 300) String reason) { }

    private final SimSwapService service;
    private final CurrentCaller caller;

    public SimSwapController(SimSwapService service, CurrentCaller caller) {
        this.service = service;
        this.caller = caller;
    }

    @GetMapping("/settings")
    @PreAuthorize("hasAnyRole('BRANCH_MANAGER', 'SUPERVISOR', 'OPERATIONS')")
    public SimSwapSettings settings() {
        return service.settings(caller.tenantId());
    }

    @PutMapping(path = "/settings", consumes = "application/json")
    @PreAuthorize("hasRole('SUPERVISOR')")
    public SimSwapSettings saveSettings(@Valid @RequestBody SimSwapSettingsRequest r) {
        return service.saveSettings(caller.tenantId(), r.enabled(), r.holdDays(), Boolean.TRUE.equals(r.checkLogins()),
                r.loginValidHours() == null ? 24 : r.loginValidHours(), caller.actor());
    }

    @GetMapping("/checks")
    @PreAuthorize("hasAnyRole('BRANCH_MANAGER', 'SUPERVISOR', 'OPERATIONS')")
    public List<SimSwapCheckView> checks(@RequestParam(name = "all", defaultValue = "false") boolean all) {
        return service.checks(caller.tenantId(), all);
    }

    @PostMapping(path = "/checks/{checkId}/release", consumes = "application/json")
    @PreAuthorize("hasAnyRole('BRANCH_MANAGER', 'SUPERVISOR', 'OPERATIONS')")
    public SimSwapCheckView release(@PathVariable UUID checkId, @Valid @RequestBody SimSwapDecision d) {
        return service.release(caller.tenantId(), checkId, d.reason(), caller.actor());
    }

    @PostMapping(path = "/checks/{checkId}/block", consumes = "application/json")
    @PreAuthorize("hasAnyRole('BRANCH_MANAGER', 'SUPERVISOR', 'OPERATIONS')")
    public SimSwapCheckView block(@PathVariable UUID checkId, @Valid @RequestBody SimSwapDecision d) {
        return service.block(caller.tenantId(), checkId, d.reason(), caller.actor());
    }
}
