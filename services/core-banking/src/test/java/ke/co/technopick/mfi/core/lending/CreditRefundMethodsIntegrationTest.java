package ke.co.technopick.mfi.core.lending;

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
 * Refunds of loan credit in cash and by M-Pesa (increment 71, ADR-0071) on the small TEST-ONLY book: LN-P0000001
 * (branch NBO01, member 1 with a registered phone) is settled early on 29 Nov leaving 900.00 of credit.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest
class CreditRefundMethodsIntegrationTest {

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

    static final JwtRequestPostProcessor OPS = as("ops-1", "OPERATIONS");
    static final JwtRequestPostProcessor SUPERVISOR = as("sup-1", "SUPERVISOR");

    static BigDecimal q(String sql, Object... args) {
        return owner().queryForObject(sql, BigDecimal.class, args);
    }

    static BigDecimal credit(String account) {
        return q("SELECT COALESCE(sum(CASE side WHEN 'C' THEN amount ELSE -amount END), 0) FROM ledger.journal_line"
                + " WHERE tenant_id = ?::uuid AND account_code = ?", T, account);
    }

    static BigDecimal loanFn(String fn, String loanNumber) {
        return q("SELECT lending." + fn + "(tenant_id, loan_id) FROM lending.loan WHERE tenant_id = ?::uuid AND loan_number = ?",
                T, loanNumber);
    }

    static BigDecimal savings(String accountNumber) {
        return q("""
                SELECT COALESCE(sum(CASE l.side WHEN 'C' THEN l.amount ELSE -l.amount END), 0)
                  FROM savings.deposit_account a LEFT JOIN ledger.journal_line l
                    ON l.tenant_id = a.tenant_id AND l.subledger_account_id = a.account_id
                 WHERE a.tenant_id = ?::uuid AND a.account_number = ?
                """, T, accountNumber);
    }

    static String accountOfMember(int i) {
        return owner().queryForObject("""
                SELECT a.account_number FROM savings.deposit_account a JOIN lending.loan l
                    ON l.tenant_id = a.tenant_id AND l.customer_id = a.customer_id
                 WHERE l.tenant_id = ?::uuid AND l.loan_number = ?
                """, String.class, T, "LN-P%07d".formatted(i));
    }

    void pay(String transId, String loanNumber, BigDecimal amount) throws Exception {
        mvc.perform(post("/api/v1/payments/mpesa/c2b").with(jwt().jwt(j -> j.subject("svc-integration"))
                    .authorities(new SimpleGrantedAuthority("ROLE_INTEGRATION")))
                .contentType(MediaType.APPLICATION_JSON).content("""
                    {"tenantId":"%s","transId":"%s","shortCode":"600993","amount":"%s","currency":"KES","billRef":"%s",
                     "msisdnMasked":"2547*****000","transTime":"2026-11-29T10:15:00+03:00"}
                    """.formatted(T, transId, amount.setScale(2, java.math.RoundingMode.UNNECESSARY).toPlainString(), loanNumber)))
            .andExpect(status().isOk()).andExpect(jsonPath("$.outcome").value("LOAN_REPAYMENT"));
    }

    void reconciled() throws Exception {
        mvc.perform(get("/api/v1/accounting/reconciliation").with(as("fin-1", "FINANCE"))).andExpect(status().isOk())
            .andExpect(jsonPath("$.differences").value(0));
    }

    void seed() throws Exception {
        String sql = new String(CreditRefundMethodsIntegrationTest.class.getResourceAsStream("/perf/perf-seed-TEST-ONLY.sql").readAllBytes(),
                StandardCharsets.UTF_8).replace("{T}", T).replace("{NS}", "10").replace("{NL}", "10");
        Path file = Files.createTempFile("refund-methods-seed", ".sql");
        Files.writeString(file, sql);
        PG.copyFileToContainer(MountableFile.forHostPath(file), "/tmp/seed.sql");
        var r = PG.execInContainer("psql", "-v", "ON_ERROR_STOP=1", "-q", "-U", PG.getUsername(), "-d", PG.getDatabaseName(),
                "-f", "/tmp/seed.sql");
        assertEquals(0, r.getExitCode(), r.getStderr());
        owner().update("INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency)"
                + " VALUES (?::uuid, '1650-INTEREST-IN-SUSPENSE', 'Interest in suspense', 'ASSET', 'KES')", T);
    }

