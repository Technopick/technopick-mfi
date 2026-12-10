package ke.co.technopick.mfi.core.accounting;

import static org.hamcrest.Matchers.containsString;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors.jwt;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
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
 * Year-end close (increment 53, ADR-0053) on the small TEST-ONLY book: 10 savings accounts and 10 loans,
 * closed day by day from 28 November 2026 to 31 December 2026 (loan interest and penalties earned,
 * savings interest paid), then the year closed to retained earnings with maker-checker.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest
class YearEndCloseIntegrationTest {

    static final String T = "00000000-0000-0000-0000-0000000000c3";
    static final String P = "/api/v1/accounting/year-end";
    static final String RE = "3100-RETAINED-EARNINGS";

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

    static final JwtRequestPostProcessor FIN1 = as("fin-1", "FINANCE");
    static final JwtRequestPostProcessor FIN2 = as("fin-2", "FINANCE");
    static final JwtRequestPostProcessor SUP = as("sup-1", "SUPERVISOR");
    static final JwtRequestPostProcessor OPS = as("ops-1", "OPERATIONS");

    void seed() throws Exception {
        String sql = new String(YearEndCloseIntegrationTest.class.getResourceAsStream("/perf/perf-seed-TEST-ONLY.sql").readAllBytes(),
                StandardCharsets.UTF_8).replace("{T}", T).replace("{NS}", "10").replace("{NL}", "10");
        Path file = Files.createTempFile("ye-seed", ".sql");
        Files.writeString(file, sql);
        PG.copyFileToContainer(MountableFile.forHostPath(file), "/tmp/seed.sql");
        var r = PG.execInContainer("psql", "-v", "ON_ERROR_STOP=1", "-q", "-U", PG.getUsername(), "-d", PG.getDatabaseName(),
                "-f", "/tmp/seed.sql");
        assertEquals(0, r.getExitCode(), r.getStderr());
        owner().update("INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency) VALUES (?::uuid, ?, "
                + "'Retained earnings', 'EQUITY', 'KES')", T, RE);
    }

    String request(String key, int year, String account, int expected) throws Exception {
        return mvc.perform(post(P + "/closes").with(FIN1).contentType(MediaType.APPLICATION_JSON)
                .content("{\"idempotencyKey\":\"%s\",\"fiscalYear\":%d,\"retainedEarningsAccount\":\"%s\"}".formatted(key, year, account)))
            .andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }

