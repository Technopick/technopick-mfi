package ke.co.technopick.mfi.core.ops.application;

import java.net.URI;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.Set;

/**
 * The rules that stop core banking starting with unsafe settings in production (ADR-0046). Pure:
 * every fact is passed in, so each rule is unit-tested. Rules apply unless the environment is
 * explicitly {@code test-only} or {@code development}; a missing setting therefore fails closed.
 */
public final class ProductionChecks {

    /** Allowed values of {@code mfi.environment}. */
    public static final Set<String> ENVIRONMENTS = Set.of("production", "test-only", "development");

    /** Words that mark a TEST-ONLY or developer credential, as used in this repository's examples. */
    private static final List<String> TEST_MARKERS = List.of("dev-only", "test-only", "e2e-only", "it-only", "ci-only",
            "change-me", "changeme");

    public record Settings(String environment, String dbUrl, String dbUser, String dbPassword, String issuerUri,
                           boolean jobsEnabled, boolean apiDocsEnabled) { }

    /** Facts read from the database as the application role. */
    public record DatabaseFacts(String role, boolean superuser, boolean bypassRls, boolean ownsSchemas, List<String> testTenants) { }

    private ProductionChecks() { }

    public static boolean enforced(String environment) {
        return !"test-only".equals(environment) && !"development".equals(environment);
    }

    /** Every problem found, in plain words; empty when the settings are safe. */
    public static List<String> problems(Settings s, DatabaseFacts db) {
        List<String> p = new ArrayList<>();
        if (!ENVIRONMENTS.contains(s.environment())) {
            p.add("mfi.environment (MFI_ENVIRONMENT) is '" + s.environment() + "'; use production, test-only or development");
            return p;
        }
        if (!enforced(s.environment())) {
            return p;
        }
        if (blank(s.dbPassword())) {
            p.add("the database password (MFI_DB_APP_PASSWORD) is empty");
        } else if (looksLikeTestSecret(s.dbPassword())) {
            p.add("the database password is a TEST-ONLY or example value; set it from the secret store");
        }
        if (!databaseLinkProtected(s.dbUrl())) {
            p.add("the database connection (MFI_DB_URL) to a remote host must use TLS: add sslmode=verify-full (or at least require)");
        }
        if (db.superuser()) {
            p.add("core banking connects to the database as superuser " + db.role() + "; use the application role mfi_app");
        }
        if (db.bypassRls()) {
            p.add("database role " + db.role() + " bypasses row-level security; tenant isolation would not hold");
        }
        if (db.ownsSchemas()) {
            p.add("database role " + db.role() + " owns the schemas; the application must not run as the schema owner");
        }
        if (!db.testTenants().isEmpty()) {
            p.add("TEST-ONLY tenants are present in this database: " + String.join(", ", db.testTenants()));
        }
        if (blank(s.issuerUri())) {
            p.add("no identity provider issuer is set (SPRING_SECURITY_OAUTH2_RESOURCESERVER_JWT_ISSUER_URI)");
        } else if (!s.issuerUri().toLowerCase(Locale.ROOT).startsWith("https://")) {
            p.add("the identity provider issuer must be https: " + s.issuerUri());
        }
        if (!s.jobsEnabled()) {
            p.add("background jobs are switched off (MFI_JOBS_ENABLED=false): end of day schedules, hold expiry and monitoring "
                    + "figures would silently stop");
        }
        if (s.apiDocsEnabled()) {
            p.add("the OpenAPI document is switched on (MFI_API_DOCS_ENABLED); keep it off in production");
        }
        return p;
    }

    static boolean looksLikeTestSecret(String secret) {
        String v = secret.toLowerCase(Locale.ROOT);
        return TEST_MARKERS.stream().anyMatch(v::contains);
    }

    /** A connection on the same machine may go without TLS; any other needs sslmode require or stricter. */
    static boolean databaseLinkProtected(String jdbcUrl) {
        if (blank(jdbcUrl) || !jdbcUrl.startsWith("jdbc:postgresql://")) {
            return false;
        }
        URI uri = URI.create(jdbcUrl.substring("jdbc:".length()));
        String host = uri.getHost() == null ? "" : uri.getHost().toLowerCase(Locale.ROOT);
        if (host.equals("localhost") || host.equals("127.0.0.1") || host.equals("[::1]") || host.equals("::1")) {
            return true;
        }
        String query = uri.getQuery() == null ? "" : uri.getQuery().toLowerCase(Locale.ROOT);
        return query.matches("(.*&)?sslmode=(require|verify-ca|verify-full)(&.*)?");
    }

    private static boolean blank(String v) {
        return v == null || v.isBlank();
    }
}
