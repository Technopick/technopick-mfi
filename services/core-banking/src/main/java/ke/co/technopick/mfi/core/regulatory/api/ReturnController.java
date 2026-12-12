package ke.co.technopick.mfi.core.regulatory.api;

import jakarta.validation.Valid;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotEmpty;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;
import ke.co.technopick.mfi.core.identity.api.CurrentCaller;
import ke.co.technopick.mfi.core.regulatory.application.DepositReturnService;
import ke.co.technopick.mfi.core.regulatory.application.DepositReturnService.DepositProductType;
import ke.co.technopick.mfi.core.regulatory.application.DepositReturnService.DepositReturn;
import ke.co.technopick.mfi.core.regulatory.application.ReturnSubmissionService;
import ke.co.technopick.mfi.core.regulatory.application.ReturnSubmissionService.ReturnSubmissionView;
import ke.co.technopick.mfi.core.regulatory.application.StatementFormService;
import ke.co.technopick.mfi.core.regulatory.application.StatementFormService.StatementForm;
import ke.co.technopick.mfi.core.regulatory.application.StatementFormService.StatementMappingChange;
import ke.co.technopick.mfi.core.regulatory.application.StatementFormService.StatementMappingView;
import org.springframework.format.annotation.DateTimeFormat;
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
 * SASRA returns in the official layout and their register (ADR-0063): Form 3 deposit return, which savings products
 * are non-withdrawable deposits, and prepared, signed and submitted returns. FINANCE prepares, withdraws and records the
 * submission; FINANCE or a SUPERVISOR signs (two signatories, neither the preparer).
 */
@RestController
@RequestMapping(path = "/api/v1/regulatory", produces = "application/json")
public class ReturnController {

    public record DepositProductTypeRequest(@NotBlank String depositType) { }

    public record PrepareReturnRequest(@NotBlank String returnCode, @NotNull LocalDate periodEnd) { }

    public record ReturnSubmittedRequest(@NotBlank @Size(min = 3, max = 100) String reference, @NotNull LocalDate submittedOn) { }

    public record ReturnWithdrawRequest(@NotBlank @Size(min = 3, max = 300) String reason) { }

    public record StatementMappingRequest(@NotEmpty @Size(max = 500) List<StatementMappingChange> changes) { }

    private final DepositReturnService deposits;
    private final ReturnSubmissionService submissions;
    private final StatementFormService statements;
    private final CurrentCaller caller;

    public ReturnController(DepositReturnService deposits, ReturnSubmissionService submissions, StatementFormService statements,
                            CurrentCaller caller) {
        this.deposits = deposits;
        this.submissions = submissions;
        this.statements = statements;
        this.caller = caller;
    }

    /** Form 6 at a closed day, with the same day a year earlier (pre-closing). */
    @GetMapping("/forms/financial-position")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public StatementForm financialPosition(@RequestParam(required = false) @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) LocalDate asOf) {
        return statements.financialPosition(caller.tenantId(), asOf);
    }

    /** Form 7 for the year to a closed day, with the same period a year earlier. */
    @GetMapping("/forms/comprehensive-income")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public StatementForm comprehensiveIncome(@RequestParam(required = false) @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) LocalDate asOf) {
        return statements.comprehensiveIncome(caller.tenantId(), asOf);
    }

    /** Form 8 at a closed day, with the same day a year earlier. */
    @GetMapping("/forms/other-disclosures")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public StatementForm otherDisclosures(@RequestParam(required = false) @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) LocalDate asOf) {
        return statements.otherDisclosures(caller.tenantId(), asOf);
    }

    @GetMapping("/statement-mapping")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public StatementMappingView statementMapping() {
        return statements.mapping(caller.tenantId());
    }

    /** Map accounts to Form 6 and 7 lines; a change with no line removes the account's mapping. */
    @PutMapping(path = "/statement-mapping", consumes = "application/json")
    @PreAuthorize("hasRole('FINANCE')")
    public StatementMappingView changeStatementMapping(@Valid @RequestBody StatementMappingRequest r) {
        return statements.changeMapping(caller.tenantId(), r.changes(), caller.actor());
    }

    @GetMapping("/deposit-return")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public DepositReturn depositReturn(@RequestParam(required = false) @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) LocalDate asOf) {
        return deposits.depositReturn(caller.tenantId(), asOf);
    }

    @GetMapping("/deposit-products")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public List<DepositProductType> depositProducts() {
        return deposits.productTypes(caller.tenantId());
    }

    @PutMapping(path = "/deposit-products/{productCode}", consumes = "application/json")
    @PreAuthorize("hasRole('FINANCE')")
    public DepositProductType setDepositProduct(@PathVariable String productCode, @Valid @RequestBody DepositProductTypeRequest r) {
        return deposits.setProductType(caller.tenantId(), productCode, r.depositType(), caller.actor());
    }

    @GetMapping("/submissions")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public List<ReturnSubmissionView> list() {
        return submissions.submissions(caller.tenantId());
    }

    @PostMapping(path = "/submissions", consumes = "application/json")
    @PreAuthorize("hasRole('FINANCE')")
    public ReturnSubmissionView prepare(@Valid @RequestBody PrepareReturnRequest r) {
        return submissions.prepare(caller.tenantId(), r.returnCode(), r.periodEnd(), caller.actor());
    }

    @GetMapping("/submissions/{submissionId}")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public ReturnSubmissionView submission(@PathVariable UUID submissionId) {
        return submissions.submission(caller.tenantId(), submissionId);
    }

    /** The exact JSON that was prepared and is being certified. */
    @GetMapping("/submissions/{submissionId}/content")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public String content(@PathVariable UUID submissionId) {
        return submissions.content(caller.tenantId(), submissionId);
    }

    @PostMapping("/submissions/{submissionId}/sign")
    @PreAuthorize("hasAnyRole('FINANCE', 'SUPERVISOR')")
    public ReturnSubmissionView sign(@PathVariable UUID submissionId) {
        return submissions.sign(caller.tenantId(), submissionId, caller.actor());
    }

    @PostMapping(path = "/submissions/{submissionId}/submitted", consumes = "application/json")
    @PreAuthorize("hasRole('FINANCE')")
    public ReturnSubmissionView submitted(@PathVariable UUID submissionId, @Valid @RequestBody ReturnSubmittedRequest r) {
        return submissions.submitted(caller.tenantId(), submissionId, r.reference(), r.submittedOn(), caller.actor());
    }

    @PostMapping(path = "/submissions/{submissionId}/withdraw", consumes = "application/json")
    @PreAuthorize("hasRole('FINANCE')")
    public ReturnSubmissionView withdraw(@PathVariable UUID submissionId, @Valid @RequestBody ReturnWithdrawRequest r) {
        return submissions.withdraw(caller.tenantId(), submissionId, r.reason(), caller.actor());
    }
}
