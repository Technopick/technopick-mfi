package ke.co.technopick.mfi.core.savings;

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
 * Head-office cash orders (increment 72, ADR-0072) on the small TEST-ONLY book: the NBO01 vault holds the members'
 * opening deposits. Banking 10,000.00 and ordering 5,000.00 move cash through cash in transit, reconciled throughout.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest
class CashOrderIntegrationTest {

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

    static final JwtRequestPostProcessor FIN = as("fin-1", "FINANCE");
    static final JwtRequestPostProcessor SUP = as("sup-1", "SUPERVISOR");
    static final JwtRequestPostProcessor MANAGER = as("bm-1", "BRANCH_MANAGER");
    static final JwtRequestPostProcessor OPS = as("ops-1", "OPERATIONS");

    void seed() throws Exception {
        String sql = new String(CashOrderIntegrationTest.class.getResourceAsStream("/perf/perf-seed-TEST-ONLY.sql").readAllBytes(),
                StandardCharsets.UTF_8).replace("{T}", T).replace("{NS}", "10").replace("{NL}", "10");
        Path file = Files.createTempFile("cash-order-seed", ".sql");
        Files.writeString(file, sql);
        PG.copyFileToContainer(MountableFile.forHostPath(file), "/tmp/seed.sql");
        var r = PG.execInContainer("psql", "-v", "ON_ERROR_STOP=1", "-q", "-U", PG.getUsername(), "-d", PG.getDatabaseName(),
                "-f", "/tmp/seed.sql");
        assertEquals(0, r.getExitCode(), r.getStderr());
        // TEST-ONLY: a cash-in-transit account and a bank account.
        owner().execute("""
                SELECT set_config('app.tenant_id', '%1$s', false);
                INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency) VALUES
                  ('%1$s', '1190-CASH-IN-TRANSIT', 'Cash in transit (test)', 'ASSET', 'KES'),
                  ('%1$s', '1050-BANK-TEST', 'Bank (test)', 'ASSET', 'KES');
                """.formatted(T));
    }

    static BigDecimal vault() {
        return owner().queryForObject("SELECT savings.vault_cash(?::uuid, 'NBO01', 'KES')", BigDecimal.class, T);
    }

    static BigDecimal debit(String account) {
        return owner().queryForObject("SELECT COALESCE(sum(CASE side WHEN 'D' THEN amount ELSE -amount END), 0) FROM ledger.journal_line "
                + "WHERE tenant_id = ?::uuid AND account_code = ?", BigDecimal.class, T, account);
    }

    String send(JwtRequestPostProcessor who, String path, String body, int expected) throws Exception {
        var req = post(S + path).with(who);
        if (body != null) {
            req = req.contentType(MediaType.APPLICATION_JSON).content(body);
        }
        return mvc.perform(req).andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }

    static String order(String key, String direction, String amount) {
        return "{\"idempotencyKey\":\"%s\",\"branchCode\":\"NBO01\",\"direction\":\"%s\",\"amount\":\"%s\",\"reason\":\"Vault above its insured limit\"}"
            .formatted(key, direction, amount);
    }

    void reconciled() throws Exception {
        mvc.perform(get("/api/v1/accounting/reconciliation").with(FIN)).andExpect(status().isOk())
            .andExpect(jsonPath("$.differences").value(0));
    }

