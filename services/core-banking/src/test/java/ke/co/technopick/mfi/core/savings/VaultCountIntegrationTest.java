package ke.co.technopick.mfi.core.savings;

import static org.hamcrest.Matchers.containsString;
import static org.hamcrest.Matchers.hasItem;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors.jwt;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import com.jayway.jsonpath.JsonPath;
import java.math.BigDecimal;
import java.util.List;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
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
 * Branch vault counts (increment 55, ADR-0055) on the small TEST-ONLY book: the NBO01 vault counted 500 short and
 * confirmed by the branch manager, counted level and confirmed by a supervisor, and a count overtaken by a
 * transfer to a till rejected.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest
class VaultCountIntegrationTest {

    static final String T = "00000000-0000-0000-0000-0000000000c3";
    static final String S = "/api/v1/savings";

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

    static final JwtRequestPostProcessor TELLER = as("teller-1", "TELLER");
    static final JwtRequestPostProcessor MANAGER = as("bm-1", "BRANCH_MANAGER");
    static final JwtRequestPostProcessor SUP = as("sup-1", "SUPERVISOR");

    void seed() throws Exception {
        String sql = new String(VaultCountIntegrationTest.class.getResourceAsStream("/perf/perf-seed-TEST-ONLY.sql").readAllBytes(),
                StandardCharsets.UTF_8).replace("{T}", T).replace("{NS}", "10").replace("{NL}", "10");
        Path file = Files.createTempFile("vault-seed", ".sql");
        Files.writeString(file, sql);
        PG.copyFileToContainer(MountableFile.forHostPath(file), "/tmp/seed.sql");
        var r = PG.execInContainer("psql", "-v", "ON_ERROR_STOP=1", "-q", "-U", PG.getUsername(), "-d", PG.getDatabaseName(),
                "-f", "/tmp/seed.sql");
        assertEquals(0, r.getExitCode(), r.getStderr());
    }

    /** A note-by-note count of {@code shillings}: thousands, then 500, 100 and 1-shilling coins for the rest. */
    static String notes(long shillings) {
        long[] values = {1000, 500, 100, 1};
        StringBuilder sb = new StringBuilder("[");
        long left = shillings;
        for (long v : values) {
            long n = left / v;
            left -= n * v;
            if (n > 0) {
                sb.append(sb.length() > 1 ? "," : "").append("{\"denomination\":\"%d\",\"quantity\":%d}".formatted(v, n));
            }
        }
        return sb.append("]").toString();
    }

    String count(JwtRequestPostProcessor who, String key, String denominations, int expected) throws Exception {
        return mvc.perform(post(S + "/vault-counts").with(who).contentType(MediaType.APPLICATION_JSON)
                .content("{\"idempotencyKey\":\"%s\",\"branchCode\":\"NBO01\",\"currency\":\"KES\",\"denominations\":%s}"
                    .formatted(key, denominations)))
            .andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }

    static BigDecimal balance(String account) {
        return owner().queryForObject("SELECT COALESCE(sum(CASE side WHEN 'D' THEN amount ELSE -amount END), 0) FROM ledger.journal_line "
                + "WHERE tenant_id = ?::uuid AND account_code = ?", BigDecimal.class, T, account);
    }

