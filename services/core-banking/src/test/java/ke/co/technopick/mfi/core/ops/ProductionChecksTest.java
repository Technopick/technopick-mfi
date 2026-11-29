package ke.co.technopick.mfi.core.ops;

import static org.assertj.core.api.Assertions.assertThat;

import java.util.List;
import ke.co.technopick.mfi.core.ops.application.ProductionChecks;
import ke.co.technopick.mfi.core.ops.application.ProductionChecks.DatabaseFacts;
import ke.co.technopick.mfi.core.ops.application.ProductionChecks.Settings;
import org.junit.jupiter.api.Test;

/** The production startup rules of core banking (ADR-0046). */
class ProductionChecksTest {

    static final DatabaseFacts SAFE_DB = new DatabaseFacts("mfi_app", false, false, false, List.of());

    static Settings safe() {
        return new Settings("production", "jdbc:postgresql://db.internal:5432/mfi?sslmode=verify-full", "mfi_app",
                "Zq8-from-the-secret-store", "https://idp.example.co.ke/realms/technopick", true, false);
    }

    @Test
    void safeSettingsPass() {
        assertThat(ProductionChecks.problems(safe(), SAFE_DB)).isEmpty();
    }

    @Test
    void localDatabaseMayGoWithoutTls() {
        Settings s = new Settings("production", "jdbc:postgresql://localhost:5432/mfi", "mfi_app", "Zq8-secret",
                "https://idp.example.co.ke/realms/technopick", true, false);
        assertThat(ProductionChecks.problems(s, SAFE_DB)).isEmpty();
    }

    @Test
    void everyUnsafeSettingIsReportedAtOnce() {
        Settings s = new Settings("production", "jdbc:postgresql://db.internal:5432/mfi?sslmode=prefer", "mfi_owner",
                "dev-only-change-me", "http://keycloak:8080/realms/technopick", false, true);
        DatabaseFacts db = new DatabaseFacts("mfi_owner", true, true, true, List.of("TEST-PERF"));
        List<String> p = ProductionChecks.problems(s, db);
        assertThat(p).hasSize(9);
        assertThat(String.join("\n", p)).contains("TEST-ONLY or example value", "must use TLS", "superuser mfi_owner",
                "bypasses row-level security", "owns the schemas", "TEST-PERF", "issuer must be https", "background jobs",
                "OpenAPI document");
    }

    @Test
    void missingSecretsFailClosed() {
        Settings s = new Settings("production", null, null, null, null, true, false);
        assertThat(ProductionChecks.problems(s, SAFE_DB)).hasSize(3)
            .anyMatch(x -> x.contains("password (MFI_DB_APP_PASSWORD) is empty"))
            .anyMatch(x -> x.contains("must use TLS"))
            .anyMatch(x -> x.contains("no identity provider issuer"));
    }

    @Test
    void testOnlyAndDevelopmentSkipTheRulesButUnknownValuesAreRefused() {
        Settings unsafe = new Settings("test-only", null, null, null, null, false, true);
        assertThat(ProductionChecks.problems(unsafe, SAFE_DB)).isEmpty();
        assertThat(ProductionChecks.problems(new Settings("development", null, null, null, null, false, true), SAFE_DB)).isEmpty();
        assertThat(ProductionChecks.problems(new Settings("prod", null, null, null, null, true, false), SAFE_DB))
            .singleElement().asString().contains("use production, test-only or development");
    }

    @Test
    void sslModeMustBeRequireOrStricter() {
        String base = "jdbc:postgresql://10.0.0.5:5432/mfi";
        for (String ok : List.of("?sslmode=require", "?sslmode=verify-ca", "?ApplicationName=x&sslmode=verify-full")) {
            assertThat(ProductionChecks.problems(withUrl(base + ok), SAFE_DB)).as(ok).isEmpty();
        }
        for (String bad : List.of("", "?sslmode=disable", "?sslmode=allow", "?sslmode=prefer", "?xsslmode=require")) {
            assertThat(ProductionChecks.problems(withUrl(base + bad), SAFE_DB)).as(bad).hasSize(1);
        }
    }

    static Settings withUrl(String url) {
        Settings s = safe();
        return new Settings(s.environment(), url, s.dbUser(), s.dbPassword(), s.issuerUri(), s.jobsEnabled(), s.apiDocsEnabled());
    }
}
