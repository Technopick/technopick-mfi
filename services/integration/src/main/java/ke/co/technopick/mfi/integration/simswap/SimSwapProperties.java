package ke.co.technopick.mfi.integration.simswap;

import org.springframework.boot.context.properties.ConfigurationProperties;

/**
 * SIM-swap checks (ADR-0080). Off until a provider is chosen and approved; the only provider built so
 * far is the TEST-ONLY simulator, which the production startup checks refuse.
 *
 * @param enabled        whether this runtime claims checks from core and answers them
 * @param provider       {@code none} or {@code simulator} (TEST-ONLY); a real provider's adapter is added when chosen
 * @param pollIntervalMs how often to ask core for checks waiting for an answer
 * @param batchSize      checks per claim (1 to 100)
 */
@ConfigurationProperties("mfi.sim-swap")
public record SimSwapProperties(boolean enabled, String provider, long pollIntervalMs, int batchSize) {

    public SimSwapProperties {
        provider = provider == null || provider.isBlank() ? "none" : provider.strip();
        pollIntervalMs = pollIntervalMs <= 0 ? 5000 : pollIntervalMs;
        batchSize = batchSize < 1 || batchSize > 100 ? 20 : batchSize;
    }
}