    @Test
    void aVaultIsCountedByOnePersonAndConfirmedByAnother() throws Exception {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(SecurityMockMvcConfigurers.springSecurity()).build();
        seed();
        Map<String, Object> accounts = owner().queryForMap("SELECT gl_cash, gl_shortage FROM savings.branch_cash_account "
                + "WHERE tenant_id = ?::uuid AND branch_code = 'NBO01' AND currency = 'KES'", T);
        String vault = (String) accounts.get("gl_cash");
        String shortage = (String) accounts.get("gl_shortage");
        BigDecimal held = balance(vault);
        assertEquals(0, held.remainder(BigDecimal.ONE).signum(), "the TEST-ONLY vault holds whole shillings");
        long shillings = held.longValueExact();
        mvc.perform(get(S + "/vaults").with(MANAGER)).andExpect(status().isOk())
            .andExpect(jsonPath("$[?(@.branchCode == 'NBO01')].cashHeld").value(hasItem(held.setScale(2).toPlainString())));

        // Refused: no notes, unknown notes, an unknown vault.
        count(TELLER, "vc-x", "[]", 400);
        count(TELLER, "vc-x", "[{\"denomination\":\"300\",\"quantity\":1}]", 400);
        mvc.perform(post(S + "/vault-counts").with(TELLER).contentType(MediaType.APPLICATION_JSON)
                .content("{\"idempotencyKey\":\"vc-x\",\"branchCode\":\"NOPE\",\"currency\":\"KES\",\"denominations\":"
                    + notes(1000) + "}")).andExpect(status().isNotFound());

        // 500 short, counted by a teller; confirmed by the branch manager with a reason.
        String first = count(TELLER, "vc-1", notes(shillings - 500), 200);
        String firstId = JsonPath.read(first, "$.countId");
        assertEquals("-500.00", JsonPath.read(first, "$.variance"));
        assertEquals("PENDING", JsonPath.read(first, "$.status"));
        assertEquals(Boolean.TRUE, JsonPath.read(count(TELLER, "vc-1", notes(shillings - 500), 200), "$.replayed"));
        count(MANAGER, "vc-2", notes(shillings), 409);
        mvc.perform(post(S + "/vault-counts/" + firstId + "/confirm").with(TELLER)).andExpect(status().isForbidden());
        mvc.perform(post(S + "/vault-counts/" + firstId + "/confirm").with(MANAGER)).andExpect(status().isBadRequest());
        String confirmed = mvc.perform(post(S + "/vault-counts/" + firstId + "/confirm").with(MANAGER).contentType(MediaType.APPLICATION_JSON)
                .content("{\"reason\":\"Shortage of 500 confirmed, reported to head office\"}"))
            .andExpect(status().isOk()).andExpect(jsonPath("$.status").value("CONFIRMED")).andExpect(jsonPath("$.decidedBy").value("user:bm-1"))
            .andReturn().getResponse().getContentAsString();
        assertEquals(0, held.subtract(new BigDecimal("500")).compareTo(balance(vault)));
        assertEquals(0, new BigDecimal("500").compareTo(balance(shortage)));
        assertEquals("VAULT_COUNT", owner().queryForObject("SELECT source FROM ledger.journal_entry WHERE entry_id = ?::uuid", String.class,
                (String) JsonPath.read(confirmed, "$.entryId")));

        // Level, counted by the branch manager, who cannot confirm it; a supervisor confirms without a reason.
        String level = count(MANAGER, "vc-3", notes(shillings - 500), 200);
        String levelId = JsonPath.read(level, "$.countId");
        assertEquals("0.00", JsonPath.read(level, "$.variance"));
        mvc.perform(post(S + "/vault-counts/" + levelId + "/confirm").with(MANAGER)).andExpect(status().isForbidden());
        mvc.perform(post(S + "/vault-counts/" + levelId + "/confirm").with(SUP)).andExpect(status().isOk())
            .andExpect(jsonPath("$.status").value("CONFIRMED")).andExpect(jsonPath("$.entryId").doesNotExist());
        mvc.perform(get(S + "/vaults").with(TELLER)).andExpect(status().isOk())
            .andExpect(jsonPath("$[?(@.branchCode == 'NBO01')].lastConfirmedBy").value(hasItem("user:sup-1")))
            .andExpect(jsonPath("$[?(@.branchCode == 'NBO01')].lastVariance").value(hasItem("0.00")));

        // 100 over, then cash goes to a till before anyone confirms: the count cannot be confirmed, only rejected.
        String over = count(TELLER, "vc-4", notes(shillings - 400), 200);
        String overId = JsonPath.read(over, "$.countId");
        assertEquals("100.00", JsonPath.read(over, "$.variance"));
        String opened = mvc.perform(post(S + "/till-sessions").with(TELLER).contentType(MediaType.APPLICATION_JSON)
                .content("{\"tillCode\":\"P-T1\"}")).andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
        String transfer = mvc.perform(post(S + "/till-sessions/" + JsonPath.read(opened, "$.sessionId") + "/transfers").with(TELLER)
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"idempotencyKey\":\"t-1\",\"direction\":\"VAULT_TO_TILL\",\"amount\":\"10000\"}"))
            .andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
        mvc.perform(post(S + "/cash-transfers/" + JsonPath.read(transfer, "$.transferId") + "/approve").with(MANAGER))
            .andExpect(status().isOk());
        mvc.perform(post(S + "/vault-counts/" + overId + "/confirm").with(SUP).contentType(MediaType.APPLICATION_JSON)
                .content("{\"reason\":\"Overage of 100\"}"))
            .andExpect(status().isConflict()).andExpect(jsonPath("$.detail").value(containsString("count it again")));
        mvc.perform(post(S + "/vault-counts/" + overId + "/reject").with(SUP).contentType(MediaType.APPLICATION_JSON).content("{}"))
            .andExpect(status().isBadRequest());
        mvc.perform(post(S + "/vault-counts/" + overId + "/reject").with(SUP).contentType(MediaType.APPLICATION_JSON)
                .content("{\"reason\":\"Cash went to a till after the count; count again\"}"))
            .andExpect(status().isOk()).andExpect(jsonPath("$.status").value("REJECTED"));
        mvc.perform(get(S + "/vault-counts?branchCode=NBO01").with(MANAGER)).andExpect(status().isOk())
            .andExpect(jsonPath("$.length()").value(3)).andExpect(jsonPath("$[0].status").value("REJECTED"))
            .andExpect(jsonPath("$[2].lines[0].denomination").value("1000"));

