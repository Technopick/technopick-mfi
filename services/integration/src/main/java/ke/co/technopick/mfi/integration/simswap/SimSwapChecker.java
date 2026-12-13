package ke.co.technopick.mfi.integration.simswap;

import java.util.HashMap;
import java.util.List;
import java.util.Map;
import ke.co.technopick.mfi.integration.core.CoreClient;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.stereotype.Component;

/**
 * Claims the SIM-swap checks waiting in core, asks the provider and reports each answer or failure
 * (ADR-0080). Core decides what an answer means and when a failing check is held for a person; a
 * claim never reported is offered again by core, so a stop delays a check but never loses it.
 */
@Component
public class SimSwapChecker {

    private static final Logger LOG = LoggerFactory.getLogger(SimSwapChecker.class);
    static final String BASE = "/api/v1/integration/sim-swap-checks/";

    private final CoreClient core;
    private final ObjectProvider<SimSwapProvider> provider;
    private final SimSwapProperties props;

    public SimSwapChecker(CoreClient core, ObjectProvider<SimSwapProvider> provider, SimSwapProperties props) {
        this.core = core;
        this.provider = provider;
        this.props = props;
    }

    /** One round: returns how many checks were answered. */
    public int run() {
        SimSwapProvider p = provider.getIfAvailable();
        if (p == null) {
            LOG.warn("SIM-swap checks are on but no provider is configured (mfi.sim-swap.provider={}); nothing claimed",
                    props.provider());
            return 0;
        }
        List<Map<String, Object>> due = core.postForList(BASE + "due", Map.of("limit", props.batchSize()));
        int answered = 0;
        for (Map<String, Object> c : due) {
            String tenantId = String.valueOf(c.get("tenantId"));
            String checkId = String.valueOf(c.get("checkId"));
            try {
                SimSwapProvider.Answer a;
                try {
                    a = p.lastSwap(String.valueOf(c.get("msisdn")));
                } catch (SimSwapProvider.Unavailable e) {
                    core.post(BASE + checkId + "/failure", Map.of("tenantId", tenantId, "description", cut(e.getMessage(), 300)));
                    LOG.warn("SIM-swap check {} not answered: {}", checkId, e.getMessage());
                    continue;
                }
                Map<String, Object> body = new HashMap<>();
                body.put("tenantId", tenantId);
                body.put("lastSwapAt", a.lastSwapAt() == null ? null : a.lastSwapAt().toString());
                body.put("provider", cut(a.provider(), 40));
                core.post(BASE + checkId + "/result", body);
                answered++;
            } catch (RuntimeException e) {
                // Core offers the check again after a while.
                LOG.error("SIM-swap check {} could not be reported to core: {}", checkId, e.getClass().getSimpleName());
            }
        }
        return answered;
    }

    private static String cut(String s, int max) {
        String v = s == null ? "" : s;
        return v.length() <= max ? v : v.substring(0, max);
    }
}
