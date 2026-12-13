package ke.co.technopick.mfi.core.regulatory.api;

import jakarta.validation.Valid;
import jakarta.validation.constraints.DecimalMin;
import jakarta.validation.constraints.Digits;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import java.math.BigDecimal;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;
import ke.co.technopick.mfi.core.identity.api.CurrentCaller;
import ke.co.technopick.mfi.core.regulatory.application.DisclosureRegisterService;
import ke.co.technopick.mfi.core.regulatory.application.DisclosureRegisterService.InsiderCategory;
import ke.co.technopick.mfi.core.regulatory.application.DisclosureRegisterService.InsiderSettingsView;
import ke.co.technopick.mfi.core.regulatory.application.DisclosureRegisterService.InsiderView;
import ke.co.technopick.mfi.core.regulatory.application.DisclosureRegisterService.OffBalanceCategory;
import ke.co.technopick.mfi.core.regulatory.application.DisclosureRegisterService.OffBalanceItemView;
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
 * The insider and off-balance-sheet registers behind SASRA Form 8 parts 2 and 3 (ADR-0076). Finance or a supervisor
 * records an entry, a different one confirms or rejects it, and a confirmed entry is ended with its last day.
 */
@RestController
@RequestMapping(path = "/api/v1/regulatory", produces = "application/json")
public class DisclosureRegisterController {

    public record InsiderRequest(@NotBlank @Size(max = 12) String customerNumber, @NotNull InsiderCategory category,
                                 @NotBlank @Size(min = 2, max = 80) String position, @NotBlank @Size(min = 5, max = 300) String reason,
                                 @NotNull LocalDate fromDate, @Size(max = 100) String staffLogin) { }

    public record OffBalanceItemRequest(@NotNull OffBalanceCategory category, @NotBlank @Size(min = 5, max = 200) String description,
                                        @NotBlank @Size(min = 2, max = 120) String counterparty,
                                        @NotBlank @Size(min = 2, max = 60) String reference,
                                        @NotNull @DecimalMin(value = "0.01") @Digits(integer = 15, fraction = 2) BigDecimal amount,
                                        @NotNull LocalDate fromDate) { }

    public record RegisterDecision(@Size(max = 300) String reason) { }

    public record RegisterEnd(@NotNull LocalDate lastDay, @NotBlank @Size(min = 3, max = 300) String reason) { }

    public record InsiderSettingsRequest(boolean insidersMayGuarantee) { }

    private final DisclosureRegisterService service;
    private final CurrentCaller caller;

    public DisclosureRegisterController(DisclosureRegisterService service, CurrentCaller caller) {
        this.service = service;
        this.caller = caller;
    }

    // ------------------------------------------------------------------ insiders

    @GetMapping("/insiders")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public List<InsiderView> insiders(@RequestParam(defaultValue = "false") boolean all) {
        return service.insiders(caller.tenantId(), !all);
    }

    @PostMapping(path = "/insiders", consumes = "application/json")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public InsiderView recordInsider(@Valid @RequestBody InsiderRequest r) {
        return service.recordInsider(caller.tenantId(), r.customerNumber(), r.category(), r.position(), r.reason(), r.fromDate(),
                r.staffLogin(), caller.actor());
    }

    @PostMapping("/insiders/{insiderId}/confirm")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public InsiderView confirmInsider(@PathVariable UUID insiderId, @Valid @RequestBody(required = false) RegisterDecision d) {
        return service.decideInsider(caller.tenantId(), insiderId, true, d == null ? null : d.reason(), caller.actor());
    }

    @PostMapping(path = "/insiders/{insiderId}/reject", consumes = "application/json")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public InsiderView rejectInsider(@PathVariable UUID insiderId, @Valid @RequestBody RegisterDecision d) {
        return service.decideInsider(caller.tenantId(), insiderId, false, d.reason(), caller.actor());
    }

    @PostMapping(path = "/insiders/{insiderId}/end", consumes = "application/json")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public InsiderView endInsider(@PathVariable UUID insiderId, @Valid @RequestBody RegisterEnd e) {
        return service.endInsider(caller.tenantId(), insiderId, e.lastDay(), e.reason(), caller.actor());
    }

    @GetMapping("/insider-settings")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR', 'LOAN_OFFICER', 'BRANCH_MANAGER')")
    public InsiderSettingsView insiderSettings() {
        return service.insiderSettings(caller.tenantId());
    }

    @PutMapping(path = "/insider-settings", consumes = "application/json")
    @PreAuthorize("hasRole('FINANCE')")
    public InsiderSettingsView saveInsiderSettings(@Valid @RequestBody InsiderSettingsRequest r) {
        return service.saveInsiderSettings(caller.tenantId(), r.insidersMayGuarantee(), caller.actor());
    }

    // ------------------------------------------------------------------ off-balance-sheet items

    @GetMapping("/off-balance-items")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public List<OffBalanceItemView> offBalanceItems(@RequestParam(defaultValue = "false") boolean all) {
        return service.offBalanceItems(caller.tenantId(), !all);
    }

    @PostMapping(path = "/off-balance-items", consumes = "application/json")
    @PreAuthorize("hasRole('FINANCE')")
    public OffBalanceItemView recordItem(@Valid @RequestBody OffBalanceItemRequest r) {
        return service.recordItem(caller.tenantId(), r.category(), r.description(), r.counterparty(), r.reference(), r.amount(),
                r.fromDate(), caller.actor());
    }

    @PostMapping("/off-balance-items/{itemId}/confirm")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public OffBalanceItemView confirmItem(@PathVariable UUID itemId, @Valid @RequestBody(required = false) RegisterDecision d) {
        return service.decideItem(caller.tenantId(), itemId, true, d == null ? null : d.reason(), caller.actor());
    }

    @PostMapping(path = "/off-balance-items/{itemId}/reject", consumes = "application/json")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public OffBalanceItemView rejectItem(@PathVariable UUID itemId, @Valid @RequestBody RegisterDecision d) {
        return service.decideItem(caller.tenantId(), itemId, false, d.reason(), caller.actor());
    }

    @PostMapping(path = "/off-balance-items/{itemId}/end", consumes = "application/json")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public OffBalanceItemView endItem(@PathVariable UUID itemId, @Valid @RequestBody RegisterEnd e) {
        return service.endItem(caller.tenantId(), itemId, e.lastDay(), e.reason(), caller.actor());
    }
}
