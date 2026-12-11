package ke.co.technopick.mfi.core.savings;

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
 * Closing one savings account while the member stays (increment 57, ADR-0057) on the small TEST-ONLY book.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest
class AccountClosureIntegrationTest {

    static final String T = "00000000-0000-0000-0000-0000000000c3";
    static final String S = "/api/v1/savings";
    static final String MEMBER = "CU26-0009811";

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
    static final JwtRequestPostProcessor FIN2 = as("fin-2", "FINANCE");
    static final JwtRequestPostProcessor SUP = as("sup-1", "SUPERVISOR");
    static final JwtRequestPostProcessor TELLER = as("teller-1", "TELLER");
    static final JwtRequestPostProcessor OFFICER = as("lo-1", "LOAN_OFFICER");
    static final JwtRequestPostProcessor MANAGER = as("bm-1", "BRANCH_MANAGER");
    static final JwtRequestPostProcessor OPS = as("ops-1", "OPERATIONS");

    void seed() throws Exception {
        String sql = new String(AccountClosureIntegrationTest.class.getResourceAsStream("/perf/perf-seed-TEST-ONLY.sql").readAllBytes(),
                StandardCharsets.UTF_8).replace("{T}", T).replace("{NS}", "10").replace("{NL}", "10");
        Path file = Files.createTempFile("closure-seed", ".sql");
        Files.writeString(file, sql);
        PG.copyFileToContainer(MountableFile.forHostPath(file), "/tmp/seed.sql");
        var r = PG.execInContainer("psql", "-v", "ON_ERROR_STOP=1", "-q", "-U", PG.getUsername(), "-d", PG.getDatabaseName(),
                "-f", "/tmp/seed.sql");
        assertEquals(0, r.getExitCode(), r.getStderr());
        // TEST-ONLY: a member with two SAVP accounts at NBO01, the first holding 20,000.00 from the bank.
        owner().execute("""
                SELECT set_config('app.tenant_id', '%1$s', false);
                INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency) VALUES
                  ('%1$s', '1020-BANK-TEST', 'Bank (test)', 'ASSET', 'KES');
                INSERT INTO customer.customer (tenant_id, customer_id, customer_number, idempotency_key, first_name, last_name,
                    date_of_birth, id_type, id_number, msisdn, branch_code, consent_version, consent_at, created_by)
                VALUES ('%1$s', 'c0000000-0000-0000-0000-000000009811', '%2$s', 'closure-member', 'Member', 'Closer', date '1980-03-03',
                        'NATIONAL_ID', '29999811', '254799999811', 'NBO01', 'DPA-2026-01', now(), 'perf:officer');
                UPDATE customer.customer SET status = 'ACTIVE', verified_by = 'perf:manager', verification_note = 'Load-test member, TEST ONLY'
                 WHERE customer_number = '%2$s';
                INSERT INTO savings.deposit_account (tenant_id, account_id, account_number, customer_ref, customer_id, product_code, currency,
                    branch_code, gl_control_account, opened_on, open_idempotency_key)
                SELECT '%1$s', 'ab000000-0000-0000-0000-000000009811', savings.next_account_number(), '%2$s',
                       'c0000000-0000-0000-0000-000000009811', 'SAVP', 'KES', 'NBO01', '2110-SAVINGS-CONTROL', current_date_, 'closure-a'
                  FROM tenancy.business_date WHERE tenant_id = '%1$s';
                INSERT INTO savings.deposit_account (tenant_id, account_id, account_number, customer_ref, customer_id, product_code, currency,
                    branch_code, gl_control_account, opened_on, open_idempotency_key)
                SELECT '%1$s', 'ab000000-0000-0000-0000-000000009812', savings.next_account_number(), '%2$s',
                       'c0000000-0000-0000-0000-000000009811', 'SAVP', 'KES', 'NBO01', '2110-SAVINGS-CONTROL', current_date_, 'closure-b'
                  FROM tenancy.business_date WHERE tenant_id = '%1$s';
                INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
                SELECT '%1$s', 'e0000000-0000-0000-0000-000000009811', 'closure-test-funding', current_date_, 'TELLER', 'c', 'perf:teller'
                  FROM tenancy.business_date WHERE tenant_id = '%1$s';
                INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code,
                    subledger_account_id) VALUES
                  ('%1$s', 'e0000000-0000-0000-0000-000000009811', 1, '1020-BANK-TEST', 'D', 20000, 'KES', 'NBO01', NULL),
                  ('%1$s', 'e0000000-0000-0000-0000-000000009811', 2, '2110-SAVINGS-CONTROL', 'C', 20000, 'KES', 'NBO01',
                   'ab000000-0000-0000-0000-000000009811');
                """.formatted(T, MEMBER));
    }

