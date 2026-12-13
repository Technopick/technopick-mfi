package ke.co.technopick.mfi.core.savings;

import static org.hamcrest.Matchers.hasItem;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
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
 * Closure payouts by bank transfer and M-Pesa, and the closure fee (increment 75, ADR-0075), on the small TEST-ONLY book.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest
class ClosurePayoutIntegrationTest {

    static final String T = "00000000-0000-0000-0000-0000000000c3";
    static final String S = "/api/v1/savings";
    static final String MEMBER = "CU26-0009821";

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
    static final JwtRequestPostProcessor MANAGER = as("bm-1", "BRANCH_MANAGER");
    static final JwtRequestPostProcessor OPS = as("ops-1", "OPERATIONS");

    void seed() throws Exception {
        String sql = new String(ClosurePayoutIntegrationTest.class.getResourceAsStream("/perf/perf-seed-TEST-ONLY.sql").readAllBytes(),
                StandardCharsets.UTF_8).replace("{T}", T).replace("{NS}", "10").replace("{NL}", "10");
        Path file = Files.createTempFile("closure-payout-seed", ".sql");
        Files.writeString(file, sql);
        PG.copyFileToContainer(MountableFile.forHostPath(file), "/tmp/seed.sql");
        var r = PG.execInContainer("psql", "-v", "ON_ERROR_STOP=1", "-q", "-U", PG.getUsername(), "-d", PG.getDatabaseName(),
                "-f", "/tmp/seed.sql");
        assertEquals(0, r.getExitCode(), r.getStderr());
        // TEST-ONLY: a member with three SAVP accounts at NBO01 holding 20,000.00, 15,000.00 and 50.00 from the bank;
        // the closure accounts and a B2C account.
        owner().execute("""
                SELECT set_config('app.tenant_id', '%1$s', false);
                INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency) VALUES
                  ('%1$s', '1020-BANK-TEST', 'Bank (test)', 'ASSET', 'KES'),
                  ('%1$s', '1021-BANK-NBO01-TEST', 'Bank of branch NBO01 (test)', 'ASSET', 'KES'),
                  ('%1$s', '2980-CLOSURE-PAYOUTS-TEST', 'Closure payouts payable (test)', 'LIABILITY', 'KES'),
                  ('%1$s', '4700-CLOSURE-FEES-TEST', 'Closure fees (test)', 'INCOME', 'KES'),
                  ('%1$s', '1131-MPESA-B2C-TEST', 'M-Pesa B2C clearing (test)', 'ASSET', 'KES');
                INSERT INTO payments.mpesa_b2c_account (tenant_id, short_code, branch_code, gl_clearing) VALUES
                  ('%1$s', '600888', 'NBO01', '1131-MPESA-B2C-TEST');
                INSERT INTO customer.customer (tenant_id, customer_id, customer_number, idempotency_key, first_name, last_name,
                    date_of_birth, id_type, id_number, msisdn, branch_code, consent_version, consent_at, created_by)
                VALUES ('%1$s', 'c0000000-0000-0000-0000-000000009821', '%2$s', 'payout-member', 'Member', 'Payee', date '1980-03-03',
                        'NATIONAL_ID', '29999821', '254799999821', 'NBO01', 'DPA-2026-01', now(), 'perf:officer');
                UPDATE customer.customer SET status = 'ACTIVE', verified_by = 'perf:manager', verification_note = 'Load-test member, TEST ONLY'
                 WHERE customer_number = '%2$s';
                INSERT INTO savings.deposit_account (tenant_id, account_id, account_number, customer_ref, customer_id, product_code, currency,
                    branch_code, gl_control_account, opened_on, open_idempotency_key)
                SELECT '%1$s', ('ab000000-0000-0000-0000-00000000982' || n)::uuid, savings.next_account_number(), '%2$s',
                       'c0000000-0000-0000-0000-000000009821', 'SAVP', 'KES', 'NBO01', '2110-SAVINGS-CONTROL', current_date_, 'payout-' || n
                  FROM tenancy.business_date, generate_series(1, 3) n WHERE tenant_id = '%1$s' ORDER BY n;
                INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
                SELECT '%1$s', 'e0000000-0000-0000-0000-000000009821', 'payout-test-funding', current_date_, 'TELLER', 'c', 'perf:teller'
                  FROM tenancy.business_date WHERE tenant_id = '%1$s';
                INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code,
                    subledger_account_id) VALUES
                  ('%1$s', 'e0000000-0000-0000-0000-000000009821', 1, '1020-BANK-TEST', 'D', 35050, 'KES', 'NBO01', NULL),
                  ('%1$s', 'e0000000-0000-0000-0000-000000009821', 2, '2110-SAVINGS-CONTROL', 'C', 20000, 'KES', 'NBO01',
                   'ab000000-0000-0000-0000-000000009821'),
                  ('%1$s', 'e0000000-0000-0000-0000-000000009821', 3, '2110-SAVINGS-CONTROL', 'C', 15000, 'KES', 'NBO01',
                   'ab000000-0000-0000-0000-000000009822'),
                  ('%1$s', 'e0000000-0000-0000-0000-000000009821', 4, '2110-SAVINGS-CONTROL', 'C', 50, 'KES', 'NBO01',
                   'ab000000-0000-0000-0000-000000009823');
                """.formatted(T, MEMBER));
    }

