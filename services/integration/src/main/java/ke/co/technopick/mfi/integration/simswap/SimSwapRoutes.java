package ke.co.technopick.mfi.integration.simswap;

import org.apache.camel.builder.RouteBuilder;
import org.springframework.stereotype.Component;

/** {@code sim-swap-checker}: timer that answers core's SIM-swap checks (ADR-0080); off unless {@code mfi.sim-swap.enabled}. */
@Component
public class SimSwapRoutes extends RouteBuilder {

    @Override
    public void configure() {
        from("timer:sim-swap-checker?period={{mfi.sim-swap.poll-interval-ms}}&delay=4000")
            .routeId("sim-swap-checker")
            .autoStartup("{{mfi.sim-swap.enabled}}")
            .bean(SimSwapChecker.class, "run");
    }
}
