package ke.co.technopick.mfi.integration.simswap;

import java.time.Clock;
import java.time.OffsetDateTime;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.stereotype.Component;

/**
 * TEST-ONLY SIM-swap provider for development, the E2E stack and tests; never a production provider
 * (the startup checks refuse it). Answers from the last two digits of the number:
 * 99 swapped two days ago, 97 swapped 400 days ago, 98 provider unavailable, anything else no swap known.
 */
@Component
@ConditionalOnProperty(name = "mfi.sim-swap.provider", havingValue = "simulator")
public class SimulatedSimSwapProvider implements SimSwapProvider {

    static final String NAME = "TEST-ONLY simulator";

    private final Clock clock;

    public SimulatedSimSwapProvider() {
        this(Clock.systemDefaultZone());
    }

    SimulatedSimSwapProvider(Clock clock) {
        this.clock = clock;
    }

    @Override
    public Answer lastSwap(String msisdn) {
        OffsetDateTime now = OffsetDateTime.now(clock).withNano(0);
        if (msisdn.endsWith("98")) {
            throw new Unavailable("TEST-ONLY simulator: provider unavailable");
        }
        if (msisdn.endsWith("99")) {
            return new Answer(now.minusDays(2), NAME);
        }
        if (msisdn.endsWith("97")) {
            return new Answer(now.minusDays(400), NAME);
        }
        return new Answer(null, NAME);
    }
}
