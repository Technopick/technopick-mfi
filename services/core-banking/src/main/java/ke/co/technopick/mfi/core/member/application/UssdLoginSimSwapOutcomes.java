package ke.co.technopick.mfi.core.member.application;

import java.util.UUID;
import ke.co.technopick.mfi.core.simswap.application.SimSwapOutcomes;
import ke.co.technopick.mfi.core.simswap.application.SimSwapService;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Component;

/**
 * A USSD login held for its SIM-swap check (ADR-0086). A clear or released check lets the member log
 * in for the validity the settings give (the database gate reads the check); a blocked one locks the
 * member's PIN, so only a new approved PIN setup lets them in again.
 */
@Component
public class UssdLoginSimSwapOutcomes implements SimSwapOutcomes {

    private final JdbcClient jdbc;

    public UssdLoginSimSwapOutcomes(JdbcClient jdbc) {
        this.jdbc = jdbc;
    }

    @Override
    public SimSwapService.Purpose purpose() {
        return SimSwapService.Purpose.USSD_LOGIN;
    }

    @Override
    public void cleared(UUID tenantId, UUID loginCheckId) {
        // nothing to do: the member may log in while the check is valid
    }

    @Override
    public void blocked(UUID tenantId, UUID loginCheckId, String reason) {
        jdbc.sql("""
                UPDATE member.pin p SET status = 'LOCKED', locked_at = clock_timestamp()
                  FROM member.ussd_login_check l
                 WHERE l.login_check_id = :l AND p.tenant_id = l.tenant_id AND p.customer_id = l.customer_id
                   AND p.status = 'ACTIVE'
                """).param("l", loginCheckId).update();
    }
}
