package ke.co.technopick.mfi.core.accounting.api;

import jakarta.validation.Valid;
import jakarta.validation.constraints.Max;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import java.util.List;
import java.util.UUID;
import ke.co.technopick.mfi.core.accounting.application.YearEndCloseService;
import ke.co.technopick.mfi.core.accounting.application.YearEndCloseService.YearEndCloseView;
import ke.co.technopick.mfi.core.accounting.application.YearEndCloseService.YearEndLine;
import ke.co.technopick.mfi.core.accounting.application.YearEndCloseService.YearEndPreview;
import ke.co.technopick.mfi.core.identity.api.CurrentCaller;
import org.springframework.security.access.prepost.PreAuthorize;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

/**
 * Financial year-end close (ADR-0053). FINANCE previews a year and asks to close it; FINANCE or a
 * SUPERVISOR who did not ask approves (posting the closing entry) or rejects it with a reason.
 */
@RestController
@RequestMapping(path = "/api/v1/accounting/year-end", produces = "application/json")
public class YearEndController {

    public record YearEndCloseRequest(@NotBlank @Size(max = 80) String idempotencyKey, @NotNull @Min(2000) @Max(2200) Integer fiscalYear,
                                      @NotBlank @Size(max = 40) String retainedEarningsAccount) { }

    public record YearEndDecision(@Size(max = 300) String reason) { }

    private final YearEndCloseService yearEnd;
    private final CurrentCaller caller;

    public YearEndController(YearEndCloseService yearEnd, CurrentCaller caller) {
        this.yearEnd = yearEnd;
        this.caller = caller;
    }

    @GetMapping("/preview")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public YearEndPreview preview(@RequestParam @Min(2000) @Max(2200) Integer fiscalYear) {
        return yearEnd.preview(caller.tenantId(), fiscalYear);
    }

    @GetMapping("/closes")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public List<YearEndCloseView> closes() {
        return yearEnd.closes(caller.tenantId());
    }

    @PostMapping("/closes")
    @PreAuthorize("hasRole('FINANCE')")
    public YearEndCloseView request(@Valid @RequestBody YearEndCloseRequest r) {
        return yearEnd.request(caller.tenantId(), r.idempotencyKey(), r.fiscalYear(), r.retainedEarningsAccount(), caller.actor());
    }

    @GetMapping("/closes/{closeId}")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public YearEndCloseView close(@PathVariable UUID closeId) {
        return yearEnd.close(caller.tenantId(), closeId);
    }

    @GetMapping("/closes/{closeId}/lines")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public List<YearEndLine> lines(@PathVariable UUID closeId) {
        return yearEnd.lines(caller.tenantId(), closeId);
    }

    @PostMapping("/closes/{closeId}/approve")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public YearEndCloseView approve(@PathVariable UUID closeId, @Valid @RequestBody(required = false) YearEndDecision d) {
        return yearEnd.decide(caller.tenantId(), closeId, true, d == null ? null : d.reason(), caller.actor());
    }

    @PostMapping("/closes/{closeId}/reject")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public YearEndCloseView reject(@PathVariable UUID closeId, @Valid @RequestBody YearEndDecision d) {
        return yearEnd.decide(caller.tenantId(), closeId, false, d.reason(), caller.actor());
    }
}
