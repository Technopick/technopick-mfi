package ke.co.technopick.mfi.integration.startup;

import java.net.URI;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.Set;

/**
 * The rules that stop the integration runtime starting with unsafe settings in production
 * (ADR-0046). Pure: every fact is passed in. Rules apply unless the environment is explicitly
 * {@code test-only} or {@code development}, so a missing setting fails closed.
 */
public final class ProductionChecks {

    public static final Set<String> ENVIRONMENTS = Set.of("production", "test-only", "development");

    private static final List<String> TEST_MARKERS = List.of("dev-only", "test-only", "e2e-only", "it-only", "ci-only",
            "change-me", "changeme");
    private static final List<String> TEST_HOSTS = List.of("simulator", "localhost", "127.0.0.1");

    /** What the runtime is configured to do; secrets are only checked, never kept or logged. */
    public record Settings(String environment, String dbUrl, String dbPassword, String rabbitHost, String rabbitPassword,
                           boolean rabbitTls, String coreBaseUrl, String coreTokenUri, String coreClientSecret,
                           String darajaBaseUrl, String darajaCallbackBaseUrl, boolean darajaAllowInsecure,
                           boolean darajaSendingEnabled, List<String> darajaCallbackTokens, List<String> darajaCidrs,
                           List<String> ussdTokens, List<String> ussdCidrs,
                           boolean smsEnabled, String smsProviderUrl, String smsApiKey, String smsCallbackBaseUrl,
                           String smsDeliveryToken, List<String> smsCidrs) { }

    public record DatabaseFacts(String role, boolean superuser, boolean bypassRls) { }

    private ProductionChecks() { }

    public static boolean enforced(String environment) {
        return !"test-only".equals(environment) && !"development".equals(environment);
    }

    public static List<String> problems(Settings s, DatabaseFacts db) {
        List<String> p = new ArrayList<>();
        if (!ENVIRONMENTS.contains(s.environment())) {
            p.add("mfi.environment (MFI_ENVIRONMENT) is '" + s.environment() + "'; use production, test-only or development");
            return p;
        }
        if (!enforced(s.environment())) {
            return p;
        }
        secret(p, "the database password (MFI_DB_RELAY_PASSWORD)", s.dbPassword());
        if (!local(hostOf(s.dbUrl() == null ? null : s.dbUrl().replaceFirst("^jdbc:", ""))) && !sslRequired(s.dbUrl())) {
            p.add("the database connection (MFI_DB_URL) to a remote host must use TLS: add sslmode=verify-full (or at least require)");
        }
        if (db.superuser() || db.bypassRls()) {
            p.add("the relay connects to the database as " + db.role() + ", which is a superuser or bypasses row-level security;"
                    + " use mfi_relay");
        }
        secret(p, "the RabbitMQ password (MFI_RABBITMQ_PASSWORD)", s.rabbitPassword());
        if (!local(s.rabbitHost()) && !s.rabbitTls()) {
            p.add("RabbitMQ on another host (" + s.rabbitHost() + ") must use TLS (spring.rabbitmq.ssl.enabled=true)");
        }
        if (!httpsOrLocal(s.coreBaseUrl())) {
            p.add("the core banking URL (MFI_CORE_BASE_URL) must be https unless core runs on this machine: " + s.coreBaseUrl());
        }
        if (!https(s.coreTokenUri())) {
            p.add("the token URL for core banking (MFI_CORE_TOKEN_URI) must be set and https");
        }
        secret(p, "the client secret for core banking (MFI_CORE_CLIENT_SECRET)", s.coreClientSecret());

        if (s.darajaAllowInsecure()) {
            p.add("mfi.daraja.allow-insecure-test-endpoint is on; it exists only for the TEST-ONLY simulator");
        }
        if (s.darajaSendingEnabled()) {
            if (!https(s.darajaBaseUrl()) || testHost(s.darajaBaseUrl())) {
                p.add("M-Pesa sending is switched on but the Daraja URL (MFI_DARAJA_BASE_URL) is not a real https Daraja address: "
                        + s.darajaBaseUrl() + " - set it, or switch off the STK, B2C, reconciliation and status consumers");
            }
            if (!https(s.darajaCallbackBaseUrl()) || testHost(s.darajaCallbackBaseUrl())) {
                p.add("the public callback URL for M-Pesa (MFI_DARAJA_CALLBACK_BASE_URL) must be this runtime's public https address");
            }
        }
        callbacks(p, "M-Pesa", s.darajaCallbackTokens(), s.darajaCidrs());
        callbacks(p, "USSD", s.ussdTokens(), s.ussdCidrs());
        if (s.smsEnabled()) {
            if (!https(s.smsProviderUrl()) || testHost(s.smsProviderUrl())) {
                p.add("SMS is switched on but the provider URL (MFI_SMS_PROVIDER_URL) is not a real https address: " + s.smsProviderUrl());
            }
            secret(p, "the SMS provider key (MFI_SMS_API_KEY)", s.smsApiKey());
            if (!https(s.smsCallbackBaseUrl()) || testHost(s.smsCallbackBaseUrl())) {
                p.add("the public URL for SMS delivery reports (MFI_SMS_CALLBACK_BASE_URL) must be https");
            }
            callbacks(p, "SMS delivery report", s.smsDeliveryToken() == null ? List.of() : List.of(s.smsDeliveryToken()), s.smsCidrs());
        }
        return p;
    }