    static String number(String accountId) {
        return owner().queryForObject("SELECT account_number FROM savings.deposit_account WHERE account_id = ?::uuid", String.class,
                accountId);
    }

    static BigDecimal ledger(String accountNumber) {
        return owner().queryForObject("SELECT ledger_balance FROM savings.account_balance WHERE account_number = ?", BigDecimal.class,
                accountNumber);
    }

    String send(JwtRequestPostProcessor who, String path, String body, int expected) throws Exception {
        var req = post(S + path).with(who);
        if (body != null) {
            req = req.contentType(MediaType.APPLICATION_JSON).content(body);
        }
        return mvc.perform(req).andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }

    static String ask(String key, String account, String method, String payoutAccount) {
        return "{\"idempotencyKey\":\"%s\",\"accountNumber\":\"%s\",\"reason\":\"Member consolidating accounts\",\"payoutMethod\":\"%s\"%s}"
            .formatted(key, account, method, payoutAccount == null ? "" : ",\"payoutAccountNumber\":\"" + payoutAccount + "\"");
    }

    @Test
    void oneAccountClosesWithItsInterestWhileTheMemberStays() throws Exception {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(SecurityMockMvcConfigurers.springSecurity()).build();
        seed();
        String a = number("ab000000-0000-0000-0000-000000009811");
        String b = number("ab000000-0000-0000-0000-000000009812");
        String someoneElse = owner().queryForObject("SELECT a.account_number FROM savings.deposit_account a JOIN customer.customer c "
                + "ON c.tenant_id = a.tenant_id AND c.customer_id = a.customer_id WHERE a.tenant_id = ?::uuid AND c.last_name = 'Load1' "
                + "ORDER BY a.account_number LIMIT 1", String.class, T);

        // The quote: the balance, no interest yet, and where the money may go.
        mvc.perform(get(S + "/accounts/" + a + "/closure-quote").with(TELLER)).andExpect(status().isOk())
            .andExpect(jsonPath("$.payout").value("20000.00")).andExpect(jsonPath("$.payoutAccounts[0]").value(b))
            .andExpect(jsonPath("$.blockers.length()").value(0));
        mvc.perform(get(S + "/accounts/" + a + "/closure-quote").with(OFFICER)).andExpect(status().isForbidden());

        // Refused: another member's account, no receiving account, no reason; then the request, replayed, and only once.
        send(TELLER, "/account-closures", ask("k0", a, "TRANSFER", someoneElse), 400);
        send(TELLER, "/account-closures", ask("k0", a, "TRANSFER", null), 400);
        send(TELLER, "/account-closures", "{\"idempotencyKey\":\"k0\",\"accountNumber\":\"" + a + "\",\"payoutMethod\":\"TRANSFER\"}", 400);
        String asked = send(TELLER, "/account-closures", ask("k1", a, "TRANSFER", b), 200);
        String id = JsonPath.read(asked, "$.closureId");
        assertEquals("REQUESTED", JsonPath.read(asked, "$.status"));
        assertEquals(Boolean.TRUE, JsonPath.read(send(TELLER, "/account-closures", ask("k1", a, "TRANSFER", b), 200), "$.replayed"));
        send(MANAGER, "/account-closures", ask("k2", a, "TRANSFER", b), 409);

        // Two closes: 20,000 at 6% earns 3.29 a night; the waiting closure shows today's figures.
        for (int i = 0; i < 2; i++) {
            mvc.perform(post("/api/v1/end-of-day/run").with(OPS)).andExpect(status().isOk());
        }
        mvc.perform(get(S + "/account-closures/" + id).with(MANAGER)).andExpect(status().isOk())
            .andExpect(jsonPath("$.interestGross").value("6.58")).andExpect(jsonPath("$.interestTax").value("0.99"))
            .andExpect(jsonPath("$.payout").value("20005.59"));

        // Only a branch manager or supervisor who did not ask approves; a rejection needs a reason.
        send(TELLER, "/account-closures/" + id + "/approve", null, 403);
        send(MANAGER, "/account-closures/" + id + "/reject", "{\"reason\":\"\"}", 400);
        String approved = send(MANAGER, "/account-closures/" + id + "/approve", null, 200);
        assertEquals("APPROVED", JsonPath.read(approved, "$.status"));
        assertEquals("20005.59", JsonPath.read(approved, "$.payout"));
        assertEquals("user:bm-1", JsonPath.read(approved, "$.decidedBy"));
        assertEquals("CLOSED", owner().queryForObject("SELECT status FROM savings.deposit_account WHERE account_number = ?", String.class, a));
        assertEquals("ACTIVE", owner().queryForObject("SELECT status FROM customer.customer WHERE customer_number = ?", String.class, MEMBER));
        assertEquals(0, BigDecimal.ZERO.compareTo(ledger(a)));
        assertEquals(0, new BigDecimal("20005.59").compareTo(ledger(b)));
        assertEquals("CLOSURE", owner().queryForObject("SELECT source FROM ledger.journal_entry WHERE entry_id = ?::uuid", String.class,
                (String) JsonPath.read(approved, "$.entryId")));
        send(SUP, "/account-closures/" + id + "/approve", null, 409);
        send(TELLER, "/account-closures", ask("k3", a, "TRANSFER", b), 409);
        mvc.perform(get("/api/v1/accounting/reconciliation").with(FIN)).andExpect(status().isOk())
            .andExpect(jsonPath("$.differences").value(0));
        mvc.perform(post("/api/v1/end-of-day/run").with(OPS)).andExpect(status().isOk())
            .andExpect(jsonPath("$.reconciliationDifferences").value(0));

        // The other account in cash: from the asking teller's till, which cannot close while it waits.
        send(TELLER, "/account-closures", ask("k4", b, "CASH", null), 400);
        String session = JsonPath.read(send(TELLER, "/till-sessions", "{\"tillCode\":\"P-T1\"}", 200), "$.sessionId");
        String fill = send(TELLER, "/till-sessions/" + session + "/transfers",
                "{\"idempotencyKey\":\"fill\",\"direction\":\"VAULT_TO_TILL\",\"amount\":\"30000\"}", 200);
        send(MANAGER, "/cash-transfers/" + JsonPath.read(fill, "$.transferId") + "/approve", null, 200);
        String cash = send(TELLER, "/account-closures", ask("k5", b, "CASH", null), 200);
        assertEquals("P-T1", JsonPath.read(cash, "$.tillCode"));
        send(TELLER, "/till-sessions/" + session + "/close", "{\"countedAmount\":\"30000\"}", 422);
        String paid = send(SUP, "/account-closures/" + JsonPath.read(cash, "$.closureId") + "/approve", null, 200);
        // one more night on 20,005.59: 3.29 gross, 0.49 tax
        assertEquals("20008.39", JsonPath.read(paid, "$.payout"));
        String tillGl = owner().queryForObject("SELECT gl_cash FROM savings.till WHERE tenant_id = ?::uuid AND till_code = 'P-T1'",
                String.class, T);
        assertEquals(0, new BigDecimal("9991.61").compareTo(owner().queryForObject("SELECT sum(CASE side WHEN 'D' THEN amount ELSE "
                + "-amount END) FROM ledger.journal_line WHERE account_code = ?", BigDecimal.class, tillGl)));
        send(TELLER, "/till-sessions/" + session + "/close", "{\"countedAmount\":\"9991.61\"}", 200);
        mvc.perform(get(S + "/account-closures?status=APPROVED").with(TELLER)).andExpect(status().isOk())
            .andExpect(jsonPath("$.length()").value(2)).andExpect(jsonPath("$[0].payoutMethod").value("CASH"));
        mvc.perform(get("/api/v1/accounting/reconciliation").with(FIN)).andExpect(status().isOk())
            .andExpect(jsonPath("$.differences").value(0));
    }
}
