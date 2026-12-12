package ke.co.technopick.mfi.core.lending;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors.jwt;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import com.jayway.jsonpath.JsonPath;
import java.math.BigDecimal;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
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
 * Capitalised arrears and restructure fees (increment 70, ADR-0070) on the small TEST-ONLY book: 12,000.00 loans at
 * 3% a month. Loans 3 and 4 were disbursed on 1 Sep and have paid nothing; one end of day (28 Nov) accrues their
 * overdue interest and charges the 200.00 flat penalties, so on 29 Nov both have interest and penalties overdue.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest
class LoanCapitalisationIntegrationTest {

    static final String T = "00000000-0000-0000-0000-0000000000c3";
    static final String L = "/api/v1/lending";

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

    static JdbcTemplate owner() {
        return new JdbcTemplate(new DriverManagerDataSource(PG.getJdbcUrl(), PG.getUsername(), PG.getPassword()));
    }

    static JwtRequestPostProcessor as(String subject, String role) {
        return jwt().jwt(j -> j.subject(subject).claim("tenant_id", T)).authorities(new SimpleGrantedAuthority("ROLE_" + role));
    }

    static final JwtRequestPostProcessor OFFICER = as("officer-1", "LOAN_OFFICER");
    static final JwtRequestPostProcessor MANAGER = as("mgr-1", "BRANCH_MANAGER");

    void seed() throws Exception {
        String sql = new String(LoanCapitalisationIntegrationTest.class.getResourceAsStream("/perf/perf-seed-TEST-ONLY.sql").readAllBytes(),
                StandardCharsets.UTF_8).replace("{T}", T).replace("{NS}", "10").replace("{NL}", "10");
        Path file = Files.createTempFile("capitalise-seed", ".sql");
        Files.writeString(file, sql);
        PG.copyFileToContainer(MountableFile.forHostPath(file), "/tmp/seed.sql");
        var r = PG.execInContainer("psql", "-v", "ON_ERROR_STOP=1", "-q", "-U", PG.getUsername(), "-d", PG.getDatabaseName(),
                "-f", "/tmp/seed.sql");
        assertEquals(0, r.getExitCode(), r.getStderr());
    }

    static String loan(int i) {
        return "LN-P%07d".formatted(i);
    }

    String request(String loan, String key, String terms, int expected) throws Exception {
        return mvc.perform(post(L + "/loans/" + loan + "/reschedules").with(OFFICER).contentType(MediaType.APPLICATION_JSON)
                .content("{\"idempotencyKey\":\"" + key + "\",\"reason\":\"Member's income fell; plan agreed at the branch\"," + terms + "}"))
            .andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }

    static List<Map<String, Object>> version(String loan, int v) {
        return owner().queryForList("""
                SELECT s.installment_no, s.due_date::text AS due, s.principal, s.interest FROM lending.schedule_installment s
                  JOIN lending.loan l ON l.tenant_id = s.tenant_id AND l.loan_id = s.loan_id
                 WHERE l.tenant_id = ?::uuid AND l.loan_number = ? AND s.schedule_version = ? ORDER BY s.installment_no
                """, T, loan, v);
    }

    static BigDecimal sum(List<Map<String, Object>> rows) {
        return rows.stream().map(r -> (BigDecimal) r.get("principal")).reduce(BigDecimal.ZERO, BigDecimal::add);
    }

    static BigDecimal number(String sql, Object... args) {
        return owner().queryForObject(sql, BigDecimal.class, args);
    }

    static BigDecimal overdueInterest(String loan) {
        return number("SELECT lending.loan_overdue_interest(?::uuid, loan_id, '2026-11-29') FROM lending.loan WHERE loan_number = ?", T, loan);
    }

    static BigDecimal penalties(String loan) {
        return number("SELECT lending.loan_penalty_unpaid(?::uuid, loan_id) FROM lending.loan WHERE loan_number = ?", T, loan);
    }

    static BigDecimal outstanding(String loan) {
        return number("SELECT lending.loan_principal_outstanding(?::uuid, loan_id) FROM lending.loan WHERE loan_number = ?", T, loan);
    }

    static String m(BigDecimal v) {
        return v.setScale(2, java.math.RoundingMode.HALF_EVEN).toPlainString();
    }