    @Test
    void vaultCashIsBankedAndOrderedThroughCashInTransit() throws Exception {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(SecurityMockMvcConfigurers.springSecurity()).build();
        seed();
        BigDecimal start = vault();
        assertTrue(start.compareTo(new BigDecimal("10000")) > 0, "vault holds " + start);

        // Settings first: finance only, plain asset accounts.
        send(MANAGER, "/cash-orders", order("o-0", "TO_BANK", "10000"), 409);
        String settings = "{\"cashInTransitAccount\":\"1190-CASH-IN-TRANSIT\",\"bankAccount\":\"1050-BANK-TEST\"}";
        mvc.perform(put(S + "/cash-order-settings").with(MANAGER).contentType(MediaType.APPLICATION_JSON).content(settings))
            .andExpect(status().isForbidden());
        mvc.perform(put(S + "/cash-order-settings").with(FIN).contentType(MediaType.APPLICATION_JSON)
                .content(settings.replace("1050-BANK-TEST", "1001-TILL-1"))).andExpect(status().is(422))
            .andExpect(jsonPath("$.code").value("CASH_ORDER_ACCOUNT"));
        mvc.perform(put(S + "/cash-order-settings").with(FIN).contentType(MediaType.APPLICATION_JSON).content(settings))
            .andExpect(status().isOk()).andExpect(jsonPath("$.configured").value(true));

        // Bank 10,000.00: asked by the branch manager, approved by operations, sealed and sent, confirmed by finance.
        send(MANAGER, "/cash-orders", order("o-1", "TO_BANK", start.add(BigDecimal.ONE).setScale(2, java.math.RoundingMode.UNNECESSARY).toPlainString()), 409);
        String asked = send(MANAGER, "/cash-orders", order("o-2", "TO_BANK", "10000"), 200);
        String id = JsonPath.read(asked, "$.orderId");
        assertEquals("REQUESTED", JsonPath.read(asked, "$.status"));
        assertEquals(Boolean.TRUE, JsonPath.read(send(MANAGER, "/cash-orders", order("o-2", "TO_BANK", "10000"), 200), "$.replayed"));
        send(MANAGER, "/cash-orders", order("o-3", "TO_BANK", "500"), 409);
        send(MANAGER, "/cash-orders/" + id + "/approve", null, 403);
        send(MANAGER, "/cash-orders/" + id + "/dispatch", "{\"reference\":\"SEAL-0001\"}", 409);
        assertEquals("APPROVED", JsonPath.read(send(OPS, "/cash-orders/" + id + "/approve", null, 200), "$.status"));
        String sent = send(MANAGER, "/cash-orders/" + id + "/dispatch", "{\"reference\":\"SEAL-0001\"}", 200);
        assertEquals("DISPATCHED", JsonPath.read(sent, "$.status"));
        assertEquals(0, start.subtract(new BigDecimal("10000")).compareTo(vault()));
        assertEquals(0, new BigDecimal("10000.00").compareTo(debit("1190-CASH-IN-TRANSIT")));
        mvc.perform(get("/api/v1/accounting/reconciliation").with(FIN)).andExpect(status().isOk())
            .andExpect(jsonPath("$.differences").value(0))
            .andExpect(jsonPath("$.results[?(@.checkCode == 'CASH_IN_TRANSIT')].items").value(1));
        send(MANAGER, "/cash-orders/" + id + "/cancel", "{\"reason\":\"Changed our mind\"}", 409);
        send(MANAGER, "/cash-orders/" + id + "/receive", "{\"reference\":\"SLIP-1234\"}", 403);
        String banked = send(FIN, "/cash-orders/" + id + "/receive", "{\"reference\":\"SLIP-1234\"}", 200);
        assertEquals("RECEIVED", JsonPath.read(banked, "$.status"));
        assertEquals("user:fin-1", JsonPath.read(banked, "$.receivedBy"));
        assertEquals(0, debit("1190-CASH-IN-TRANSIT").signum());
        assertEquals(0, new BigDecimal("10000.00").compareTo(debit("1050-BANK-TEST")));
        reconciled();

        // Order 5,000.00 for the branch: asked by operations, approved by a supervisor (not the asker), received at the vault.
        String o2 = JsonPath.read(send(OPS, "/cash-orders", order("o-4", "FROM_BANK", "5000"), 200), "$.orderId");
        send(OPS, "/cash-orders/" + o2 + "/approve", null, 403);
        send(SUP, "/cash-orders/" + o2 + "/reject", "{\"reason\":\"\"}", 400);
        send(SUP, "/cash-orders/" + o2 + "/approve", null, 200);
        send(OPS, "/cash-orders/" + o2 + "/dispatch", "{\"reference\":\"WDL-777\"}", 200);
        send(MANAGER, "/cash-orders/" + o2 + "/receive", "{\"reference\":\"VR-0001\"}", 200);
        assertEquals(0, start.subtract(new BigDecimal("5000")).compareTo(vault()));
        assertEquals(0, new BigDecimal("5000.00").compareTo(debit("1050-BANK-TEST")));

        // An order not yet dispatched is cancelled with a reason.
        String o3 = JsonPath.read(send(MANAGER, "/cash-orders", order("o-5", "TO_BANK", "100"), 200), "$.orderId");
        assertEquals("CANCELLED", JsonPath.read(send(MANAGER, "/cash-orders/" + o3 + "/cancel", "{\"reason\":\"Teller needs it\"}", 200),
                "$.status"));
        mvc.perform(get(S + "/cash-orders?openOnly=true").with(SUP)).andExpect(status().isOk()).andExpect(jsonPath("$.length()").value(0));
        mvc.perform(get(S + "/cash-orders").with(as("teller-1", "TELLER"))).andExpect(status().isForbidden());

        // Cash left in transit too long is overdue (1 day allowed here); a shortage on arrival goes to the shortage account.
        mvc.perform(put(S + "/cash-order-settings").with(FIN).contentType(MediaType.APPLICATION_JSON)
                .content(settings.replace("}", ",\"maxTransitDays\":1}"))).andExpect(status().isOk())
            .andExpect(jsonPath("$.maxTransitDays").value(1));
        String o4 = JsonPath.read(send(MANAGER, "/cash-orders", order("o-6", "TO_BANK", "2000"), 200), "$.orderId");
        send(OPS, "/cash-orders/" + o4 + "/approve", null, 200);
        send(MANAGER, "/cash-orders/" + o4 + "/dispatch", "{\"reference\":\"SEAL-0002\"}", 200);
        for (int i = 0; i < 2; i++) {
            mvc.perform(post("/api/v1/end-of-day/run").with(OPS)).andExpect(status().isOk())
                .andExpect(jsonPath("$.reconciliationDifferences").value(0));
        }
        mvc.perform(get(S + "/cash-order-settings").with(SUP)).andExpect(status().isOk()).andExpect(jsonPath("$.overdue").value(1));
        mvc.perform(get(S + "/cash-orders?openOnly=true").with(SUP)).andExpect(status().isOk())
            .andExpect(jsonPath("$[0].overdue").value(true)).andExpect(jsonPath("$[0].daysInTransit").value(2));
        assertEquals(0, BigDecimal.ONE.compareTo(owner().queryForObject("""
                SELECT h.value FROM ops.health_snapshot() h JOIN tenancy.tenant t ON t.code = h.tenant_code
                 WHERE t.tenant_id = ?::uuid AND h.metric = 'cash_orders_in_transit_overdue'
                """, BigDecimal.class, T)));
        BigDecimal shortages = debit("5200-TELLER-SHORTAGES");
        send(FIN, "/cash-orders/" + o4 + "/receive", "{\"reference\":\"SLIP-5678\",\"receivedAmount\":\"1950\"}", 400);
        String counted = send(FIN, "/cash-orders/" + o4 + "/receive",
                "{\"reference\":\"SLIP-5678\",\"receivedAmount\":\"1950\",\"differenceReason\":\"Bank counted one KES 50 note short\"}", 200);
        assertEquals("1950.00", JsonPath.read(counted, "$.receivedAmount"));
        assertEquals(0, new BigDecimal("6950.00").compareTo(debit("1050-BANK-TEST")));
        assertEquals(0, shortages.add(new BigDecimal("50")).compareTo(debit("5200-TELLER-SHORTAGES")));
        assertEquals(0, debit("1190-CASH-IN-TRANSIT").signum());
        reconciled();
        mvc.perform(get(S + "/cash-order-settings").with(SUP)).andExpect(jsonPath("$.overdue").value(0));
    }
}