    /**
     * SIM-swap checks (ADR-0080): in production they are either off, or on with a real provider. The
     * simulator is TEST-ONLY; checks on with no provider would leave every guarded payout and PIN setup waiting.
     */
    public static List<String> simSwapProblems(String environment, boolean enabled, String provider) {
        List<String> p = new ArrayList<>();
        if (!ENVIRONMENTS.contains(environment) || !enforced(environment)) {
            return p;
        }
        String name = provider == null ? "none" : provider.strip().toLowerCase(Locale.ROOT);
        if ("simulator".equals(name)) {
            p.add("the SIM-swap provider (MFI_SIM_SWAP_PROVIDER) is the TEST-ONLY simulator");
        } else if (enabled && ("none".equals(name) || name.isEmpty())) {
            p.add("SIM-swap checks are switched on (MFI_SIM_SWAP_ENABLED) but no provider is configured;"
                    + " switch them off until a provider is chosen");
        }
        return p;
    }

    private static void callbacks(List<String> p, String what, List<String> tokens, List<String> cidrs) {
        if (tokens.isEmpty()) {
            return;
        }
        for (String t : tokens) {
            if (t == null || t.length() < 24 || looksLikeTestSecret(t)) {
                p.add("a " + what + " callback path token is shorter than 24 characters or a TEST-ONLY value; generate one in the secret store");
                break;
            }
        }
        if (cidrs.isEmpty()) {
            p.add(what + " callbacks are configured but no source ranges are allowed; every callback would be refused");
        }
        for (String c : cidrs) {
            if (c.endsWith("/0")) {
                p.add(what + " callbacks would be accepted from anywhere (" + c + "); list the provider's documented ranges");
            }
        }
    }

    private static void secret(List<String> p, String what, String value) {
        if (value == null || value.isBlank()) {
            p.add(what + " is empty");
        } else if (looksLikeTestSecret(value)) {
            p.add(what + " is a TEST-ONLY or example value; set it from the secret store");
        }
    }

    static boolean looksLikeTestSecret(String secret) {
        String v = secret.toLowerCase(Locale.ROOT);
        return TEST_MARKERS.stream().anyMatch(v::contains);
    }

    private static boolean https(String url) {
        return url != null && url.toLowerCase(Locale.ROOT).startsWith("https://") && hostOf(url) != null;
    }

    private static boolean httpsOrLocal(String url) {
        return https(url) || (url != null && url.startsWith("http://") && local(hostOf(url)));
    }

    private static boolean testHost(String url) {
        String host = hostOf(url);
        return host != null && TEST_HOSTS.stream().anyMatch(host::contains);
    }

    private static boolean local(String host) {
        return host != null && (host.equals("localhost") || host.equals("127.0.0.1") || host.equals("::1") || host.equals("[::1]"));
    }

    private static boolean sslRequired(String jdbcUrl) {
        if (jdbcUrl == null) {
            return false;
        }
        int q = jdbcUrl.indexOf('?');
        String query = q < 0 ? "" : jdbcUrl.substring(q + 1).toLowerCase(Locale.ROOT);
        return query.matches("(.*&)?sslmode=(require|verify-ca|verify-full)(&.*)?");
    }

    static String hostOf(String url) {
        if (url == null || url.isBlank()) {
            return null;
        }
        try {
            String h = URI.create(url.trim()).getHost();
            return h == null ? null : h.toLowerCase(Locale.ROOT);
        } catch (IllegalArgumentException e) {
            return null;
        }
    }
}
