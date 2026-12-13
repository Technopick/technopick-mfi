package ke.co.technopick.mfi.core.accounting;

import static org.hamcrest.Matchers.containsString;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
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
        owner().update("""
                INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency) VALUES
                  (?::uuid, '3200-STATUTORY-RESERVE', 'Statutory reserve (TEST)', 'EQUITY', 'KES'),
                  (?::uuid, '3300-EDUCATION-FUND', 'Education fund (TEST)', 'EQUITY', 'KES'),
                  (?::uuid, '2800-HONORARIA-PAYABLE', 'Honoraria payable (TEST)', 'LIABILITY', 'KES')
                """, T, T, T);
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

        appropriate(net);
        statementForms(net);
    }

    /** Increment 64 (ADR-0064): Forms 6, 7 and 8 with comparatives, and the pre-closing trial balance. */
    void statementForms(String net) throws Exception {
        String R = "/api/v1/regulatory";
        // Map every account by its class, then the ones the forms show apart.
        String map = mvc.perform(get(R + "/statement-mapping").with(FIN1)).andExpect(status().isOk()).andReturn().getResponse()
            .getContentAsString();
        List<Map<String, Object>> unmapped = JsonPath.read(map, "$.unmapped");
        StringBuilder changes = new StringBuilder();
        for (Map<String, Object> a : unmapped) {
            String code = (String) a.get("accountCode");
            String line = switch ((String) a.get("accountClass")) {
                case "ASSET" -> "F6-6.5";
                case "LIABILITY" -> code.equals("2110-SAVINGS-CONTROL") ? "F6-7" : "F6-10.5";
                case "EQUITY" -> code.equals(RE) ? "F6-13.1" : code.equals(SR) ? "F6-14.1" : "F6-14.2";
                case "INCOME" -> "F7-3.4";
                default -> "F7-4.7";
            };
            changes.append(changes.isEmpty() ? "" : ",").append("{\"accountCode\":\"").append(code).append("\",\"lineRef\":\"").append(line)
                .append("\"}");
        }
        mvc.perform(put(R + "/statement-mapping").with(SUP).contentType(MediaType.APPLICATION_JSON).content("{\"changes\":[" + changes + "]}"))
            .andExpect(status().isForbidden());
        mvc.perform(put(R + "/statement-mapping").with(FIN1).contentType(MediaType.APPLICATION_JSON)
                .content("{\"changes\":[{\"accountCode\":\"" + RE + "\",\"lineRef\":\"F7-2.1\"}]}")).andExpect(status().isBadRequest());
        mvc.perform(put(R + "/statement-mapping").with(FIN1).contentType(MediaType.APPLICATION_JSON).content("{\"changes\":[" + changes + "]}"))
            .andExpect(status().isOk()).andExpect(jsonPath("$.unmapped").isEmpty());

        // Form 6 at 31 Dec 2026, pre-closing: the year's surplus apart from prior years' retained earnings; balanced; 2025 empty.
        String f6 = mvc.perform(get(R + "/forms/financial-position?asOf=2026-12-31").with(SUP)).andExpect(status().isOk())
            .andReturn().getResponse().getContentAsString();
        assertEquals(Boolean.TRUE, JsonPath.read(f6, "$.balanced"));
        assertEquals("2025-12-31", JsonPath.read(f6, "$.priorAsOf"));
        assertEquals(List.of(net), JsonPath.read(f6, "$.rows[?(@.ref == '13.2')].current"));
        assertEquals(List.of("0.00"), JsonPath.read(f6, "$.rows[?(@.ref == '13.1')].current"));
        assertEquals(List.of("0.00"), JsonPath.read(f6, "$.rows[?(@.label == 'Total assets')].prior"));
        assertEquals(JsonPath.<List<String>>read(f6, "$.rows[?(@.label == 'Total assets')].current"),
                JsonPath.read(f6, "$.rows[?(@.label == 'Total liabilities and equity')].current"));
        // After the appropriation (2 Jan 2027) the reserve holds the statutory share and 13.1 the rest of 2026's surplus.
        String f6b = mvc.perform(get(R + "/forms/financial-position?asOf=2027-01-01").with(FIN1)).andExpect(status().isOk())
            .andReturn().getResponse().getContentAsString();
        assertEquals(Boolean.TRUE, JsonPath.read(f6b, "$.balanced"));

        // Form 7: line 14 equals the ledger's net income for the year; the prior year is empty.
        String f7 = mvc.perform(get(R + "/forms/comprehensive-income?asOf=2026-12-31").with(FIN1)).andExpect(status().isOk())
            .andReturn().getResponse().getContentAsString();
        assertEquals(List.of(net), JsonPath.read(f7, "$.rows[?(@.ref == '14')].current"));
        assertEquals(List.of("0.00"), JsonPath.read(f7, "$.rows[?(@.ref == '14')].prior"));
        assertEquals(Boolean.TRUE, JsonPath.read(f7, "$.balanced"));
        assertEquals("2026-01-01", JsonPath.read(f7, "$.from"));

        // Form 8: capital and liquidity for both years; with no insiders registered, part 2 is 0 and the notes say so.
        String f8 = mvc.perform(get(R + "/forms/other-disclosures?asOf=2026-12-31").with(FIN1)).andExpect(status().isOk())
            .andReturn().getResponse().getContentAsString();
        assertEquals(1, JsonPath.<List<?>>read(f8, "$.rows[?(@.ref == '4.1')]").size());
        assertEquals(List.of("0.00"), JsonPath.<List<String>>read(f8, "$.rows[?(@.ref == '2.3')].current"));
        assertTrue(JsonPath.<List<String>>read(f8, "$.notes").stream().anyMatch(n -> n.startsWith("No insiders are registered")));

        // The pre-closing trial balance shows the year's income and expenses; the ordinary one at 31 Dec does not.
        String closed = mvc.perform(get("/api/v1/accounting/trial-balance?asOf=2026-12-31").with(FIN1)).andExpect(status().isOk())
            .andReturn().getResponse().getContentAsString();
        String pre = mvc.perform(get("/api/v1/accounting/trial-balance?asOf=2026-12-31&preClosing=true").with(FIN1)).andExpect(status().isOk())
            .andExpect(jsonPath("$.preClosing").value(true)).andExpect(jsonPath("$.totals[0].balanced").value(true))
            .andReturn().getResponse().getContentAsString();
        assertTrue(JsonPath.<List<?>>read(closed, "$.accounts[?(@.accountClass == 'INCOME')]").isEmpty());
        assertTrue(!JsonPath.<List<?>>read(pre, "$.accounts[?(@.accountClass == 'INCOME')]").isEmpty());

        // The register: annual forms at the year end, due three months later; Form 7 monthly.
        mvc.perform(post(R + "/submissions").with(FIN1).contentType(MediaType.APPLICATION_JSON)
                .content("{\"returnCode\":\"FORM6_FINANCIAL_POSITION\",\"periodEnd\":\"2026-11-30\"}")).andExpect(status().isBadRequest());
        mvc.perform(post(R + "/submissions").with(FIN1).contentType(MediaType.APPLICATION_JSON)
                .content("{\"returnCode\":\"FORM6_FINANCIAL_POSITION\",\"periodEnd\":\"2026-12-31\"}")).andExpect(status().isOk())
            .andExpect(jsonPath("$.dueDate").value("2027-03-31")).andExpect(jsonPath("$.form").value("Form 6"));
        mvc.perform(post(R + "/submissions").with(FIN1).contentType(MediaType.APPLICATION_JSON)
                .content("{\"returnCode\":\"FORM7_COMPREHENSIVE_INCOME\",\"periodEnd\":\"2026-11-30\"}")).andExpect(status().isOk())
            .andExpect(jsonPath("$.dueDate").value("2026-12-15"));
        mvc.perform(post(R + "/submissions").with(FIN1).contentType(MediaType.APPLICATION_JSON)
                .content("{\"returnCode\":\"FORM8_OTHER_DISCLOSURES\",\"periodEnd\":\"2026-12-31\"}")).andExpect(status().isOk())
            .andExpect(jsonPath("$.dueDate").value("2027-03-31"));
    }

    String appropriation(String key, String lines, int expected) throws Exception {
        return mvc.perform(post(A).with(FIN1).contentType(MediaType.APPLICATION_JSON).content("""
                {"idempotencyKey":"%s","fiscalYear":2026,"branchCode":"NBO01","resolution":"AGM 2027 resolution 4 (TEST)","lines":[%s]}
                """.formatted(key, lines))).andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }

    static String line(String purpose, String account, String amount, String text) {
        return "{\"purpose\":\"%s\",\"accountCode\":\"%s\",\"amount\":%s,\"narrative\":\"%s\"}".formatted(purpose, account, amount, text);
    }

    static final String A = "/api/v1/accounting/appropriations";
    static final String SR = "3200-STATUTORY-RESERVE";

    /** Increment 62 (ADR-0062): the closed 2026 result appropriated to the statutory reserve and as resolved. */
    void appropriate(String net) throws Exception {
        BigDecimal surplus = new BigDecimal(net);
        assertTrue(surplus.signum() > 0, "the TEST-ONLY book is expected to make a surplus in 2026: " + net);
        String minimum = surplus.multiply(new BigDecimal("20")).setScale(0, java.math.RoundingMode.CEILING).movePointLeft(2).toPlainString();

        // Settings: finance only; an equity account of its own (not a liability, not retained earnings); 20% by default.
        String settings = "{\"statutoryReserveAccount\":\"%s\",\"statutoryPct\":20}";
        mvc.perform(put(A + "/settings").with(SUP).contentType(MediaType.APPLICATION_JSON).content(settings.formatted(SR)))
            .andExpect(status().isForbidden());
        mvc.perform(get(A + "/settings").with(FIN1)).andExpect(status().isOk()).andExpect(jsonPath("$.configured").value(false))
            .andExpect(jsonPath("$.statutoryPct").value("20.00"));
        mvc.perform(put(A + "/settings").with(FIN1).contentType(MediaType.APPLICATION_JSON).content(settings.formatted("2800-HONORARIA-PAYABLE")))
            .andExpect(status().isBadRequest());
        mvc.perform(put(A + "/settings").with(FIN1).contentType(MediaType.APPLICATION_JSON).content(settings.formatted(RE)))
            .andExpect(status().is(422)).andExpect(jsonPath("$.code").value("APPROPRIATION_SETTINGS"));
        mvc.perform(put(A + "/settings").with(FIN1).contentType(MediaType.APPLICATION_JSON).content(settings.formatted(SR)))
            .andExpect(status().isOk()).andExpect(jsonPath("$.statutoryReserveAccount").value(SR))
            .andExpect(jsonPath("$.updatedBy").value("user:fin-1"));

        // Preview: the closed result and the statutory minimum; an open year cannot be appropriated.
        mvc.perform(get(A + "/preview?fiscalYear=2026").with(SUP)).andExpect(status().isOk())
            .andExpect(jsonPath("$.closed").value(true)).andExpect(jsonPath("$.netResult").value(net))
            .andExpect(jsonPath("$.statutoryMinimum").value(minimum)).andExpect(jsonPath("$.retainedEarningsBalance").value(net))
            .andExpect(jsonPath("$.blockers").isEmpty());
        mvc.perform(get(A + "/preview?fiscalYear=2027").with(FIN1)).andExpect(status().isOk())
            .andExpect(jsonPath("$.closed").value(false)).andExpect(jsonPath("$.blockers[0]").value(containsString("not closed")));

        // Requests: too little to the statutory reserve, or more than retained earnings holds, is refused.
        String shortOne = new BigDecimal(minimum).subtract(new BigDecimal("0.01")).toPlainString();
        assertTrue(appropriation("ap-1", line("STATUTORY_RESERVE", SR, shortOne, "Statutory reserve"), 409).contains("statutory reserve"));
        String tooMuch = surplus.add(BigDecimal.ONE).toPlainString();
        assertTrue(appropriation("ap-2", line("STATUTORY_RESERVE", SR, tooMuch, "Statutory reserve"), 409).contains("cannot be appropriated"));
        String good = appropriation("ap-3", String.join(",", line("STATUTORY_RESERVE", SR, minimum, "Statutory reserve 20%"),
                line("OTHER_RESERVE", "3300-EDUCATION-FUND", "100.00", "Education fund"),
                line("PAYABLE", "2800-HONORARIA-PAYABLE", "50.00", "Honoraria")), 200);
        String id = JsonPath.read(good, "$.appropriationId");
        BigDecimal total = new BigDecimal(minimum).add(new BigDecimal("150.00"));
        assertEquals(total.setScale(2).toPlainString(), JsonPath.read(good, "$.total"));
        assertEquals(3, JsonPath.<List<?>>read(good, "$.lines").size());
        assertEquals(id, JsonPath.read(appropriation("ap-3", line("STATUTORY_RESERVE", SR, minimum, "x"), 200), "$.appropriationId"));
        appropriation("ap-4", line("STATUTORY_RESERVE", SR, minimum, "Statutory reserve"), 409);

        // The requester cannot approve; a second finance user posts one entry on the business date.
        mvc.perform(post(A + "/" + id + "/approve").with(FIN1)).andExpect(status().isForbidden());
        String posted = mvc.perform(post(A + "/" + id + "/approve").with(FIN2)).andExpect(status().isOk())
            .andExpect(jsonPath("$.status").value("POSTED")).andExpect(jsonPath("$.decidedBy").value("user:fin-2"))
            .andReturn().getResponse().getContentAsString();
        Map<String, Object> entry = owner().queryForMap("""
                SELECT e.source, e.business_date = b.current_date_ AS today FROM ledger.journal_entry e
                  JOIN tenancy.business_date b ON b.tenant_id = e.tenant_id WHERE e.entry_id = ?::uuid
                """, (String) JsonPath.read(posted, "$.entryId"));
        assertEquals("APPROPRIATION", entry.get("source"));
        assertEquals(Boolean.TRUE, entry.get("today"));
        BigDecimal retained = owner().queryForObject("SELECT ledger.credit_balance(?::uuid, ?)", BigDecimal.class, T, RE);
        assertEquals(0, surplus.subtract(total).compareTo(retained));
        assertEquals(0, new BigDecimal(minimum).compareTo(owner().queryForObject("SELECT ledger.credit_balance(?::uuid, ?)",
                BigDecimal.class, T, SR)));
        mvc.perform(get(A + "/preview?fiscalYear=2026").with(FIN1)).andExpect(status().isOk())
            .andExpect(jsonPath("$.alreadyAppropriated").value(true)).andExpect(jsonPath("$.statutoryReserveBalance").value(minimum));
        appropriation("ap-5", line("STATUTORY_RESERVE", SR, minimum, "Again"), 409);
        mvc.perform(get(A).with(SUP)).andExpect(status().isOk()).andExpect(jsonPath("$[0].status").value("POSTED"))
            .andExpect(jsonPath("$[0].lines[2].accountName").value("Honoraria payable (TEST)"));

        // Nothing comes out of the statutory reserve (Co-operative Societies Rules, rule 37(3)).
        assertThrows(Exception.class, () -> owner().execute("""
                BEGIN;
                INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
                SELECT tenant_id, '7e000000-0000-0000-0000-000000000001', 'withdraw-reserve', current_date_, 'MANUAL', 'x', 'test'
                  FROM tenancy.business_date WHERE tenant_id = '%1$s';
                INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
                  ('%1$s', '7e000000-0000-0000-0000-000000000001', 1, '%2$s', 'D', 10, 'KES', 'NBO01'),
                  ('%1$s', '7e000000-0000-0000-0000-000000000001', 2, '1000-VAULT-NBO01', 'C', 10, 'KES', 'NBO01');
                COMMIT;
                """.formatted(T, SR)));
        mvc.perform(get("/api/v1/accounting/balance-sheet?asOf=2027-01-01").with(FIN1)).andExpect(status().isOk())
            .andExpect(jsonPath("$.totals[0].balanced").value(true));
    }
}