        limitsAndCountFrequency();
    }

    /** Increment 67 (ADR-0067): a vault limit flags excess cash; vault counts fall due on a set frequency. */
    void limitsAndCountFrequency() throws Exception {
        String put = "{\"everyDays\":%d%s}";
        mvc.perform(get(S + "/vault-count-policy").with(TELLER)).andExpect(status().isOk())
            .andExpect(jsonPath("$.everyDays").value(7)).andExpect(jsonPath("$.defaults").value(true));
        mvc.perform(put(S + "/vault-count-policy").with(MANAGER).contentType(MediaType.APPLICATION_JSON).content(put.formatted(1, "")))
            .andExpect(status().isForbidden());
        mvc.perform(put(S + "/vault-count-policy").with(SUP).contentType(MediaType.APPLICATION_JSON).content(put.formatted(0, "")))
            .andExpect(status().isBadRequest());
        mvc.perform(put(S + "/vault-count-policy").with(SUP).contentType(MediaType.APPLICATION_JSON)
                .content(put.formatted(1, ",\"trackFrom\":\"2026-12-30\""))).andExpect(status().isBadRequest());
        mvc.perform(put(S + "/vault-count-policy").with(SUP).contentType(MediaType.APPLICATION_JSON)
                .content(put.formatted(1, ",\"trackFrom\":\"2026-11-28\""))).andExpect(status().isOk())
            .andExpect(jsonPath("$.everyDays").value(1)).andExpect(jsonPath("$.setBy").value("user:sup-1"))
            .andExpect(jsonPath("$.defaults").value(false));

        String vaults = mvc.perform(get(S + "/vaults").with(TELLER)).andExpect(status().isOk()).andReturn().getResponse()
            .getContentAsString();
        assertEquals(List.of("2026-11-29"), JsonPath.read(vaults, "$[?(@.branchCode == 'NBO01')].countDueBy"));
        assertEquals(List.of(0), JsonPath.read(vaults, "$[?(@.branchCode == 'NBO01')].countOverdueDays"));
        BigDecimal cash = new BigDecimal(JsonPath.<List<String>>read(vaults, "$[?(@.branchCode == 'NBO01')].cashHeld").get(0));

        String limit = "{\"maxCash\":\"%s\"}";
        mvc.perform(put(S + "/vaults/NBO01/limit").with(MANAGER).contentType(MediaType.APPLICATION_JSON).content(limit.formatted("1000")))
            .andExpect(status().isForbidden());
        mvc.perform(put(S + "/vaults/NBO01/limit").with(SUP).contentType(MediaType.APPLICATION_JSON).content(limit.formatted("0")))
            .andExpect(status().isBadRequest());
        mvc.perform(put(S + "/vaults/NOPE1/limit").with(SUP).contentType(MediaType.APPLICATION_JSON).content(limit.formatted("1000")))
            .andExpect(status().isNotFound());
        mvc.perform(put(S + "/vaults/NBO01/limit").with(SUP).contentType(MediaType.APPLICATION_JSON)
                .content(limit.formatted(cash.add(BigDecimal.ONE).toPlainString()))).andExpect(status().isOk())
            .andExpect(jsonPath("$.overLimitBy").doesNotExist()).andExpect(jsonPath("$.limitSetBy").value("user:sup-1"));
        mvc.perform(put(S + "/vaults/NBO01/limit").with(SUP).contentType(MediaType.APPLICATION_JSON).content(limit.formatted("1000")))
            .andExpect(status().isOk()).andExpect(jsonPath("$.maxCash").value("1000.00"))
            .andExpect(jsonPath("$.overLimitBy").value(cash.subtract(new BigDecimal("1000")).setScale(2).toPlainString()));
        // Cash is still returned to an over-limit vault: the limit flags, it never refuses.
        assertEquals(1, owner().queryForObject("SELECT count(*) FROM savings.vault_limit WHERE tenant_id = ?::uuid", Integer.class, T));
    }
}
