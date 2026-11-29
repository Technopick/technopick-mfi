package ke.co.technopick.mfi.core.ops;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.HashMap;
import java.util.Map;
import java.util.UUID;
import ke.co.technopick.mfi.core.CoreBankingApplication;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.boot.builder.SpringApplicationBuilder;
import org.springframework.context.ConfigurableApplicationContext;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.datasource.DriverManagerDataSource;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;
import org.testcontainers.postgresql.PostgreSQLContainer;
import org.testcontainers.utility.MountableFile;

/**
 * Starting core banking in production mode (increment 46, ADR-0046): safe settings start; TEST-ONLY
 * tenants, TEST-ONLY passwords, a missing issuer and connecting as the schema owner each stop it.
 */
@Tag("integration")
@Testcontainers
class ProductionStartupIntegrationTest {

    static final String T = "00000000-0000-0000-0000-0000000000c3";

    @Container
    static final PostgreSQLContainer PG = new PostgreSQLContainer("postgres:17").withInitScript("db/test-init.sql");

    static JdbcTemplate owner() {
        return new JdbcTemplate(new DriverManagerDataSource(PG.getJdbcUrl(), PG.getUsername(), PG.getPassword()));
    }

    static Map<String, Object> production(String appUser, String appPassword) {
        Map<String, Object> p = new HashMap<>();
        p.put("mfi.environment", "production");
        p.put("server.port", "0");
        p.put("spring.datasource.url", PG.getJdbcUrl());
        p.put("spring.datasource.username", appUser);
        p.put("spring.datasource.password", appPassword);
        p.put("spring.flyway.url", PG.getJdbcUrl());
        p.put("spring.flyway.user", PG.getUsername());
        p.put("spring.flyway.password", PG.getPassword());
        // https and never contacted at startup (the decoder resolves the issuer on first use)
        p.put("spring.security.oauth2.resourceserver.jwt.issuer-uri", "https://idp.example.invalid/realms/technopick");
        p.put("mfi.jobs.enabled", "true");
        p.put("mfi.ops.metrics-interval", "PT1H");
        return p;
    }

    static ConfigurableApplicationContext start(Map<String, Object> properties) {
        // command-line arguments outrank config/application.yml on the test classpath (which sets test-only)
        String[] args = properties.entrySet().stream().map(e -> "--" + e.getKey() + "=" + e.getValue()).toArray(String[]::new);
        return new SpringApplicationBuilder(CoreBankingApplication.class).run(args);
    }

    static String messages(Throwable t) {
        StringBuilder b = new StringBuilder();
        for (Throwable c = t; c != null; c = c.getCause()) {
            b.append(c.getMessage()).append('\n');
        }
        return b.toString();
    }

    @Test
    void productionStartsOnlyWithSafeSettings() throws Exception {
        // TEST-ONLY: a strong password for the application role, generated for this run.
        String strong = "Pw" + UUID.randomUUID().toString().replace("-", "");
        owner().execute("ALTER ROLE mfi_app PASSWORD '" + strong + "'");

        try (ConfigurableApplicationContext ctx = start(production("mfi_app", strong))) {
            assertThat(ctx.isRunning()).isTrue();
        }

        // TEST-ONLY tenants in the database stop it.
        String sql = new String(ProductionStartupIntegrationTest.class.getResourceAsStream("/perf/perf-seed-TEST-ONLY.sql").readAllBytes(),
                StandardCharsets.UTF_8).replace("{T}", T).replace("{NS}", "2").replace("{NL}", "1");
        Path file = Files.createTempFile("prod-seed", ".sql");
        Files.writeString(file, sql);
        PG.copyFileToContainer(MountableFile.forHostPath(file), "/tmp/seed.sql");
        var r = PG.execInContainer("psql", "-v", "ON_ERROR_STOP=1", "-q", "-U", PG.getUsername(), "-d", PG.getDatabaseName(),
                "-f", "/tmp/seed.sql");
        assertThat(r.getExitCode()).as(r.getStderr()).isZero();
        assertThatThrownBy(() -> start(production("mfi_app", strong)))
            .satisfies(e -> assertThat(messages(e)).contains("refuses to start", "TEST-ONLY tenants are present", "TEST-PERF"));

        // A TEST-ONLY password and a plain-http issuer: every reason listed together. (With no issuer at all
        // the service cannot even build its token decoder and stops before these checks.)
        owner().execute("ALTER ROLE mfi_app PASSWORD 'it-only-not-a-secret'");
        Map<String, Object> weak = production("mfi_app", "it-only-not-a-secret");
        weak.put("spring.security.oauth2.resourceserver.jwt.issuer-uri", "http://keycloak.example.invalid/realms/technopick");
        weak.put("mfi.jobs.enabled", "false");
        assertThatThrownBy(() -> start(weak)).satisfies(e -> assertThat(messages(e))
            .contains("TEST-ONLY or example value", "issuer must be https", "background jobs are switched off", "TEST-PERF"));

        // Connecting as the schema owner (a superuser here) stops it.
        assertThatThrownBy(() -> start(production(PG.getUsername(), PG.getPassword()))).satisfies(e -> assertThat(messages(e))
            .contains("as superuser " + PG.getUsername(), "bypasses row-level security", "owns the schemas"));

        // An unknown environment name is refused rather than treated as safe.
        Map<String, Object> typo = production("mfi_app", "it-only-not-a-secret");
        typo.put("mfi.environment", "prod");
        assertThatThrownBy(() -> start(typo)).satisfies(e -> assertThat(messages(e)).contains("use production, test-only or development"));
    }
}
