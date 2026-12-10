package ke.co.technopick.mfi.core.savings;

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
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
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
 * Till cash limits and note-by-note counts (increment 54, ADR-0054) on the small TEST-ONLY book: till P-T1 at
 * NBO01, a supervisor's limit of 50,000.00, cash from the vault, a member's deposit, and a closing count.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest
class TillLimitIntegrationTest {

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
        String sql = new String(TillLimitIntegrationTest.class.getResourceAsStream("/perf/perf-seed-TEST-ONLY.sql").readAllBytes(),
                StandardCharsets.UTF_8).replace("{T}", T).replace("{NS}", "10").replace("{NL}", "10");
        Path file = Files.createTempFile("till-seed", ".sql");
        Files.writeString(file, sql);
        PG.copyFileToContainer(MountableFile.forHostPath(file), "/tmp/seed.sql");
        var r = PG.execInContainer("psql", "-v", "ON_ERROR_STOP=1", "-q", "-U", PG.getUsername(), "-d", PG.getDatabaseName(),
                "-f", "/tmp/seed.sql");
        assertEquals(0, r.getExitCode(), r.getStderr());
    }

    String transfer(String key, String amount, int expected) throws Exception {
        return mvc.perform(post(S + "/till-sessions/" + session + "/transfers").with(TELLER).contentType(MediaType.APPLICATION_JSON)
                .content("{\"idempotencyKey\":\"%s\",\"direction\":\"VAULT_TO_TILL\",\"amount\":\"%s\"}".formatted(key, amount)))
            .andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }

    String close(String body, int expected) throws Exception {
        return mvc.perform(post(S + "/till-sessions/" + session + "/close").with(TELLER).contentType(MediaType.APPLICATION_JSON).content(body))
            .andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }

    String session;

    @Test
    void supervisorLimitsTillsAndTellersCountNoteByNote() throws Exception {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(SecurityMockMvcConfigurers.springSecurity()).build();
        seed();

        // Kenya shilling notes and coins; only a supervisor sets a limit, a positive amount.
        mvc.perform(get(S + "/denominations?currency=KES").with(TELLER)).andExpect(status().isOk())
            .andExpect(jsonPath("$[*].value").value(org.hamcrest.Matchers.contains("1000", "500", "200", "100", "50", "20", "10", "5", "1")))
            .andExpect(jsonPath("$[0].kind").value("NOTE")).andExpect(jsonPath("$[5].kind").value("COIN"));
        String limit = "{\"maxCash\":\"%s\"}";
        mvc.perform(put(S + "/tills/P-T1/limit").with(MANAGER).contentType(MediaType.APPLICATION_JSON).content(limit.formatted("50000")))
            .andExpect(status().isForbidden());
        mvc.perform(put(S + "/tills/P-T1/limit").with(SUP).contentType(MediaType.APPLICATION_JSON).content(limit.formatted("0")))
            .andExpect(status().isBadRequest());
        mvc.perform(put(S + "/tills/NOPE/limit").with(SUP).contentType(MediaType.APPLICATION_JSON).content(limit.formatted("50000")))
            .andExpect(status().isNotFound());
        mvc.perform(put(S + "/tills/P-T1/limit").with(SUP).contentType(MediaType.APPLICATION_JSON).content(limit.formatted("50000")))
            .andExpect(status().isOk()).andExpect(jsonPath("$.maxCash").value("50000.00")).andExpect(jsonPath("$.limitSetBy").value("user:sup-1"))
            .andExpect(jsonPath("$.cashHeld").value("0.00"));

        // The vault cannot fill the till above the limit, counting transfers still waiting.
        String opened = mvc.perform(post(S + "/till-sessions").with(TELLER).contentType(MediaType.APPLICATION_JSON)
                .content("{\"tillCode\":\"P-T1\"}")).andExpect(status().isOk())
            .andExpect(jsonPath("$.maxCash").value("50000.00")).andReturn().getResponse().getContentAsString();
        session = JsonPath.read(opened, "$.sessionId");
        assertTrue(transfer("v-1", "60000", 400).contains("at most 50000.00"));
        String first = transfer("v-2", "40000", 200);
        transfer("v-3", "20000", 400);
        String transferId = JsonPath.read(first, "$.transferId");
        mvc.perform(post(S + "/cash-transfers/" + transferId + "/approve").with(MANAGER)).andExpect(status().isOk())
            .andExpect(jsonPath("$.status").value("POSTED"));
        // the limit lowered while a transfer waits: its approval is refused
        transfer("v-4", "10000", 200);
        mvc.perform(put(S + "/tills/P-T1/limit").with(SUP).contentType(MediaType.APPLICATION_JSON).content(limit.formatted("45000")))
            .andExpect(status().isOk());
        String waiting = owner().queryForObject("SELECT transfer_id::text FROM savings.cash_transfer WHERE idempotency_key = 'v-4'", String.class);
        mvc.perform(post(S + "/cash-transfers/" + waiting + "/approve").with(MANAGER)).andExpect(status().isBadRequest())
            .andExpect(jsonPath("$.detail").value(containsString("at most 45000.00")));
        mvc.perform(post(S + "/cash-transfers/" + waiting + "/reject").with(MANAGER).contentType(MediaType.APPLICATION_JSON)
                .content("{\"reason\":\"Over the till limit\"}")).andExpect(status().isOk());
        mvc.perform(put(S + "/tills/P-T1/limit").with(SUP).contentType(MediaType.APPLICATION_JSON).content(limit.formatted("50000")))
            .andExpect(status().isOk());

        // A member's deposit is still taken; the teller and supervisors see how far the till is over.
        String account = owner().queryForObject("SELECT min(account_number) FROM savings.deposit_account WHERE tenant_id = ?::uuid "
                + "AND branch_code = 'NBO01' AND status = 'ACTIVE'", String.class, T);
        mvc.perform(post(S + "/teller/transactions").with(TELLER).contentType(MediaType.APPLICATION_JSON)
                .content("{\"idempotencyKey\":\"d-1\",\"accountNumber\":\"%s\",\"kind\":\"DEPOSIT\",\"amount\":\"15000\"}".formatted(account)))
            .andExpect(status().isOk()).andExpect(jsonPath("$.status").value("POSTED"));
        mvc.perform(get(S + "/till-sessions/mine").with(TELLER)).andExpect(status().isOk())
            .andExpect(jsonPath("$.expectedCash").value("55000.00")).andExpect(jsonPath("$.overLimitBy").value("5000.00"));
        mvc.perform(get(S + "/tills").with(SUP)).andExpect(status().isOk())
            .andExpect(jsonPath("$[?(@.tillCode == 'P-T1')].overLimitBy").value(hasItem("5000.00")))
            .andExpect(jsonPath("$[?(@.tillCode == 'P-T2')].maxCash").value(hasItem(org.hamcrest.Matchers.nullValue())));

        // The count note by note: unknown notes, repeats and a disagreeing total are refused.
        close("{\"denominations\":[{\"denomination\":\"300\",\"quantity\":1}]}", 400);
        close("{\"denominations\":[{\"denomination\":\"1000\",\"quantity\":1},{\"denomination\":\"1000\",\"quantity\":2}]}", 400);
        close("{\"countedAmount\":\"55000\",\"denominations\":[{\"denomination\":\"1000\",\"quantity\":54}]}", 400);
        close("{}", 400);
        String counted = close("""
                {"denominations":[{"denomination":"1000","quantity":54},{"denomination":"500","quantity":1},
                                  {"denomination":"100","quantity":4}]}""", 200);
        assertEquals("CLOSING", JsonPath.read(counted, "$.status"));
        assertEquals("54900.00", JsonPath.read(counted, "$.countedAmount"));
        assertEquals("-100.00", JsonPath.read(counted, "$.variance"));
        assertEquals(1, (int) JsonPath.read(counted, "$.countNo"));
        assertEquals(List.of("1000", "500", "100"), JsonPath.read(counted, "$.countLines[*].denomination"));
        mvc.perform(post(S + "/till-sessions/" + session + "/recount").with(MANAGER).contentType(MediaType.APPLICATION_JSON)
                .content("{\"reason\":\"Count the 50s again\"}")).andExpect(status().isOk()).andExpect(jsonPath("$.status").value("OPEN"));
        String closed = close("""
                {"countedAmount":"55000.00","denominations":[{"denomination":"1000","quantity":54},{"denomination":"500","quantity":1},
                 {"denomination":"100","quantity":4},{"denomination":"50","quantity":2}]}""", 200);
        assertEquals("CLOSED", JsonPath.read(closed, "$.status"));
        assertEquals(2, (int) JsonPath.read(closed, "$.countNo"));
        assertEquals(Integer.valueOf(2), owner().queryForObject("SELECT count(DISTINCT count_no) FROM savings.till_count_line", Integer.class));
        // a total alone is still accepted (no notes recorded)
        String again = mvc.perform(post(S + "/till-sessions").with(TELLER).contentType(MediaType.APPLICATION_JSON)
                .content("{\"tillCode\":\"P-T1\"}")).andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
        session = JsonPath.read(again, "$.sessionId");
        String total = close("{\"countedAmount\":\"55000\"}", 200);
        assertEquals("CLOSED", JsonPath.read(total, "$.status"));
        assertEquals(0, ((List<?>) JsonPath.read(total, "$.countLines")).size());
    }
}
