package ke.co.technopick.mfi.core.member.application;

import java.util.UUID;
import ke.co.technopick.mfi.core.simswap.application.SimSwapOutcomes;
import ke.co.technopick.mfi.core.simswap.application.SimSwapService;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Component;

/**
 * A PIN setup held for its SIM-swap check (ADR-0080). The window is already open; a clear or
 * released check lets the member choose a PIN on USSD (the database gate reads the check), and a
 * blocked one locks the window, so only a new approved setup opens it again.
 */
@Component
public class PinSimSwapOutcomes implements SimSwapOutcomes {

    private final JdbcClient jdbc;

    public PinSimSwapOutcomes(JdbcClient jdbc) {
        this.jdbc = jdbc;
    }

    @Override
    public SimSwapService.Purpose purpose() {
        return SimSwapService.Purpose.PIN_SETUP;
    }

    @Override
    public void cleared(UUID tenantId, UUID setupId) {
        // nothing to do: the member may now choose a PIN while the window lasts
    }

    @Override
    public void blocked(UUID tenantId, UUID setupId, String reason) {
        jdbc.sql("""
                UPDATE member.pin SET status = 'LOCKED', locked_at = clock_timestamp()
                 WHERE setup_id = :s AND status = 'SETUP_OPEN'
                """).param("s", setupId).update();
    }
}
