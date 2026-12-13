package ke.co.technopick.mfi.integration.startup;

import static org.assertj.core.api.Assertions.assertThat;

import java.util.List;
import ke.co.technopick.mfi.integration.startup.ProductionChecks.DatabaseFacts;
import ke.co.technopick.mfi.integration.startup.ProductionChecks.Settings;
import org.junit.jupiter.api.Test;

/** The production startup rules of the integration runtime (ADR-0046). */
class ProductionChecksTest {

    static final DatabaseFacts RELAY = new DatabaseFacts("mfi_relay", false, false);
    static final String TOKEN = "Q2xpZW50LXBhdGgtdG9rZW4tZnJvbS1zZWNyZXQtc3RvcmU";

    /** A runtime with M-Pesa, USSD and SMS all configured safely. */
    static Settings safe() {
        return new Settings("production", "jdbc:postgresql://localhost:5432/mfi", "relay-secret-from-store", "localhost",
                "rabbit-secret-from-store", false, "http://localhost:8080", "https://idp.example.co.ke/realms/t/protocol/openid-connect/token",
                "client-secret-from-store", "https://api.safaricom.co.ke", "https://integration.example.co.ke", false, true,
                List.of(TOKEN), List.of("196.201.214.0/24"), List.of(TOKEN), List.of("41.90.0.0/16"),
                true, "https://sms.example.co.ke/api", "sms-key-from-store", "https://integration.example.co.ke", TOKEN,
                List.of("102.0.0.0/16"));
    }

    @Test
    void safeSettingsPass() {
        assertThat(ProductionChecks.problems(safe(), RELAY)).isEmpty();
    }

    @Test
    void theTestOnlyStackIsRefusedInProduction() {
        // the end-to-end stack's settings: simulator over http, insecure flag, e2e secrets, open callbacks
        Settings e2e = new Settings("production", "jdbc:postgresql://postgres:5432/mfi", "dev-only-change-me", "rabbitmq",
                "dev-only-change-me", false, "http://core:8080", "http://keycloak:8080/realms/technopick/protocol/openid-connect/token",
                "e2e-only-integration-secret", "http://daraja-simulator:18090", "http://integration:8081", true, true,
                List.of("e2e-only-paybill-token"), List.of("0.0.0.0/0"), List.of("e2e-only-ussd-token"), List.of(),
                true, "http://sms-simulator:18092", "e2e-only-key", "http://integration:8081", "short", List.of());
        String all = String.join("\n", ProductionChecks.problems(e2e, new DatabaseFacts("mfi_owner", true, true)));
        assertThat(all).contains("database password (MFI_DB_RELAY_PASSWORD) is a TEST-ONLY", "must use TLS", "superuser or bypasses",
                "RabbitMQ password", "RabbitMQ on another host", "core banking URL", "token URL", "client secret",
                "allow-insecure-test-endpoint", "not a real https Daraja address", "public callback URL for M-Pesa",
                "M-Pesa callback path token", "accepted from anywhere (0.0.0.0/0)", "USSD callbacks are configured but no source ranges",
                "SMS is switched on", "SMS provider key", "delivery reports", "SMS delivery report callback path token");
    }

    @Test
    void sendingOffNeedsNoDarajaAddress() {
        Settings s = safe();
        Settings off = new Settings(s.environment(), s.dbUrl(), s.dbPassword(), s.rabbitHost(), s.rabbitPassword(), s.rabbitTls(),
                s.coreBaseUrl(), s.coreTokenUri(), s.coreClientSecret(), null, null, false, false, List.of(), List.of(), List.of(),
                List.of(), false, null, null, null, null, List.of());
        assertThat(ProductionChecks.problems(off, RELAY)).isEmpty();
        Settings on = new Settings(s.environment(), s.dbUrl(), s.dbPassword(), s.rabbitHost(), s.rabbitPassword(), s.rabbitTls(),
                s.coreBaseUrl(), s.coreTokenUri(), s.coreClientSecret(), null, null, false, true, List.of(), List.of(), List.of(),
                List.of(), false, null, null, null, null, List.of());
        assertThat(ProductionChecks.problems(on, RELAY)).hasSize(2);
    }

    @Test
    void testOnlySkipsAndTyposAreRefused() {
        Settings s = safe();
        Settings testOnly = new Settings("test-only", null, null, "rabbitmq", null, false, "http://core:8080", null, null,
                "http://daraja-simulator:18090", "http://integration:8081", true, true, List.of("x"), List.of("0.0.0.0/0"),
                List.of(), List.of(), false, null, null, null, null, List.of());
        assertThat(ProductionChecks.problems(testOnly, new DatabaseFacts("x", true, true))).isEmpty();
        Settings typo = new Settings("Production", s.dbUrl(), s.dbPassword(), s.rabbitHost(), s.rabbitPassword(), s.rabbitTls(),
                s.coreBaseUrl(), s.coreTokenUri(), s.coreClientSecret(), s.darajaBaseUrl(), s.darajaCallbackBaseUrl(), false, true,
                s.darajaCallbackTokens(), s.darajaCidrs(), s.ussdTokens(), s.ussdCidrs(), s.smsEnabled(), s.smsProviderUrl(),
                s.smsApiKey(), s.smsCallbackBaseUrl(), s.smsDeliveryToken(), s.smsCidrs());
        assertThat(ProductionChecks.problems(typo, RELAY)).singleElement().asString().contains("use production, test-only or development");
    }

    @Test
    void simSwapNeedsARealProviderWhenOn() {
        assertThat(ProductionChecks.simSwapProblems("production", false, "none")).isEmpty();
        assertThat(ProductionChecks.simSwapProblems("production", true, "none")).singleElement().asString()
            .contains("no provider is configured");
        assertThat(ProductionChecks.simSwapProblems("production", false, "simulator")).singleElement().asString()
            .contains("TEST-ONLY simulator");
        assertThat(ProductionChecks.simSwapProblems("test-only", true, "simulator")).isEmpty();
    }
}
