package ke.co.technopick.mfi.core.regulatory;

import static org.hamcrest.Matchers.containsString;
import static org.hamcrest.Matchers.hasItem;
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
 * SASRA returns in the official layout and their register (increment 63, ADR-0063) over the small TEST-ONLY book
 * closed to 30 November 2026: Form 3 deposit return, Form 5 investment return, and a return prepared, signed by two
 * other people (refused when the figures changed meanwhile), withdrawn, prepared again, certified and submitted.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest
class SasraReturnsIntegrationTest {

    static final String T = "00000000-0000-0000-0000-0000000000c3"; // the seed's tenant id placeholder value
    static final String P = "/api/v1/regulatory";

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

    static final JwtRequestPostProcessor FINANCE = as("finance-1", "FINANCE");

    void seed() throws Exception {
        String sql = new String(SasraReturnsIntegrationTest.class.getResourceAsStream("/perf/perf-seed-TEST-ONLY.sql").readAllBytes(),
                StandardCharsets.UTF_8).replace("{T}", T).replace("{NS}", "10").replace("{NL}", "10");
        Path file = Files.createTempFile("sasra-seed", ".sql");
        Files.writeString(file, sql);
        PG.copyFileToContainer(MountableFile.forHostPath(file), "/tmp/seed.sql");
        var r = PG.execInContainer("psql", "-v", "ON_ERROR_STOP=1", "-q", "-U", PG.getUsername(), "-d", PG.getDatabaseName(),
                "-f", "/tmp/seed.sql");
        assertEquals(0, r.getExitCode(), r.getStderr());
        owner().execute("""
            INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency) VALUES
              ('%1$s', '3000-MEMBER-SHARES', 'Members'' shares', 'EQUITY', 'KES'),
              ('%1$s', '1300-BANK', 'Bank current account', 'ASSET', 'KES'),
              ('%1$s', '1500-LAND-BUILDINGS', 'Land and buildings', 'ASSET', 'KES'),
              ('%1$s', '1510-EQUIPMENT', 'Furniture and equipment', 'ASSET', 'KES'),
              ('%1$s', '1400-CORPORATE-BONDS', 'Corporate bonds', 'ASSET', 'KES');
            INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor) VALUES
              ('%1$s', 'bbbbbbbb-0000-0000-0000-000000000001', 'sasra-test-capital', '2026-11-02', 'MIGRATION', 'test', 'test:migration');
            INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
              ('%1$s', 'bbbbbbbb-0000-0000-0000-000000000001', 1, '1300-BANK', 'D', 1850000, 'KES', 'NBO01'),
              ('%1$s', 'bbbbbbbb-0000-0000-0000-000000000001', 2, '1500-LAND-BUILDINGS', 'D', 60000, 'KES', 'NBO01'),
              ('%1$s', 'bbbbbbbb-0000-0000-0000-000000000001', 3, '1510-EQUIPMENT', 'D', 40000, 'KES', 'NBO01'),
              ('%1$s', 'bbbbbbbb-0000-0000-0000-000000000001', 4, '1400-CORPORATE-BONDS', 'D', 50000, 'KES', 'NBO01'),
              ('%1$s', 'bbbbbbbb-0000-0000-0000-000000000001', 5, '3000-MEMBER-SHARES', 'C', 2000000, 'KES', 'NBO01');
            """.formatted(T));
    }

    static final JwtRequestPostProcessor FIN2 = as("finance-2", "FINANCE");
    static final JwtRequestPostProcessor SUP = as("sup-1", "SUPERVISOR");

    static String mapping(String... pairs) {
        StringBuilder b = new StringBuilder("{\"changes\":[");
        for (int i = 0; i < pairs.length; i += 2) {
            b.append(i == 0 ? "" : ",").append("{\"accountCode\":\"").append(pairs[i]).append("\",\"line\":\"").append(pairs[i + 1])
                .append("\"}");
        }
        return b.append("]}").toString();
    }

