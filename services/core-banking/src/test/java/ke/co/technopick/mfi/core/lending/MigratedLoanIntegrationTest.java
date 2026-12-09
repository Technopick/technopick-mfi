package ke.co.technopick.mfi.core.lending;

import static org.hamcrest.Matchers.everyItem;
import static org.hamcrest.Matchers.hasItem;
import static org.hamcrest.Matchers.is;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors.jwt;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import java.math.BigDecimal;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.HashMap;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.http.MediaType;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.datasource.DriverManagerDataSource;
import org.springframework.security.core.authority.SimpleGrantedAuthority;
import org.springframework.security.oauth2.jwt.BadJwtException;
import org.springframework.security.oauth2.jwt.JwtDecoder;
import org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors.JwtRequestPostProcessor;
import org.springframework.security.test.web.servlet.setup.SecurityMockMvcConfigurers;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.setup.MockMvcBuilders;
import org.springframework.web.context.WebApplicationContext;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;
import org.testcontainers.postgresql.PostgreSQLContainer;
import org.testcontainers.utility.MountableFile;

/**
 * Running loans brought across from a previous system (increment 49, ADR-0049). The fictitious TEST-MAVUNO
 * Sacco is onboarded and migrated with the real tools (mfi-tenant-onboard.sh, mfi-migrate-balances.sh) and
 * the TEST-ONLY example files, inside the test database container. Its three loans then go through the
 * first two closes and an M-Pesa payment exactly like loans made here:
 * <ul>
 *   <li>L-501: current, 333.68 interest accrued to the cut-over date (3 Jan), 150.00 paid ahead, guaranteed;</li>
 *   <li>L-502: instalments of 1 Dec and 1 Jan unpaid (no penalty product);</li>
 *   <li>L-503: instalment of 10 Dec part-paid, a 200.00 penalty charged in the old system, guaranteed.</li>
 * </ul>
 * The first close (4 Jan) accrues one more day on each loan from the real disbursement and due dates
 * (17.57 + 1.94 + 9.82), charges no second flat penalty, takes arrears snapshots of 0, 34 and 25 days
 * past due, and reconciles to zero. A payment of 1,060.00 to L-502 clears its December instalment and
 * the next close shows it 4 days past due.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest
class MigratedLoanIntegrationTest {

    static final String L = "/api/v1/lending";
    static final Path REPO = Path.of("../..").toAbsolutePath().normalize();

    @Container
    static final PostgreSQLContainer PG = new PostgreSQLContainer("postgres:17").withInitScript("db/test-init.sql");

    @DynamicPropertySource
    static void database(DynamicPropertyRegistry r) {
        r.add("spring.datasource.url", PG::getJdbcUrl);
        r.add("spring.datasource.username", () -> "mfi_app");
        r.add("spring.datasource.password", () -> "it-only-not-a-secret");
        r.add("spring.flyway.url", PG::getJdbcUrl);
        r.add("spring.flyway.user", PG::getUsername);
        r.add("spring.flyway.password", PG::getPassword);
        r.add("mfi.jobs.enabled", () -> "false");
    }

    @TestConfiguration
    static class Config {
        @Bean
        JwtDecoder jwtDecoder() {
            return token -> {
                throw new BadJwtException("test decoder accepts no tokens");
            };
        }
    }

    @Autowired
    WebApplicationContext context;

    MockMvc mvc;
    String tenant;

    static JdbcTemplate owner() {
        return new JdbcTemplate(new DriverManagerDataSource(PG.getJdbcUrl(), PG.getUsername(), PG.getPassword()));
    }

    JwtRequestPostProcessor as(String subject, String role) {
        return jwt().jwt(j -> j.subject(subject).claim("tenant_id", tenant)).authorities(new SimpleGrantedAuthority("ROLE_" + role));
    }

    static String sh(String script) throws Exception {
        var r = PG.execInContainer("bash", "-c", script);
        assertEquals(0, r.getExitCode(), r.getStdout() + r.getStderr());
        return r.getStdout();
    }

    /** Onboards and migrates the TEST-ONLY Sacco with the shipped tools, as the runbooks describe. */
    void onboardAndMigrate() throws Exception {
        sh("mkdir -p /tmp/tools /tmp/mig /tmp/out");
        PG.copyFileToContainer(MountableFile.forHostPath(REPO.resolve("infrastructure/scripts/bash/mfi-tenant-onboard.sh")), "/tmp/tools/onboard.sh");
        PG.copyFileToContainer(MountableFile.forHostPath(REPO.resolve("infrastructure/scripts/bash/mfi-migrate-balances.sh")), "/tmp/tools/migrate.sh");
        PG.copyFileToContainer(MountableFile.forHostPath(REPO.resolve("infrastructure/onboarding/example-sacco-TEST-ONLY.json")), "/tmp/ex.json");
        try (var files = Files.list(REPO.resolve("infrastructure/migration/example-TEST-ONLY"))) {
            for (Path f : files.toList()) {
                PG.copyFileToContainer(MountableFile.forHostPath(f), "/tmp/mig/" + f.getFileName());
            }
        }
        String env = "cd /tmp && export PGUSER=" + PG.getUsername() + " PGDATABASE=" + PG.getDatabaseName() + " && ";
        sh(env + "bash /tmp/tools/onboard.sh /tmp/ex.json --operator 'Admin (TEST)' --apply"
                + " --expect-sha256 $(sha256sum /tmp/ex.json | cut -d' ' -f1) --out /tmp/out");
        tenant = owner().queryForObject("SELECT tenant_id::text FROM tenancy.tenant WHERE code = 'TEST-MAVUNO'", String.class);
        // finance sets up share capital in the app before migrating (directly here, TEST-ONLY)
        owner().execute("""
                SELECT set_config('app.tenant_id', '%1$s', false);
                INSERT INTO shares.share_settings (tenant_id, par_value, minimum_holding, gl_share_capital, gl_dividend_source,
                    gl_dividends_payable, gl_dividend_tax, dividend_tax_rate, updated_by)
                VALUES ('%1$s', 100, 1000, '3100-SHARE-CAPITAL', '3300-RETAINED-EARNINGS', '2410-DIVIDENDS-PAYABLE',
                    '2420-WHT-DIVIDENDS', 5, 'user:finance (TEST)');
                """.formatted(tenant));
        String dry = sh(env + "bash /tmp/tools/migrate.sh /tmp/mig --operator 'Admin (TEST)'");
        assertTrue(dry.contains("3 running loan(s) with 63479.69 principal outstanding and 2 guarantee(s)"), dry);
        Matcher hash = Pattern.compile("--expect-sha256 ([0-9a-f]{64})").matcher(dry);
        assertTrue(hash.find(), dry);
        String applied = sh(env + "bash /tmp/tools/migrate.sh /tmp/mig --operator 'Admin (TEST)' --apply --expect-sha256 "
                + hash.group(1) + " --out /tmp/out");
        assertTrue(applied.contains("RESULT: applied"), applied);
        assertTrue(sh("cat /tmp/out/TEST-MAVUNO-loan-numbers.csv").contains("L-501,LN27-0000001"));
    }

    Map<String, String> loanNumbers() {
        Map<String, String> m = new HashMap<>();
        owner().query("SELECT legacy_loan, loan_number FROM migration.loan_map WHERE tenant_id = ?::uuid",
                rs -> { m.put(rs.getString(1), rs.getString(2)); }, tenant);
        return m;
    }

    BigDecimal accrued(String loan, String day) {
        return owner().queryForObject("""
                SELECT coalesce(sum(a.amount), 0) FROM lending.loan_accrual a JOIN lending.loan l USING (tenant_id, loan_id)
                 WHERE l.tenant_id = ?::uuid AND l.loan_number = ? AND a.business_date = ?::date
                """, BigDecimal.class, tenant, loan, day);
    }

    int daysPastDue(String loan, String day) {
        return owner().queryForObject("""
                SELECT s.days_past_due FROM lending.arrears_snapshot s JOIN lending.loan l USING (tenant_id, loan_id)
                 WHERE l.tenant_id = ?::uuid AND l.loan_number = ? AND s.as_of = ?::date
                """, Integer.class, tenant, loan, day);
    }

    String closed(String day) {
        return owner().queryForObject("SELECT status FROM ledger.eod_run WHERE tenant_id = ?::uuid AND business_date = ?::date",
                String.class, tenant, day);
    }

    @Test
    void migratedLoansCloseAccrueAndTakePaymentsLikeLoansMadeHere() throws Exception {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(SecurityMockMvcConfigurers.springSecurity()).build();
        onboardAndMigrate();
        Map<String, String> n = loanNumbers();
        String l501 = n.get("L-501");
        String l502 = n.get("L-502");
        String l503 = n.get("L-503");
        var ops = as("ops-1", "OPERATIONS");
        var fin = as("fin-1", "FINANCE");
        var officer = as("lo-1", "LOAN_OFFICER");

        // As migrated: the schedule and the guarantee are there for staff.
        mvc.perform(get(L + "/loans/" + l501 + "/schedule").with(officer)).andExpect(status().isOk());
        mvc.perform(get(L + "/loans/" + l503 + "/guarantees").with(officer)).andExpect(status().isOk())
            .andExpect(jsonPath("$.locked").value("10000.00"));

        // First close, 4 Jan 2027: one more day of interest from the real dates; no second flat penalty.
        mvc.perform(post("/api/v1/end-of-day/run").with(ops)).andExpect(status().isOk());
        assertEquals("COMPLETED", closed("2027-01-04"));
        assertEquals(0, new BigDecimal("17.57").compareTo(accrued(l501, "2027-01-04")), "L-501: 544.43 x 20/31 - 333.68");
        assertEquals(0, new BigDecimal("1.94").compareTo(accrued(l502, "2027-01-04")), "L-502: 60.00 x 3/31 - 3.87");
        assertEquals(0, new BigDecimal("9.82").compareTo(accrued(l503, "2027-01-04")), "L-503: 304.44 x 25/31 - 235.70");
        assertEquals(0, owner().queryForObject("""
                SELECT count(*) FROM lending.penalty_charge WHERE tenant_id = ?::uuid AND business_date = date '2027-01-04'
                """, Integer.class, tenant));
        assertEquals(0, daysPastDue(l501, "2027-01-04"));
        assertEquals(34, daysPastDue(l502, "2027-01-04"));
        assertEquals(25, daysPastDue(l503, "2027-01-04"));
        assertEquals(0, new BigDecimal("29.33").compareTo(owner().queryForObject("""
                SELECT sum(CASE side WHEN 'C' THEN amount ELSE -amount END) FROM ledger.journal_line
                 WHERE tenant_id = ?::uuid AND account_code = '4000-INTEREST-INCOME'
                """, BigDecimal.class, tenant)), "interest income is only what accrued after the cut-over");
        mvc.perform(get("/api/v1/accounting/reconciliation").with(fin)).andExpect(status().isOk())
            .andExpect(jsonPath("$.results[*].difference").value(everyItem(is("0.00"))))
            .andExpect(jsonPath("$.results[*].checkCode").value(hasItem("LOAN_PRINCIPAL")));
        mvc.perform(get(L + "/loans/" + l503 + "/settlement").with(officer)).andExpect(status().isOk())
            .andExpect(jsonPath("$.principal").value("23184.24"))
            .andExpect(jsonPath("$.interest").value("245.52"));
        mvc.perform(get(L + "/loans/" + l503 + "/guarantees").with(officer)).andExpect(status().isOk())
            .andExpect(jsonPath("$.daysPastDue").value(25));

        // A payment by M-Pesa to a migrated loan clears its oldest instalment.
        mvc.perform(post("/api/v1/payments/mpesa/c2b").with(jwt().jwt(j -> j.subject("svc-integration"))
                    .authorities(new SimpleGrantedAuthority("ROLE_INTEGRATION")))
                .contentType(MediaType.APPLICATION_JSON).content("""
                    {"tenantId":"%s","transId":"TMIGR00001","shortCode":"600991","amount":"1060.00","currency":"KES",
                     "billRef":"%s","msisdnMasked":"2547*****002","transTime":"2027-01-05T10:15:00+03:00"}
                    """.formatted(tenant, l502)))
            .andExpect(status().isOk());
        mvc.perform(post("/api/v1/end-of-day/run").with(ops)).andExpect(status().isOk());
        assertEquals("COMPLETED", closed("2027-01-05"));
        assertEquals(4, daysPastDue(l502, "2027-01-05"), "the 1 Jan instalment is now the oldest unpaid");
        assertEquals(0, new BigDecimal("1.93").compareTo(accrued(l502, "2027-01-05")), "L-502: 60.00 x 4/31 - 5.81");
        mvc.perform(get("/api/v1/accounting/reconciliation").with(fin)).andExpect(status().isOk())
            .andExpect(jsonPath("$.results[*].difference").value(everyItem(is("0.00"))));
    }
}