    @Test
    void arrearsAndTheFeeAreAddedToPrincipalWhenARestructureCapitalises() throws Exception {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(SecurityMockMvcConfigurers.springSecurity()).build();
        seed();
        JwtRequestPostProcessor finance = as("fin-1", "FINANCE");
        mvc.perform(post("/api/v1/end-of-day/run").with(as("ops-1", "OPERATIONS"))).andExpect(status().isOk());
        BigDecimal interest = overdueInterest(loan(3));
        BigDecimal penalty = penalties(loan(3));
        assertTrue(interest.signum() > 0 && penalty.signum() > 0, interest + " / " + penalty);
        String terms = "\"kind\":\"RESTRUCTURE\",\"instalments\":12,\"capitaliseArrears\":true";

        // Off by default: no capitalising, no fee. Only finance changes the settings.
        mvc.perform(get(L + "/restructure-settings").with(OFFICER)).andExpect(status().isOk())
            .andExpect(jsonPath("$.capitaliseAllowed").value(false)).andExpect(jsonPath("$.defaults").value(true));
        mvc.perform(post(L + "/loans/" + loan(3) + "/reschedules/preview").with(OFFICER).contentType(MediaType.APPLICATION_JSON)
                .content("{" + terms + "}")).andExpect(status().isConflict());
        String settings = "{\"capitaliseAllowed\":true,\"feeFlat\":200,\"feePercent\":1.5,\"feeMax\":1000}";
        mvc.perform(put(L + "/restructure-settings").with(MANAGER).contentType(MediaType.APPLICATION_JSON).content(settings))
            .andExpect(status().isForbidden());
        mvc.perform(put(L + "/restructure-settings").with(finance).contentType(MediaType.APPLICATION_JSON)
                .content(settings.replace("1.5", "11"))).andExpect(status().isBadRequest());
        mvc.perform(put(L + "/restructure-settings").with(finance).contentType(MediaType.APPLICATION_JSON).content(settings))
            .andExpect(status().isOk()).andExpect(jsonPath("$.capitaliseAllowed").value(true)).andExpect(jsonPath("$.feeFlat").value("200.00"))
            .andExpect(jsonPath("$.updatedBy").value("user:fin-1"));

        // The preview: overdue interest and penalties capitalised, fee 200 + 1.5% of 12,000 = 380.00, nothing left overdue but principal.
        BigDecimal newPrincipal = new BigDecimal("12380.00").add(interest).add(penalty);
        mvc.perform(post(L + "/loans/" + loan(3) + "/reschedules/preview").with(OFFICER).contentType(MediaType.APPLICATION_JSON)
                .content("{" + terms + "}"))
            .andExpect(status().isOk()).andExpect(jsonPath("$.capitaliseArrears").value(true))
            .andExpect(jsonPath("$.capitalisedInterest").value(m(interest))).andExpect(jsonPath("$.capitalisedPenalty").value(m(penalty)))
            .andExpect(jsonPath("$.fee").value("380.00")).andExpect(jsonPath("$.newPrincipal").value(m(newPrincipal)))
            .andExpect(jsonPath("$.outstandingPrincipal").value("12000.00"));
        mvc.perform(post(L + "/loans/" + loan(1) + "/reschedules/preview").with(OFFICER).contentType(MediaType.APPLICATION_JSON)
                .content("{\"kind\":\"PREPAYMENT\",\"amount\":\"100.00\",\"mode\":\"SHORTEN_TERM\",\"capitaliseArrears\":true}"))
            .andExpect(status().isBadRequest());
        String requested = request(loan(3), "cap-3", terms, 200);
        assertEquals(Boolean.TRUE, JsonPath.read(requested, "$.capitaliseArrears"));
        assertEquals("380.00", JsonPath.read(requested, "$.fee"));
        String id3 = JsonPath.read(requested, "$.rescheduleId");
        String approved = mvc.perform(post(L + "/reschedules/" + id3 + "/approve").with(MANAGER).contentType(MediaType.APPLICATION_JSON)
                .content("{}")).andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
        assertEquals("APPROVED", JsonPath.read(approved, "$.status"));
        assertEquals(m(interest), JsonPath.read(approved, "$.capitalisedInterest"));
        assertEquals(m(penalty), JsonPath.read(approved, "$.capitalisedPenalty"));
        assertEquals(0, newPrincipal.compareTo(sum(version(loan(3), 2))));
        assertEquals(0, newPrincipal.compareTo(outstanding(loan(3))));
        assertEquals(0, overdueInterest(loan(3)).signum());
        assertEquals(0, penalties(loan(3)).signum());
        assertEquals(0, new BigDecimal("380.00").compareTo(number("SELECT sum(amount) FROM ledger.journal_line WHERE account_code = "
                + "'4100-FEE-PROCESSING' AND side = 'C' AND entry_id = (SELECT fee_entry_id FROM lending.loan_capitalisation)")));

        // Without capitalising, the fee still applies and the arrears stay due.
        BigDecimal interest4 = overdueInterest(loan(4));
        String id4 = JsonPath.read(request(loan(4), "cap-4", "\"kind\":\"RESTRUCTURE\",\"instalments\":12", 200), "$.rescheduleId");
        mvc.perform(post(L + "/reschedules/" + id4 + "/approve").with(MANAGER).contentType(MediaType.APPLICATION_JSON).content("{}"))
            .andExpect(status().isOk()).andExpect(jsonPath("$.capitaliseArrears").value(false)).andExpect(jsonPath("$.fee").value("380.00"));
        assertEquals(0, new BigDecimal("12380").compareTo(sum(version(loan(4), 2))));
        assertEquals(0, interest4.compareTo(overdueInterest(loan(4))));

        // End of day runs over the new principal, and every control account reconciles.
        mvc.perform(post("/api/v1/end-of-day/run").with(as("ops-1", "OPERATIONS"))).andExpect(status().isOk())
            .andExpect(jsonPath("$.reconciliationDifferences").value(0));
        mvc.perform(get(L + "/loans/" + loan(3) + "/reschedules").with(OFFICER)).andExpect(status().isOk())
            .andExpect(jsonPath("$[0].capitalisedInterest").value(m(interest)));
    }
}
