package ke.co.technopick.mfi.core.member.api;

import jakarta.validation.Valid;
import jakarta.validation.constraints.Max;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;
import java.math.BigDecimal;
import ke.co.technopick.mfi.core.identity.api.CurrentCaller;
import ke.co.technopick.mfi.core.member.application.MemberPaymentLimitService;
import ke.co.technopick.mfi.core.member.application.MemberPaymentLimitService.MemberPaymentLimitsView;
import org.springframework.security.access.prepost.PreAuthorize;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RestController;

/** Limits on payments members start by USSD or in the app (ADR-0068); a supervisor sets them. */
@RestController
public class MemberPaymentLimitController {

    static final String WHOLE = "^\\d{1,12}$";

    public record MemberPaymentLimitsRequest(@NotBlank @Pattern(regexp = WHOLE) String maxPerPrompt,
                                             @NotBlank @Pattern(regexp = WHOLE) String ussdMaxPerDay,
                                             @NotNull @Min(0) @Max(100) Integer ussdMaxPromptsPerDay,
                                             @NotBlank @Pattern(regexp = WHOLE) String appMaxPerDay,
                                             @NotNull @Min(0) @Max(100) Integer appMaxPromptsPerDay) { }

    private final MemberPaymentLimitService service;
    private final CurrentCaller caller;

    public MemberPaymentLimitController(MemberPaymentLimitService service, CurrentCaller caller) {
        this.service = service;
        this.caller = caller;
    }

    @GetMapping(path = "/api/v1/member-payment-limits", produces = "application/json")
    @PreAuthorize("hasAnyRole('BRANCH_MANAGER', 'SUPERVISOR', 'OPERATIONS', 'TELLER')")
    public MemberPaymentLimitsView limits() {
        return service.limits(caller.tenantId());
    }

    @PutMapping(path = "/api/v1/member-payment-limits", consumes = "application/json", produces = "application/json")
    @PreAuthorize("hasRole('SUPERVISOR')")
    public MemberPaymentLimitsView save(@Valid @RequestBody MemberPaymentLimitsRequest r) {
        return service.save(caller.tenantId(), new BigDecimal(r.maxPerPrompt()), new BigDecimal(r.ussdMaxPerDay()), r.ussdMaxPromptsPerDay(),
                new BigDecimal(r.appMaxPerDay()), r.appMaxPromptsPerDay(), caller.actor());
    }
}