    static final String SETTINGS = """
        {"minCoreCapital":"10000000","minCoreToAssetsPct":"10","minInstitutionalToAssetsPct":"8","minCoreToDepositsPct":"8",
         "minLiquidityPct":"15","watchMaxDpd":30,"substandardMaxDpd":180,"doubtfulMaxDpd":360,"provisionPerformingPct":"1",
         "provisionWatchPct":"5","provisionSubstandardPct":"25","provisionDoubtfulPct":"50","provisionLossPct":"100",
         "includeCurrentYearSurplus":false,"interestSuspensionEnabled":false,"interestSuspenseAccount":null}
        """;

    String prepare(JwtRequestPostProcessor who, String code, String periodEnd, int expected) throws Exception {
        return mvc.perform(post(P + "/submissions").with(who).contentType(MediaType.APPLICATION_JSON)
                .content("{\"returnCode\":\"%s\",\"periodEnd\":\"%s\"}".formatted(code, periodEnd)))
            .andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }

    String json(String url) throws Exception {
        return mvc.perform(get(url).with(FINANCE)).andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
    }

    @Test
    void sasraReturnsInTheOfficialLayoutArePreparedSignedAndSubmitted() throws Exception {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(SecurityMockMvcConfigurers.springSecurity()).build();
        seed();
        for (String day : List.of("2026-11-28", "2026-11-29", "2026-11-30")) {
            mvc.perform(post("/api/v1/end-of-day/run").with(as("ops-1", "OPERATIONS"))).andExpect(status().isOk())
                .andExpect(jsonPath("$.closedDate").value(day));
        }

        // Form 3: ten savings accounts, seven under 50,000 and three from 50,000 to 100,000, with accrued interest.
        String deposits = json(P + "/deposit-return?asOf=2026-11-30");
        assertEquals(10, JsonPath.<Integer>read(deposits, "$.totalAccounts"));
        assertEquals(15, JsonPath.<List<?>>read(deposits, "$.rows").size());
        assertEquals(List.of(7), JsonPath.read(deposits, "$.rows[?(@.band == 1 && @.depositType == 'SAVINGS')].accounts"));
        assertEquals(List.of(3), JsonPath.read(deposits, "$.rows[?(@.band == 2 && @.depositType == 'SAVINGS')].accounts"));
        assertEquals(List.of(0), JsonPath.read(deposits, "$.rows[?(@.band == 1 && @.depositType == 'NON_WITHDRAWABLE')].accounts"));
        BigDecimal control = owner().queryForObject("""
                SELECT COALESCE(sum(CASE l.side WHEN 'C' THEN l.amount ELSE -l.amount END), 0) FROM ledger.journal_line l
                  JOIN ledger.journal_entry e ON e.tenant_id = l.tenant_id AND e.entry_id = l.entry_id
                 WHERE l.tenant_id = ?::uuid AND l.account_code = '2110-SAVINGS-CONTROL' AND e.business_date <= '2026-11-30'
                """, BigDecimal.class, T);
        assertEquals(0, control.add(new BigDecimal(JsonPath.<String>read(deposits, "$.accruedInterestIncluded")))
            .compareTo(new BigDecimal(JsonPath.<String>read(deposits, "$.totalAmount"))), "deposits = ledger balances + accrued interest");
        assertEquals(new BigDecimal(JsonPath.<String>read(deposits, "$.totalAmount")).movePointLeft(3).setScale(0, java.math.RoundingMode.HALF_UP)
            .toPlainString(), JsonPath.read(deposits, "$.totalAmountThousands"));
        mvc.perform(get(P + "/deposit-return?asOf=2026-12-01").with(FINANCE)).andExpect(status().isBadRequest());
        mvc.perform(get(P + "/deposit-return").with(as("teller-1", "TELLER"))).andExpect(status().isForbidden());

        // Which savings products are non-withdrawable deposits: finance decides.
        mvc.perform(put(P + "/deposit-products/SAVP").with(SUP).contentType(MediaType.APPLICATION_JSON)
                .content("{\"depositType\":\"NON_WITHDRAWABLE\"}")).andExpect(status().isForbidden());
        mvc.perform(put(P + "/deposit-products/SAVP").with(FINANCE).contentType(MediaType.APPLICATION_JSON)
                .content("{\"depositType\":\"TERM\"}")).andExpect(status().isBadRequest());
        mvc.perform(put(P + "/deposit-products/SAVP").with(FINANCE).contentType(MediaType.APPLICATION_JSON)
                .content("{\"depositType\":\"NON_WITHDRAWABLE\"}")).andExpect(status().isOk())
            .andExpect(jsonPath("$.depositType").value("NON_WITHDRAWABLE")).andExpect(jsonPath("$.setBy").value("user:finance-1"));
        assertEquals(List.of(10), JsonPath.read(json(P + "/deposit-return?asOf=2026-11-30"), "$.totals[?(@.depositType == 'NON_WITHDRAWABLE')].accounts"));

        // Form 5: land and buildings 60,000, equipment 40,000, corporate bonds 50,000 against core capital of 2,000,000.
        mvc.perform(put(P + "/mapping").with(FINANCE).contentType(MediaType.APPLICATION_JSON)
                .content(mapping("3000-MEMBER-SHARES", "SHARE_CAPITAL", "2110-SAVINGS-CONTROL", "MEMBER_DEPOSITS",
                        "1500-LAND-BUILDINGS", "LAND_AND_BUILDINGS", "1510-EQUIPMENT", "OTHER_NON_EARNING_ASSETS",
                        "1400-CORPORATE-BONDS", "FINANCIAL_INVESTMENTS"))).andExpect(status().isOk());
        mvc.perform(put(P + "/settings").with(FINANCE).contentType(MediaType.APPLICATION_JSON).content(SETTINGS)).andExpect(status().isOk());
        String p = json(P + "/prudential?asOf=2026-11-30");
        assertEquals("60000.00", JsonPath.read(p, "$.investments.landAndBuildings"));
        assertEquals("100000.00", JsonPath.read(p, "$.investments.nonEarningAssets"));
        assertEquals("50000.00", JsonPath.read(p, "$.investments.financialInvestments"));
        assertEquals("2000000.00", JsonPath.read(p, "$.investments.coreCapital"));
        assertEquals(List.of("2.50"), JsonPath.read(p, "$.investments.checks[?(@.code == 'INVESTMENTS_TO_CORE')].valuePct"));
        assertEquals(List.of("-37.50"), JsonPath.read(p, "$.investments.checks[?(@.code == 'INVESTMENTS_TO_CORE')].excessPct"));
        assertEquals(List.of(true), JsonPath.read(p, "$.investments.checks[?(@.code == 'INVESTMENTS_TO_CORE')].withinLimit"));
        // 50,000 is far more than 5% of about 366,000 of deposits: above the limit, and said so.
        assertEquals(List.of(false), JsonPath.read(p, "$.investments.checks[?(@.code == 'INVESTMENTS_TO_DEPOSITS')].withinLimit"));
        assertTrue(JsonPath.<List<String>>read(p, "$.notes").stream().anyMatch(n -> n.contains("above the 5.00% limit")), p);
        BigDecimal assets = new BigDecimal(JsonPath.<String>read(p, "$.investments.totalAssets"));
        assertEquals(List.of(new BigDecimal("60000").multiply(new BigDecimal("100")).divide(assets, 2, java.math.RoundingMode.HALF_UP).toPlainString()),
                JsonPath.read(p, "$.investments.checks[?(@.code == 'LAND_TO_ASSETS')].valuePct"));

        // Reg 48 limits are settings (ADR-0077): a limit left out keeps its value; out of range or land above non-earning is
        // refused; Form 5 uses the new limit; the change is kept with the old and new value. Then back to the regulation's 5%.
        String withLimits = SETTINGS.replace("\"interestSuspenseAccount\":null", "\"interestSuspenseAccount\":null,%s");
        mvc.perform(get(P + "/settings").with(SUP)).andExpect(status().isOk())
            .andExpect(jsonPath("$.maxLandBuildingsPct").value("5.00")).andExpect(jsonPath("$.maxInvestmentsCorePct").value("40.00"));
        mvc.perform(put(P + "/settings").with(FINANCE).contentType(MediaType.APPLICATION_JSON)
                .content(withLimits.formatted("\"maxInvestmentsDepositPct\":\"101\""))).andExpect(status().isBadRequest());
        mvc.perform(put(P + "/settings").with(FINANCE).contentType(MediaType.APPLICATION_JSON)
                .content(withLimits.formatted("\"maxLandBuildingsPct\":\"12\""))).andExpect(status().isBadRequest());
        mvc.perform(put(P + "/settings").with(SUP).contentType(MediaType.APPLICATION_JSON)
                .content(withLimits.formatted("\"maxInvestmentsDepositPct\":\"20\""))).andExpect(status().isForbidden());
        mvc.perform(put(P + "/settings").with(FINANCE).contentType(MediaType.APPLICATION_JSON)
                .content(withLimits.formatted("\"maxInvestmentsDepositPct\":\"20\""))).andExpect(status().isOk())
            .andExpect(jsonPath("$.maxInvestmentsDepositPct").value("20.00")).andExpect(jsonPath("$.maxNonEarningPct").value("10.00"));
        String p20 = json(P + "/prudential?asOf=2026-11-30");
        assertEquals(List.of("20.00"), JsonPath.read(p20, "$.investments.checks[?(@.code == 'INVESTMENTS_TO_DEPOSITS')].limitPct"));
        String history = mvc.perform(get(P + "/settings/history").with(SUP)).andExpect(status().isOk())
            .andReturn().getResponse().getContentAsString();
        assertEquals("user:finance-1", JsonPath.read(history, "$[0].changedBy"));
        assertEquals(List.of(Map.of("setting", "max_investments_deposit_pct", "from", "5.00", "to", "20.00")),
                JsonPath.read(history, "$[0].changes"));
        mvc.perform(put(P + "/settings").with(FINANCE).contentType(MediaType.APPLICATION_JSON)
                .content(withLimits.formatted("\"maxInvestmentsDepositPct\":\"5\""))).andExpect(status().isOk());

        // The register: only closed month ends (quarter ends for Forms 4 and 5); finance prepares.
        prepare(SUP, "FORM3_DEPOSITS", "2026-11-30", 403);
        prepare(FINANCE, "FORM3_DEPOSITS", "2026-11-29", 400);
        prepare(FINANCE, "FORM3_DEPOSITS", "2026-12-31", 400);
        prepare(FINANCE, "FORM5_INVESTMENTS", "2026-11-30", 400);
        prepare(FINANCE, "FORM9_NONE", "2026-11-30", 400);
        String first = prepare(FINANCE, "FORM3_DEPOSITS", "2026-11-30", 200);
        String id = JsonPath.read(first, "$.submissionId");
        assertEquals("PREPARED", JsonPath.read(first, "$.status"));
        assertEquals("2026-12-15", JsonPath.read(first, "$.dueDate"));
        String content = json(P + "/submissions/" + id + "/content");
        assertEquals(JsonPath.<String>read(first, "$.sha256"), sha256(content));
        assertEquals("Form 3", JsonPath.read(content, "$.form"));
        assertEquals("2026-11-01", JsonPath.read(content, "$.periodStart"));
        assertEquals(10, JsonPath.<Integer>read(content, "$.figures.totalAccounts"));
        prepare(FINANCE, "FORM3_DEPOSITS", "2026-11-30", 409);

        // Two signatories who did not prepare it; a signatory signs once.
        mvc.perform(post(P + "/submissions/" + id + "/sign").with(FINANCE)).andExpect(status().isForbidden());
        mvc.perform(post(P + "/submissions/" + id + "/sign").with(FIN2)).andExpect(status().isOk())
            .andExpect(jsonPath("$.signatory1").value("user:finance-2")).andExpect(jsonPath("$.status").value("PREPARED"));
        mvc.perform(post(P + "/submissions/" + id + "/sign").with(FIN2)).andExpect(status().isForbidden());
        mvc.perform(post(P + "/submissions/" + id + "/submitted").with(FINANCE).contentType(MediaType.APPLICATION_JSON)
                .content("{\"reference\":\"SASRA-2026-11-001\",\"submittedOn\":\"2026-12-10\"}")).andExpect(status().isConflict());

        // The figures change before the second signature (the product goes back to savings): the signature is refused.
        mvc.perform(put(P + "/deposit-products/SAVP").with(FINANCE).contentType(MediaType.APPLICATION_JSON)
                .content("{\"depositType\":\"SAVINGS\"}")).andExpect(status().isOk());
        mvc.perform(post(P + "/submissions/" + id + "/sign").with(SUP)).andExpect(status().isConflict())
            .andExpect(jsonPath("$.detail").value(containsString("figures have changed")));
        mvc.perform(post(P + "/submissions/" + id + "/withdraw").with(FINANCE).contentType(MediaType.APPLICATION_JSON)
                .content("{\"reason\":\"BOSA product classified as savings\"}")).andExpect(status().isOk())
            .andExpect(jsonPath("$.status").value("WITHDRAWN"));

        // Prepared again, certified by two signatories and submitted.
        String again = JsonPath.read(prepare(FINANCE, "FORM3_DEPOSITS", "2026-11-30", 200), "$.submissionId");
        mvc.perform(post(P + "/submissions/" + again + "/sign").with(FIN2)).andExpect(status().isOk());
        mvc.perform(post(P + "/submissions/" + again + "/sign").with(SUP)).andExpect(status().isOk())
            .andExpect(jsonPath("$.status").value("CERTIFIED")).andExpect(jsonPath("$.signatory2").value("user:sup-1"));
        mvc.perform(post(P + "/submissions/" + again + "/submitted").with(FINANCE).contentType(MediaType.APPLICATION_JSON)
                .content("{\"reference\":\"SASRA-2026-11-001\",\"submittedOn\":\"2026-11-30\"}")).andExpect(status().isBadRequest());
        mvc.perform(post(P + "/submissions/" + again + "/submitted").with(FINANCE).contentType(MediaType.APPLICATION_JSON)
                .content("{\"reference\":\"SASRA-2026-11-001\",\"submittedOn\":\"2026-12-10\"}")).andExpect(status().isOk())
            .andExpect(jsonPath("$.status").value("SUBMITTED")).andExpect(jsonPath("$.late").value(false))
            .andExpect(jsonPath("$.submittedBy").value("user:finance-1"));
        mvc.perform(post(P + "/submissions/" + again + "/withdraw").with(FINANCE).contentType(MediaType.APPLICATION_JSON)
                .content("{\"reason\":\"Too late\"}")).andExpect(status().isConflict());

        // A quarterly form at the quarter end; the register lists everything with its history.
        assertEquals("Form 5", JsonPath.read(json(P + "/submissions/" + JsonPath.read(prepare(FINANCE, "FORM5_INVESTMENTS", "2026-09-30", 200),
                "$.submissionId") + "/content"), "$.form"));
        String list = json(P + "/submissions");
        assertEquals(3, JsonPath.<List<?>>read(list, "$").size());
        assertEquals(List.of("WITHDRAWN"), JsonPath.read(list, "$[?(@.submissionId == '" + id + "')].status"));
        assertEquals(List.of("BOSA product classified as savings"), JsonPath.read(list, "$[?(@.submissionId == '" + id + "')].withdrawnReason"));
    }

    static String sha256(String s) throws Exception {
        return java.util.HexFormat.of().formatHex(java.security.MessageDigest.getInstance("SHA-256").digest(s.getBytes(StandardCharsets.UTF_8)));
    }
}