    @Test
    void financeClosesTheYearToRetainedEarningsWithMakerChecker() throws Exception {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(SecurityMockMvcConfigurers.springSecurity()).build();
        seed();

        // January 2027 opened; every night closed up to and including 31 December 2026.
        mvc.perform(post("/api/v1/accounting/periods/next").with(FIN1)).andExpect(status().isOk())
            .andExpect(jsonPath("$.periodId").value("2027-01"));
        for (int i = 0; i < 34; i++) {
            mvc.perform(post("/api/v1/end-of-day/run").with(OPS)).andExpect(status().isOk());
        }
        assertEquals("2027-01-01", owner().queryForObject("SELECT current_date_::text FROM tenancy.business_date WHERE tenant_id = ?::uuid",
                String.class, T));

        // Not before every month of the year is closed; operations may not look; 2027 has no December yet.
        mvc.perform(get(P + "/preview?fiscalYear=2026").with(OPS)).andExpect(status().isForbidden());
        mvc.perform(get(P + "/preview?fiscalYear=2026").with(FIN1)).andExpect(status().isOk())
            .andExpect(jsonPath("$.closable").value(false))
            .andExpect(jsonPath("$.blocker").value(containsString("2026-08, 2026-09, 2026-10, 2026-11, 2026-12")));
        request("ye-early", 2026, RE, 409);
        request("ye-2027", 2027, RE, 409);
        for (String month : List.of("2026-08", "2026-09", "2026-10", "2026-11", "2026-12")) {
            mvc.perform(post("/api/v1/accounting/periods/" + month + "/close").with(FIN1).contentType(MediaType.APPLICATION_JSON)
                    .content("{\"note\":\"Closed for the year-end test\"}"))
                .andExpect(status().isOk()).andExpect(jsonPath("$.status").value("CLOSED"));
        }

        // The preview: what the year earned, per branch, equal to the year's income statement.
        String preview = mvc.perform(get(P + "/preview?fiscalYear=2026").with(SUP)).andExpect(status().isOk())
            .andExpect(jsonPath("$.closable").value(true)).andExpect(jsonPath("$.currency").value("KES"))
            .andExpect(jsonPath("$.problems.length()").value(0))
            .andReturn().getResponse().getContentAsString();
        String income = mvc.perform(get("/api/v1/accounting/income-statement?from=2026-01-01&to=2026-12-31").with(FIN1))
            .andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
        String net = JsonPath.read(preview, "$.netResult");
        assertEquals(JsonPath.<String>read(income, "$.totals[0].netProfit"), net);
        assertEquals(JsonPath.<String>read(income, "$.totals[0].totalIncome"), JsonPath.read(preview, "$.totalIncome"));
        assertTrue(new BigDecimal(JsonPath.<String>read(preview, "$.totalIncome")).signum() > 0, preview);
        assertTrue(new BigDecimal(JsonPath.<String>read(preview, "$.totalExpenses")).signum() > 0, preview);
        List<String> branchNets = JsonPath.read(preview, "$.branches[*].netResult");
        assertEquals(0, new BigDecimal(net).compareTo(branchNets.stream().map(BigDecimal::new).reduce(BigDecimal.ZERO, BigDecimal::add)));

        // Retained earnings must be a plain equity account; the request records the books; one at a time.
        request("ye-x", 2026, "2110-SAVINGS-CONTROL", 400);
        request("ye-x", 2026, "NO-SUCH-ACCOUNT", 400);
        String first = request("ye-1", 2026, RE, 200);
        String firstId = JsonPath.read(first, "$.closeId");
        assertEquals("REQUESTED", JsonPath.read(first, "$.status"));
        assertEquals(net, JsonPath.read(first, "$.netResult"));
        assertEquals(Boolean.TRUE, JsonPath.read(request("ye-1", 2026, RE, 200), "$.replayed"));
        request("ye-2", 2026, RE, 409);
        mvc.perform(get(P + "/preview?fiscalYear=2026").with(FIN1)).andExpect(status().isOk())
            .andExpect(jsonPath("$.closable").value(false)).andExpect(jsonPath("$.openCloseId").value(firstId));

        // The requester cannot decide; a rejection needs a reason.
        mvc.perform(post(P + "/closes/" + firstId + "/approve").with(FIN1)).andExpect(status().isForbidden());
        mvc.perform(post(P + "/closes/" + firstId + "/reject").with(FIN2).contentType(MediaType.APPLICATION_JSON).content("{}"))
            .andExpect(status().isBadRequest());
        mvc.perform(post(P + "/closes/" + firstId + "/reject").with(FIN2).contentType(MediaType.APPLICATION_JSON)
                .content("{\"reason\":\"Waiting for the auditors' adjustments\"}"))
            .andExpect(status().isOk()).andExpect(jsonPath("$.status").value("REJECTED"))
            .andExpect(jsonPath("$.decisionReason").value("Waiting for the auditors' adjustments"));

        // Asked again and approved by a supervisor: one entry dated 31 December into the closed December.
        String second = request("ye-3", 2026, RE, 200);
        String closeId = JsonPath.read(second, "$.closeId");
        String posted = mvc.perform(post(P + "/closes/" + closeId + "/approve").with(SUP)).andExpect(status().isOk())
            .andExpect(jsonPath("$.status").value("POSTED")).andExpect(jsonPath("$.decidedBy").value("user:sup-1"))
            .andExpect(jsonPath("$.netResult").value(net)).andReturn().getResponse().getContentAsString();
        String entryId = JsonPath.read(posted, "$.entryId");
        Map<String, Object> entry = owner().queryForMap("SELECT business_date::text AS d, source FROM ledger.journal_entry WHERE entry_id = ?::uuid",
                entryId);
        assertEquals("2026-12-31", entry.get("d"));
        assertEquals("YEAR_END", entry.get("source"));
        assertEquals(0, owner().queryForObject("SELECT count(*) FROM ledger.year_end_balances(?::uuid, '2026-12-31', NULL)", Integer.class, T));
        BigDecimal retained = owner().queryForObject("""
                SELECT sum(CASE side WHEN 'C' THEN amount ELSE -amount END) FROM ledger.journal_line
                 WHERE tenant_id = ?::uuid AND account_code = ?
                """, BigDecimal.class, T, RE);
        assertEquals(0, new BigDecimal(net).compareTo(retained));
        List<Map<String, Object>> lines = JsonPath.read(mvc.perform(get(P + "/closes/" + closeId + "/lines").with(FIN1))
            .andExpect(status().isOk()).andReturn().getResponse().getContentAsString(), "$");
        assertEquals(JsonPath.<Integer>read(posted, "$.lines"), lines.size());

        // After the close: the balance sheet holds the result in retained earnings and still balances; the year's
        // income statement is unchanged; the year cannot close twice; the next night runs cleanly.
        mvc.perform(get("/api/v1/accounting/balance-sheet?asOf=2026-12-31").with(FIN1)).andExpect(status().isOk())
            .andExpect(jsonPath("$.totals[0].unclosedEarnings").value("0.00")).andExpect(jsonPath("$.totals[0].balanced").value(true))
            .andExpect(jsonPath("$.equity[?(@.accountCode == '" + RE + "')].amount").value(org.hamcrest.Matchers.hasItem(net)));
        mvc.perform(get("/api/v1/accounting/income-statement?from=2026-01-01&to=2026-12-31").with(FIN1)).andExpect(status().isOk())
            .andExpect(jsonPath("$.totals[0].netProfit").value(net));
        request("ye-4", 2026, RE, 409);
        mvc.perform(get(P + "/closes").with(SUP)).andExpect(status().isOk())
            .andExpect(jsonPath("$[0].status").value("POSTED")).andExpect(jsonPath("$[1].status").value("REJECTED"));
        mvc.perform(post("/api/v1/end-of-day/run").with(OPS)).andExpect(status().isOk())
            .andExpect(jsonPath("$.reconciliationDifferences").value(0));
    }
}
