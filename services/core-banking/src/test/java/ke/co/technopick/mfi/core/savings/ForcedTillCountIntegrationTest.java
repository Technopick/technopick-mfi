package ke.co.technopick.mfi.core.savings;

import static org.hamcrest.Matchers.containsString;
import static org.hamcrest.Matchers.hasItem;
import static org.junit.jupiter.api.Assertions.assertEquals;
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
 * Counting a till its teller left open (increment 56, ADR-0056), on the small TEST-ONLY book.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest
class ForcedTillCountIntegrationTest {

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
        String sql = new String(ForcedTillCountIntegrationTest.class.getResourceAsStream("/perf/perf-seed-TEST-ONLY.sql").readAllBytes(),
                StandardCharsets.UTF_8).replace("{T}", T).replace("{NS}", "10").replace("{NL}", "10");
        Path file = Files.createTempFile("forced-seed", ".sql");
        Files.writeString(file, sql);
        PG.copyFileToContainer(MountableFile.forHostPath(file), "/tmp/seed.sql");
        var r = PG.execInContainer("psql", "-v", "ON_ERROR_STOP=1", "-q", "-U", PG.getUsername(), "-d", PG.getDatabaseName(),
                "-f", "/tmp/seed.sql");
        assertEquals(0, r.getExitCode(), r.getStderr());
    }

    String call(JwtRequestPostProcessor who, String path, String body, int expected) throws Exception {
        var req = post(S + path).with(who);
        if (body != null) {
            req = req.contentType(MediaType.APPLICATION_JSON).content(body);
        }
        return mvc.perform(req).andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }

    static BigDecimal balance(String account) {
        return owner().queryForObject("SELECT COALESCE(sum(CASE side WHEN 'D' THEN amount ELSE -amount END), 0) FROM ledger.journal_line "
                + "WHERE tenant_id = ?::uuid AND account_code = ?", BigDecimal.class, T, account);
    }

    /** Opens a till for a teller and fills it from the vault with a branch manager's approval. */
    String openWith(JwtRequestPostProcessor teller, String till, String amount) throws Exception {
        String session = JsonPath.read(call(teller, "/till-sessions", "{\"tillCode\":\"%s\"}".formatted(till), 200), "$.sessionId");
        String transfer = call(teller, "/till-sessions/" + session + "/transfers",
                "{\"idempotencyKey\":\"fill-%s\",\"direction\":\"VAULT_TO_TILL\",\"amount\":\"%s\"}".formatted(till, amount), 200);
        call(MANAGER, "/cash-transfers/" + JsonPath.read(transfer, "$.transferId") + "/approve", null, 200);
        return session;
    }

    static final String TEN_THOUSAND = "[{\"denomination\":\"1000\",\"quantity\":10}]";

    @Test
    void aTillLeftOpenIsCountedBySomeoneElseAndClosedByAThirdPerson() throws Exception {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(SecurityMockMvcConfigurers.springSecurity()).build();
        seed();
        JwtRequestPostProcessor teller2 = as("teller-2", "TELLER");
        String first = openWith(TELLER, "P-T1", "10000");

        // Supervisors see the open till; tellers cannot list or count other tills.
        mvc.perform(get(S + "/till-sessions/open").with(MANAGER)).andExpect(status().isOk())
            .andExpect(jsonPath("$[?(@.tillCode == 'P-T1')].teller").value(hasItem("user:teller-1")))
            .andExpect(jsonPath("$[?(@.tillCode == 'P-T1')].expectedCash").value(hasItem("10000.00")));
        mvc.perform(get(S + "/till-sessions/open").with(TELLER)).andExpect(status().isForbidden());
        String body = "{\"reason\":\"Teller left without closing; counted with the accountant\",\"denominations\":" + TEN_THOUSAND + "}";
        call(teller2, "/till-sessions/" + first + "/forced-count", body, 403);

        // A reason and the notes are required; a transfer still waiting blocks the count until it is decided.
        call(MANAGER, "/till-sessions/" + first + "/forced-count", "{\"denominations\":" + TEN_THOUSAND + "}", 400);
        call(MANAGER, "/till-sessions/" + first + "/forced-count", "{\"reason\":\"Teller left\",\"denominations\":[]}", 400);
        String waiting = call(TELLER, "/till-sessions/" + first + "/transfers",
                "{\"idempotencyKey\":\"more\",\"direction\":\"VAULT_TO_TILL\",\"amount\":\"5000\"}", 200);
        mvc.perform(post(S + "/till-sessions/" + first + "/forced-count").with(MANAGER).contentType(MediaType.APPLICATION_JSON).content(body))
            .andExpect(status().isConflict()).andExpect(jsonPath("$.detail").value(containsString("1 waiting transfer(s) first")));
        call(SUP, "/cash-transfers/" + JsonPath.read(waiting, "$.transferId") + "/reject", "{\"reason\":\"Teller has gone home\"}", 200);

        // Counted level by the branch manager: it still waits for review.
        String counted = call(MANAGER, "/till-sessions/" + first + "/forced-count", body, 200);
        assertEquals("CLOSING", JsonPath.read(counted, "$.status"));
        assertEquals("0.00", JsonPath.read(counted, "$.variance"));
        assertEquals("user:bm-1", JsonPath.read(counted, "$.countedBy"));
        assertEquals("Teller left without closing; counted with the accountant", JsonPath.read(counted, "$.forcedReason"));
        mvc.perform(get(S + "/till-sessions/open").with(MANAGER)).andExpect(status().isOk())
            .andExpect(jsonPath("$[?(@.tillCode == 'P-T1')]").isEmpty());
        call(TELLER, "/till-sessions/" + first + "/close", "{\"countedAmount\":\"10000\"}", 409);
        call(MANAGER, "/till-sessions/" + first + "/approve-variance", "{\"reason\":\"All in order\"}", 403);
        call(SUP, "/till-sessions/" + first + "/approve-variance", "{}", 400);
        mvc.perform(post(S + "/till-sessions/" + first + "/approve-variance").with(SUP).contentType(MediaType.APPLICATION_JSON)
                .content("{\"reason\":\"Count agrees with the ledger\"}"))
            .andExpect(status().isOk()).andExpect(jsonPath("$.status").value("CLOSED"))
            .andExpect(jsonPath("$.varianceApprovedBy").value("user:sup-1"));
        assertEquals(0, owner().queryForObject("SELECT count(*) FROM ledger.journal_entry WHERE tenant_id = ?::uuid "
                + "AND idempotency_key = ?", Integer.class, T, "till-variance:" + first));

        // 100 short, counted by the supervisor and accepted by the branch manager: the shortage is posted.
        String second = openWith(teller2, "P-T2", "5000");
        Map<String, Object> gl = owner().queryForMap("SELECT b.gl_shortage, t.gl_cash FROM savings.branch_cash_account b "
                + "JOIN savings.till t ON t.tenant_id = b.tenant_id AND t.branch_code = b.branch_code AND t.currency = b.currency "
                + "WHERE b.tenant_id = ?::uuid AND t.till_code = 'P-T2'", T);
        BigDecimal shortBefore = balance((String) gl.get("gl_shortage"));
        String shortCount = call(SUP, "/till-sessions/" + second + "/forced-count",
                "{\"reason\":\"Teller unwell, left at noon\",\"denominations\":[{\"denomination\":\"1000\",\"quantity\":4},"
                    + "{\"denomination\":\"100\",\"quantity\":9}]}", 200);
        assertEquals("-100.00", JsonPath.read(shortCount, "$.variance"));
        assertEquals(Integer.valueOf(1), JsonPath.read(shortCount, "$.countNo"));
        call(teller2, "/till-sessions/" + second + "/approve-variance", "{\"reason\":\"mine\"}", 403);
        call(MANAGER, "/till-sessions/" + second + "/approve-variance", "{\"reason\":\"Shortage of 100, teller to explain\"}", 200);
        assertEquals(0, new BigDecimal("100").compareTo(balance((String) gl.get("gl_shortage")).subtract(shortBefore)));
        assertEquals(0, new BigDecimal("4900").compareTo(balance((String) gl.get("gl_cash"))), "the till still holds what was found");
        mvc.perform(get(S + "/till-sessions/open").with(SUP)).andExpect(status().isOk())
            .andExpect(jsonPath("$[?(@.teller == 'user:teller-2')]").isEmpty());
    }
}
