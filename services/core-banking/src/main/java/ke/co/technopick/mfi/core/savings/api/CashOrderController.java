package ke.co.technopick.mfi.core.savings.api;

import jakarta.validation.Valid;
import jakarta.validation.constraints.Max;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;
import jakarta.validation.constraints.Size;
import java.util.List;
import java.util.UUID;
import ke.co.technopick.mfi.core.identity.api.CurrentCaller;
import ke.co.technopick.mfi.core.savings.application.CashOrderService;
import ke.co.technopick.mfi.core.savings.application.CashOrderService.CashOrderSettingsView;
import ke.co.technopick.mfi.core.savings.application.CashOrderService.CashOrderView;
import ke.co.technopick.mfi.core.savings.application.CashOrderService.CashOrderDirection;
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
 * Head-office cash orders (ADR-0072). Branch managers or operations ask; operations or a supervisor who did not ask
 * approves; the cash is dispatched into cash in transit and received out of it by a different person. Finance sets the
 * cash-in-transit and bank accounts.
 */
@RestController
@RequestMapping(path = "/api/v1/savings", produces = "application/json")
public class CashOrderController {

    public record CashOrderSettingsRequest(@NotBlank @Size(max = 40) String cashInTransitAccount,
                                           @NotBlank @Size(max = 40) String bankAccount, @Min(1) @Max(30) Integer maxTransitDays) { }

    public record CashOrderRequest(@NotBlank @Size(max = 80) String idempotencyKey, @NotBlank @Size(max = 16) String branchCode,
                                   @Pattern(regexp = "[A-Z]{3}") String currency, @NotNull CashOrderDirection direction,
                                   @NotBlank @Size(max = 20) String amount, @NotBlank @Size(min = 10, max = 300) String reason) { }

    public record CashOrderNote(@Size(max = 300) String reason) { }

    public record CashOrderReference(@NotBlank @Size(min = 3, max = 60) String reference) { }

    /** The receipt: its reference, and the amount counted with a reason when it differs from the amount sent (ADR-0074). */
    public record CashOrderReceipt(@NotBlank @Size(min = 3, max = 60) String reference, @Size(max = 20) String receivedAmount,
                                   @Size(max = 300) String differenceReason) { }

    private final CashOrderService service;
    private final CurrentCaller caller;

    public CashOrderController(CashOrderService service, CurrentCaller caller) {
        this.service = service;
        this.caller = caller;
    }

    @GetMapping("/cash-order-settings")
    @PreAuthorize("hasAnyRole('FINANCE', 'OPERATIONS', 'SUPERVISOR', 'BRANCH_MANAGER')")
    public CashOrderSettingsView settings() {
        return service.settings(caller.tenantId());
    }

    @PutMapping(path = "/cash-order-settings", consumes = "application/json")
    @PreAuthorize("hasRole('FINANCE')")
    public CashOrderSettingsView saveSettings(@Valid @RequestBody CashOrderSettingsRequest r) {
        return service.saveSettings(caller.tenantId(), r.cashInTransitAccount(), r.bankAccount(), r.maxTransitDays(), caller.actor());
    }

    @GetMapping("/cash-orders")
    @PreAuthorize("hasAnyRole('FINANCE', 'OPERATIONS', 'SUPERVISOR', 'BRANCH_MANAGER')")
    public List<CashOrderView> list(@RequestParam(defaultValue = "false") boolean openOnly) {
        return service.list(caller.tenantId(), openOnly);
    }

    @PostMapping(path = "/cash-orders", consumes = "application/json")
    @PreAuthorize("hasAnyRole('BRANCH_MANAGER', 'OPERATIONS')")
    public CashOrderView request(@Valid @RequestBody CashOrderRequest r) {
        return service.request(caller.tenantId(), r.idempotencyKey(), r.branchCode(), r.currency(), r.direction(), r.amount(), r.reason(),
                caller.actor());
    }

    @PostMapping("/cash-orders/{orderId}/approve")
    @PreAuthorize("hasAnyRole('OPERATIONS', 'SUPERVISOR')")
    public CashOrderView approve(@PathVariable UUID orderId, @Valid @RequestBody(required = false) CashOrderNote n) {
        return service.decide(caller.tenantId(), orderId, true, n == null ? null : n.reason(), caller.actor());
    }

    @PostMapping(path = "/cash-orders/{orderId}/reject", consumes = "application/json")
    @PreAuthorize("hasAnyRole('OPERATIONS', 'SUPERVISOR')")
    public CashOrderView reject(@PathVariable UUID orderId, @Valid @RequestBody CashOrderNote n) {
        return service.decide(caller.tenantId(), orderId, false, n.reason(), caller.actor());
    }

    @PostMapping(path = "/cash-orders/{orderId}/cancel", consumes = "application/json")
    @PreAuthorize("hasAnyRole('BRANCH_MANAGER', 'OPERATIONS', 'SUPERVISOR')")
    public CashOrderView cancel(@PathVariable UUID orderId, @Valid @RequestBody CashOrderNote n) {
        return service.cancel(caller.tenantId(), orderId, n.reason(), caller.actor());
    }

    @PostMapping(path = "/cash-orders/{orderId}/dispatch", consumes = "application/json")
    @PreAuthorize("hasAnyRole('BRANCH_MANAGER', 'OPERATIONS', 'FINANCE', 'SUPERVISOR')")
    public CashOrderView dispatch(@PathVariable UUID orderId, @Valid @RequestBody CashOrderReference r) {
        return service.dispatch(caller.tenantId(), orderId, r.reference(), caller.actor());
    }

    @PostMapping(path = "/cash-orders/{orderId}/receive", consumes = "application/json")
    @PreAuthorize("hasAnyRole('BRANCH_MANAGER', 'OPERATIONS', 'FINANCE', 'SUPERVISOR')")
    public CashOrderView receive(@PathVariable UUID orderId, @Valid @RequestBody CashOrderReceipt r) {
        return service.receive(caller.tenantId(), orderId, r.reference(), r.receivedAmount(), r.differenceReason(), caller.actor());
    }
}
