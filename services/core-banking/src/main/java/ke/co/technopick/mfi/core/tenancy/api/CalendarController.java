package ke.co.technopick.mfi.core.tenancy.api;

import jakarta.validation.Valid;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import java.time.LocalDate;
import java.util.UUID;
import ke.co.technopick.mfi.core.identity.api.CurrentCaller;
import ke.co.technopick.mfi.core.tenancy.application.CalendarService;
import ke.co.technopick.mfi.core.tenancy.application.CalendarService.Calendar;
import ke.co.technopick.mfi.core.tenancy.application.CalendarService.Holiday;
import org.springframework.security.access.prepost.PreAuthorize;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

/** The institution's calendar of closed days (ADR-0058). */
@RestController
@RequestMapping(path = "/api/v1/calendar", produces = "application/json")
public class CalendarController {

    public record NewHoliday(@NotNull LocalDate date, @NotBlank @Size(min = 3, max = 80) String name) { }

    public record HolidayRemoval(@NotBlank @Size(min = 3, max = 300) String reason) { }

    public record CalendarSettings(boolean saturdayClosed, boolean sundayClosed) { }

    private final CalendarService service;
    private final CurrentCaller caller;

    public CalendarController(CalendarService service, CurrentCaller caller) {
        this.service = service;
        this.caller = caller;
    }

    @GetMapping
    @PreAuthorize("hasAnyRole('TELLER', 'LOAN_OFFICER', 'BRANCH_MANAGER', 'OPERATIONS', 'SUPERVISOR', 'FINANCE')")
    public Calendar calendar() {
        return service.calendar(caller.tenantId());
    }

    @PostMapping("/holidays")
    @PreAuthorize("hasAnyRole('OPERATIONS', 'SUPERVISOR')")
    public Holiday add(@Valid @RequestBody NewHoliday h) {
        return service.add(caller.tenantId(), h.date(), h.name(), caller.actor());
    }

    @PostMapping("/holidays/{holidayId}/remove")
    @PreAuthorize("hasAnyRole('OPERATIONS', 'SUPERVISOR')")
    public Holiday remove(@PathVariable UUID holidayId, @Valid @RequestBody HolidayRemoval r) {
        return service.remove(caller.tenantId(), holidayId, r.reason(), caller.actor());
    }

    @PutMapping("/settings")
    @PreAuthorize("hasRole('SUPERVISOR')")
    public Calendar settings(@RequestBody CalendarSettings s) {
        return service.settings(caller.tenantId(), s.saturdayClosed(), s.sundayClosed(), caller.actor());
    }
}