    static String number(String accountId) {
        return owner().queryForObject("SELECT account_number FROM savings.deposit_account WHERE account_id = ?::uuid", String.class,
                accountId);
    }

    static BigDecimal gl(String code) {
        return owner().queryForObject("SELECT COALESCE(sum(CASE side WHEN 'C' THEN amount ELSE -amount END), 0) FROM ledger.journal_line "
                + "WHERE account_code = ?", BigDecimal.class, code);
    }

    String send(JwtRequestPostProcessor who, String path, String body, int expected) throws Exception {
        var req = post(S + path).with(who);
        if (body != null) {
            req = req.contentType(MediaType.APPLICATION_JSON).content(body);
        }
        return mvc.perform(req).andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }

    static String ask(String key, String account, String method, String extra) {
        return "{\"idempotencyKey\":\"%s\",\"accountNumber\":\"%s\",\"reason\":\"Member moving savings\",\"payoutMethod\":\"%s\"%s}"
            .formatted(key, account, method, extra);
    }

    static final String BANK = ",\"bankName\":\"Test Bank\",\"bankAccount\":\"0123 4567 89\",\"bankAccountName\":\"Member Payee\"";

    @Test
    void closuresArePaidByBankAndMpesaThroughPayoutsPayableWithTheFee() throws Exception {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(SecurityMockMvcConfigurers.springSecurity()).build();
        seed();
        String a = number("ab000000-0000-0000-0000-000000009821");
        String b = number("ab000000-0000-0000-0000-000000009822");
        String c = number("ab000000-0000-0000-0000-000000009823");

        // Not set up yet: only transfer and cash are offered; M-Pesa is refused.
        mvc.perform(get(S + "/accounts/" + a + "/closure-quote").with(TELLER)).andExpect(status().isOk())
            .andExpect(jsonPath("$.payoutMethods.length()").value(2)).andExpect(jsonPath("$.fee").value("0.00"));
        send(TELLER, "/account-closures", ask("p0", a, "MPESA", ""), 409);

        // Finance sets the accounts and a fee of 150; a fee needs its income account; only finance may set them.
        String settings = "{\"payoutsPayableAccount\":\"2980-CLOSURE-PAYOUTS-TEST\",\"bankAccount\":\"1020-BANK-TEST\",\"fee\":150%s}";
        mvc.perform(put(S + "/closure-settings").with(TELLER).contentType(MediaType.APPLICATION_JSON)
                .content(settings.formatted(",\"feeIncomeAccount\":\"4700-CLOSURE-FEES-TEST\""))).andExpect(status().isForbidden());
        mvc.perform(put(S + "/closure-settings").with(FIN).contentType(MediaType.APPLICATION_JSON).content(settings.formatted("")))
            .andExpect(status().isBadRequest());
        mvc.perform(put(S + "/closure-settings").with(FIN).contentType(MediaType.APPLICATION_JSON)
                .content(settings.formatted(",\"feeIncomeAccount\":\"4700-CLOSURE-FEES-TEST\""))).andExpect(status().isOk())
            .andExpect(jsonPath("$.fee").value("150.00")).andExpect(jsonPath("$.payoutsAwaiting").value(0));

        // The quote: 20,000 less the fee; M-Pesa to the member's phone and bank are now offered.
        mvc.perform(get(S + "/accounts/" + a + "/closure-quote").with(TELLER)).andExpect(status().isOk())
            .andExpect(jsonPath("$.fee").value("150.00")).andExpect(jsonPath("$.payout").value("19850.00"))
            .andExpect(jsonPath("$.payoutMethods.length()").value(4)).andExpect(jsonPath("$.msisdnMasked").value("2547*****821"));

        // Branch NBO01 gets its own bank account (ADR-0078): finance only, not a vault; bank payouts there use it.
        mvc.perform(put(S + "/branch-bank-accounts/NBO01").with(TELLER).contentType(MediaType.APPLICATION_JSON)
                .content("{\"bankAccount\":\"1021-BANK-NBO01-TEST\"}")).andExpect(status().isForbidden());
        mvc.perform(put(S + "/branch-bank-accounts/NBO01").with(FIN).contentType(MediaType.APPLICATION_JSON)
                .content("{\"bankAccount\":\"1000-VAULT-NBO01\"}")).andExpect(status().isUnprocessableContent())
            .andExpect(jsonPath("$.code").value("BRANCH_BANK_ACCOUNT"));
        mvc.perform(put(S + "/branch-bank-accounts/NBO01").with(FIN).contentType(MediaType.APPLICATION_JSON)
                .content("{\"bankAccount\":\"1021-BANK-NBO01-TEST\"}")).andExpect(status().isOk())
            .andExpect(jsonPath("$.closureBank").value("1021-BANK-NBO01-TEST"));
        mvc.perform(get(S + "/branch-bank-accounts/history").with(OPS)).andExpect(status().isOk())
            .andExpect(jsonPath("$[0].branchCode").value("NBO01")).andExpect(jsonPath("$[0].to").value("1021-BANK-NBO01-TEST"))
            .andExpect(jsonPath("$[0].changedBy").value("user:fin-1"));

        // A bank payout needs the bank details; M-Pesa goes to the registered phone.
        send(TELLER, "/account-closures", ask("p1", a, "BANK", ""), 400);
        String bank = send(TELLER, "/account-closures", ask("p2", a, "BANK", BANK), 200);
        assertEquals("0123456789", JsonPath.read(bank, "$.bankAccount"));
        assertEquals("19850.00", JsonPath.read(bank, "$.payout"));
        String mpesa = send(TELLER, "/account-closures", ask("p3", b, "MPESA", ""), 200);
        assertEquals("2547*****821", JsonPath.read(mpesa, "$.msisdnMasked"));
        // 50.00 is less than the fee: the fee takes it all and nothing is paid out
        String small = send(MANAGER, "/account-closures", ask("p4", c, "MPESA", ""), 200);

        // Approval closes each account; the payouts wait in payouts payable, the fees go to income.
        String approvedBank = send(MANAGER, "/account-closures/" + JsonPath.read(bank, "$.closureId") + "/approve", null, 200);
        assertEquals("150.00", JsonPath.read(approvedBank, "$.fee"));
        assertEquals("AWAITING_PAYMENT", JsonPath.read(approvedBank, "$.payoutStatus"));
        String approvedMpesa = send(SUP, "/account-closures/" + JsonPath.read(mpesa, "$.closureId") + "/approve", null, 200);
        assertEquals("14850.00", JsonPath.read(approvedMpesa, "$.payout"));
        String approvedSmall = send(SUP, "/account-closures/" + JsonPath.read(small, "$.closureId") + "/approve", null, 200);
        assertEquals("50.00", JsonPath.read(approvedSmall, "$.fee"));
        assertEquals("0.00", JsonPath.read(approvedSmall, "$.payout"));
        assertNull(JsonPath.read(approvedSmall, "$.payoutStatus"));
        assertEquals(0, new BigDecimal("34700").compareTo(gl("2980-CLOSURE-PAYOUTS-TEST")));
        assertEquals(0, new BigDecimal("350").compareTo(gl("4700-CLOSURE-FEES-TEST")));
        mvc.perform(get("/api/v1/accounting/reconciliation").with(FIN)).andExpect(status().isOk())
            .andExpect(jsonPath("$.differences").value(0))
            .andExpect(jsonPath("$.results[?(@.checkCode == 'CLOSURE_PAYOUTS_PAYABLE')].ledgerBalance").value(hasItem("34700.00")));
        mvc.perform(get(S + "/account-closures?awaitingPayment=true").with(FIN)).andExpect(status().isOk())
            .andExpect(jsonPath("$.length()").value(2));
        mvc.perform(get(S + "/closure-settings").with(OPS)).andExpect(status().isOk())
            .andExpect(jsonPath("$.payoutsAwaiting").value(2)).andExpect(jsonPath("$.amountAwaiting").value("34700.00"));

        // Payouts waiting longer than allowed (1 business day here, ADR-0079) are overdue and counted for monitoring.
        mvc.perform(put(S + "/closure-settings").with(FIN).contentType(MediaType.APPLICATION_JSON)
                .content(settings.formatted(",\"feeIncomeAccount\":\"4700-CLOSURE-FEES-TEST\",\"maxPayoutDays\":61")))
            .andExpect(status().isBadRequest());
        mvc.perform(put(S + "/closure-settings").with(FIN).contentType(MediaType.APPLICATION_JSON)
                .content(settings.formatted(",\"feeIncomeAccount\":\"4700-CLOSURE-FEES-TEST\",\"maxPayoutDays\":1")))
            .andExpect(status().isOk()).andExpect(jsonPath("$.maxPayoutDays").value(1)).andExpect(jsonPath("$.payoutsOverdue").value(0));
        for (int i = 0; i < 2; i++) {
            mvc.perform(post("/api/v1/end-of-day/run").with(OPS)).andExpect(status().isOk())
                .andExpect(jsonPath("$.reconciliationDifferences").value(0));
        }
        mvc.perform(get(S + "/closure-settings").with(FIN)).andExpect(status().isOk()).andExpect(jsonPath("$.payoutsOverdue").value(2));
        mvc.perform(get(S + "/account-closures?awaitingPayment=true").with(FIN)).andExpect(status().isOk())
            .andExpect(jsonPath("$[0].overdue").value(true)).andExpect(jsonPath("$[0].daysWaiting").value(2));
        assertEquals(0, new BigDecimal("2").compareTo(owner().queryForObject("""
                SELECT h.value FROM ops.health_snapshot() h JOIN tenancy.tenant t ON t.code = h.tenant_code
                 WHERE t.tenant_id = ?::uuid AND h.metric = 'closure_payouts_overdue'
                """, BigDecimal.class, T)));

        // Recording the payments: finance or operations only; the M-Pesa receipt format; once each; never for nothing.
        String bankId = JsonPath.read(bank, "$.closureId");
        send(TELLER, "/account-closures/" + bankId + "/payment", "{\"reference\":\"FT26001\"}", 403);
        String paidBank = send(FIN, "/account-closures/" + bankId + "/payment", "{\"reference\":\"FT26001\"}", 200);
        assertEquals("PAID", JsonPath.read(paidBank, "$.payoutStatus"));
        assertEquals("user:fin-1", JsonPath.read(paidBank, "$.paidBy"));
        send(FIN2, "/account-closures/" + bankId + "/payment", "{\"reference\":\"FT26002\"}", 409);
        String mpesaId = JsonPath.read(mpesa, "$.closureId");
        send(OPS, "/account-closures/" + mpesaId + "/payment", "{\"reference\":\"not-a-receipt\",\"shortCode\":\"600888\"}", 400);
        send(OPS, "/account-closures/" + mpesaId + "/payment", "{\"reference\":\"SKL1A2B3C4\",\"shortCode\":\"999999\"}", 400);
        String paidMpesa = send(OPS, "/account-closures/" + mpesaId + "/payment",
                "{\"reference\":\"skl1a2b3c4\",\"shortCode\":\"600888\"}", 200);
        assertEquals("SKL1A2B3C4", JsonPath.read(paidMpesa, "$.paidReference"));
        send(FIN, "/account-closures/" + JsonPath.read(small, "$.closureId") + "/payment", "{\"reference\":\"FT26003\"}", 409);

        // Payable is cleared to the branch's bank and the B2C clearing account; the institution's bank is untouched.
        assertEquals(0, BigDecimal.ZERO.compareTo(gl("2980-CLOSURE-PAYOUTS-TEST")));
        assertEquals(0, new BigDecimal("14850").compareTo(gl("1131-MPESA-B2C-TEST")));
        assertEquals(0, new BigDecimal("-35050").compareTo(gl("1020-BANK-TEST")));
        assertEquals(0, new BigDecimal("19850").compareTo(gl("1021-BANK-NBO01-TEST")));
        mvc.perform(get(S + "/account-closures?awaitingPayment=true").with(FIN)).andExpect(status().isOk())
            .andExpect(jsonPath("$.length()").value(0));
        mvc.perform(get(S + "/closure-settings").with(FIN)).andExpect(jsonPath("$.payoutsOverdue").value(0));
        mvc.perform(post("/api/v1/end-of-day/run").with(OPS)).andExpect(status().isOk())
            .andExpect(jsonPath("$.reconciliationDifferences").value(0));
    }
}