    String send(JwtRequestPostProcessor who, String path, String body, int expected) throws Exception {
        var req = post(path).with(who);
        if (body != null) {
            req = req.contentType(MediaType.APPLICATION_JSON).content(body);
        }
        return mvc.perform(req).andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }

    static String ask(String key, String method, String amount) {
        return "{\"idempotencyKey\":\"%s\",\"method\":\"%s\",\"amount\":\"%s\",\"reason\":\"Member settled early and asked for the balance\"}"
            .formatted(key, method, amount);
    }

    @Test
    void creditIsRefundedInCashFromTheTillAndByMpesaOnceItsReceiptIsRecorded() throws Exception {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(SecurityMockMvcConfigurers.springSecurity()).build();
        seed();
        // TEST-ONLY: a B2C account the M-Pesa refunds are paid from.
        owner().execute("""
                SELECT set_config('app.tenant_id', '%1$s', false);
                INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency) VALUES
                  ('%1$s', '1131-MPESA-B2C-TEST', 'M-Pesa B2C clearing (test)', 'ASSET', 'KES');
                INSERT INTO payments.mpesa_b2c_account (tenant_id, short_code, branch_code, gl_clearing) VALUES
                  ('%1$s', '600888', 'NBO01', '1131-MPESA-B2C-TEST');
                """.formatted(T));
        JwtRequestPostProcessor teller = as("teller-1", "TELLER");
        JwtRequestPostProcessor finance = as("fin-1", "FINANCE");
        mvc.perform(post("/api/v1/end-of-day/run").with(OPS)).andExpect(status().isOk());
        String one = "LN-P0000001";
        String quote = mvc.perform(get(L + "/loans/" + one + "/settlement").with(OPS)).andReturn().getResponse().getContentAsString();
        pay("TREFUND001", one, new BigDecimal(JsonPath.<String>read(quote, "$.payoff")).add(new BigDecimal("900.00")));
        send(OPS, L + "/loans/" + one + "/settlement", "{\"idempotencyKey\":\"settle-1\"}", 200);
        assertEquals(0, new BigDecimal("900.00").compareTo(loanFn("loan_credit", one)));

        // Cash: a teller asks from their own open till, which cannot close until the refund is decided.
        send(teller, L + "/loans/" + one + "/credit-refunds", ask("cash-0", "CASH", "300.00"), 409);
        send(teller, L + "/loans/" + one + "/credit-refunds", ask("cash-x", "SAVINGS", "300.00"), 403);
        String session = JsonPath.read(send(teller, "/api/v1/savings/till-sessions", "{\"tillCode\":\"P-T1\"}", 200), "$.sessionId");
        String fill = send(teller, "/api/v1/savings/till-sessions/" + session + "/transfers",
                "{\"idempotencyKey\":\"fill\",\"direction\":\"VAULT_TO_TILL\",\"amount\":\"30000\"}", 200);
        send(as("bm-1", "BRANCH_MANAGER"), "/api/v1/savings/cash-transfers/" + JsonPath.read(fill, "$.transferId") + "/approve", null, 200);
        String cash = send(teller, L + "/loans/" + one + "/credit-refunds", ask("cash-1", "CASH", "300.00"), 200);
        assertEquals("P-T1", JsonPath.read(cash, "$.tillCode"));
        assertEquals("CASH", JsonPath.read(cash, "$.method"));
        send(teller, "/api/v1/savings/till-sessions/" + session + "/close", "{\"countedAmount\":\"30000\"}", 422);
        String paidCash = send(SUPERVISOR, L + "/credit-refunds/" + JsonPath.read(cash, "$.refundId") + "/approve", "{}", 200);
        assertEquals("APPROVED", JsonPath.read(paidCash, "$.status"));
        assertEquals("600.00", JsonPath.read(paidCash, "$.creditRemaining"));
        assertEquals(0, new BigDecimal("29700.00").compareTo(credit("1001-TILL-1").negate()));
        send(teller, "/api/v1/savings/till-sessions/" + session + "/close", "{\"countedAmount\":\"29700\"}", 200);
        reconciled();

        // M-Pesa: approval reserves the credit; cancelling frees it.
        String m1 = send(OPS, L + "/loans/" + one + "/credit-refunds", ask("mpesa-1", "MPESA", "600.00"), 200);
        assertTrue(JsonPath.<String>read(m1, "$.msisdnMasked").matches("2547\\*{5}\\d{3}"));
        String id1 = JsonPath.read(m1, "$.refundId");
        String approved = send(SUPERVISOR, L + "/credit-refunds/" + id1 + "/approve", "{}", 200);
        assertEquals(Boolean.TRUE, JsonPath.read(approved, "$.awaitingPayment"));
        assertEquals("0.00", JsonPath.read(approved, "$.creditRemaining"));
        assertEquals(0, new BigDecimal("600.00").compareTo(loanFn("loan_credit_held", one)));
        reconciled();
        send(finance, L + "/credit-refunds/" + id1 + "/cancel", "{\"reason\":\"\"}", 400);
        assertEquals("CANCELLED", JsonPath.read(send(finance, L + "/credit-refunds/" + id1 + "/cancel",
                "{\"reason\":\"Member's phone number changed\"}", 200), "$.status"));
        assertEquals(0, new BigDecimal("600.00").compareTo(loanFn("loan_credit", one)));

        // Paid: recorded by someone other than the person who asked, with its receipt and B2C account.
        String id2 = JsonPath.read(send(OPS, L + "/loans/" + one + "/credit-refunds", ask("mpesa-2", "MPESA", "600.00"), 200), "$.refundId");
        send(SUPERVISOR, L + "/credit-refunds/" + id2 + "/approve", "{}", 200);
        String payment = "{\"mpesaReceipt\":\"SKL1A2B3C4\",\"shortCode\":\"600888\"}";
        send(OPS, L + "/credit-refunds/" + id2 + "/payment", payment, 403);
        send(finance, L + "/credit-refunds/" + id2 + "/payment", payment.replace("SKL1A2B3C4", "SKL1"), 400);
        send(finance, L + "/credit-refunds/" + id2 + "/payment", payment.replace("600888", "699999"), 400);
        String paid = send(finance, L + "/credit-refunds/" + id2 + "/payment", payment, 200);
        assertEquals("PAID", JsonPath.read(paid, "$.status"));
        assertEquals("user:fin-1", JsonPath.read(paid, "$.paidBy"));
        assertEquals(Boolean.FALSE, JsonPath.read(paid, "$.awaitingPayment"));
        assertEquals(0, new BigDecimal("600.00").compareTo(credit("1131-MPESA-B2C-TEST")));
        assertEquals(0, loanFn("loan_credit_held", one).signum());
        send(finance, L + "/credit-refunds/" + id2 + "/payment", payment, 409);
        send(finance, L + "/credit-refunds/" + id2 + "/cancel", "{\"reason\":\"Too late\"}", 409);
        mvc.perform(get(L + "/credit-refunds?status=PAID").with(finance)).andExpect(status().isOk())
            .andExpect(jsonPath("$.length()").value(1)).andExpect(jsonPath("$[0].mpesaReceipt").value("SKL1A2B3C4"));
        reconciled();
        mvc.perform(post("/api/v1/end-of-day/run").with(OPS)).andExpect(status().isOk())
            .andExpect(jsonPath("$.reconciliationDifferences").value(0));
    }
}
