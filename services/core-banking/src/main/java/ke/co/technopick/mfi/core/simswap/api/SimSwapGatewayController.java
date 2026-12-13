package ke.co.technopick.mfi.core.simswap.api;

import jakarta.validation.Valid;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import java.time.OffsetDateTime;
import java.time.format.DateTimeParseException;
import java.util.List;
import java.util.UUID;
import ke.co.technopick.mfi.core.simswap.application.SimSwapService;
import ke.co.technopick.mfi.core.simswap.application.SimSwapService.DueSimSwapCheck;
import ke.co.technopick.mfi.core.simswap.application.SimSwapService.SimSwapCheckView;
import org.springframework.security.access.prepost.PreAuthorize;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

/**
 * Internal API for the integration runtime's SIM-swap checker (role INTEGRATION, ADR-0080): claim the
 * checks due, report each answer or failure. Core decides what an answer means.
 */
@RestController
@RequestMapping(path = "/api/v1/integration/sim-swap-checks", produces = "application/json")
@PreAuthorize("hasRole('INTEGRATION')")
public class SimSwapGatewayController {

    public record SimSwapDueRequest(int limit) { }

    /** {@code lastSwapAt} is the last SIM change the provider knows of (ISO-8601 with offset), or null for none. */
    public record SimSwapAnswer(@NotNull UUID tenantId, @Size(max = 40) String lastSwapAt, @NotBlank @Size(max = 40) String provider) { }

    public record SimSwapFailure(@NotNull UUID tenantId, @Size(max = 300) String description) { }

    private final SimSwapService service;

    public SimSwapGatewayController(SimSwapService service) {
        this.service = service;
    }

    @PostMapping("/due")
    public List<DueSimSwapCheck> due(@RequestBody SimSwapDueRequest r) {
        return service.due(r.limit());
    }

    @PostMapping("/{checkId}/result")
    public SimSwapCheckView result(@PathVariable UUID checkId, @Valid @RequestBody SimSwapAnswer r) {
        OffsetDateTime last;
        try {
            last = r.lastSwapAt() == null || r.lastSwapAt().isBlank() ? null : OffsetDateTime.parse(r.lastSwapAt().strip());
        } catch (DateTimeParseException e) {
            throw new IllegalArgumentException("lastSwapAt must be an ISO-8601 date and time with an offset, or null");
        }
        return service.result(r.tenantId(), checkId, last, r.provider());
    }

    @PostMapping("/{checkId}/failure")
    public SimSwapCheckView failure(@PathVariable UUID checkId, @Valid @RequestBody SimSwapFailure r) {
        return service.failure(r.tenantId(), checkId, r.description());
    }
}
