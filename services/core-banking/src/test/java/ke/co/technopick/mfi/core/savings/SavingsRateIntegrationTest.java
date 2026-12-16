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
import java.time.LocalDate;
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
 * Savings rate schedules and withholding tax exemptions (increment 69, ADR-0069) on the small TEST-ONLY book.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest
class SavingsRateIntegrationTest {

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
    static final JwtRequestPostProcessor OPS = as("ops-1", "OPERATIONS");

    void seed() throws Exception {
        String sql = new String(SavingsRateIntegrationTest.class.getResourceAsStream("/perf/perf-seed-TEST-ONLY.sql").readAllBytes(),
                StandardCharsets.UTF_8).replace("{T}", T).replace("{NS}", "10").replace("{NL}", "10");
        Path file = Files.createTempFile("rates-seed", ".sql");
        Files.writeString(file, sql);
        PG.copyFileToContainer(MountableFile.forHostPath(file), "/tmp/seed.sql");
        var r = PG.execInContainer("psql", "-v", "ON_ERROR_STOP=1", "-q", "-U", PG.getUsername(), "-d", PG.getDatabaseName(),
                "-f", "/tmp/seed.sql");
        assertEquals(0, r.getExitCode(), r.getStderr());
        // TEST-ONLY: a member with one SAVP account (6%, minimum 1,000, 15% tax) at NBO01 holding 20,000.00 from the bank.
        owner().execute("""
                SELECT set_config('app.tenant_id', '%1$s', false);
                INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency) VALUES
                  ('%1$s', '1020-BANK-TEST', 'Bank (test)', 'ASSET', 'KES');
                INSERT INTO customer.customer (tenant_id, customer_id, customer_number, idempotency_key, first_name, last_name,
                    date_of_birth, id_type, id_number, msisdn, branch_code, consent_version, consent_at, created_by)
                VALUES ('%1$s', 'c0000000-0000-0000-0000-000000009821', '%2$s', 'rates-member', 'Member', 'Rates', date '1980-03-03',
                        'NATIONAL_ID', '29999821', '254799999821', 'NBO01', 'DPA-2026-01', now(), 'perf:officer');
                UPDATE customer.customer SET status = 'ACTIVE', verified_by = 'perf:manager', verification_note = 'Load-test member, TEST ONLY'
                 WHERE customer_number = '%2$s';
                INSERT INTO savings.deposit_account (tenant_id, account_id, account_number, customer_ref, customer_id, product_code, currency,
                    branch_code, gl_control_account, opened_on, open_idempotency_key)
                SELECT '%1$s', 'ab000000-0000-0000-0000-000000009821', savings.next_account_number(), '%2$s',
                       'c0000000-0000-0000-0000-000000009821', 'SAVP', 'KES', 'NBO01', '2110-SAVINGS-CONTROL', current_date_, 'rates-a'
                  FROM tenancy.business_date WHERE tenant_id = '%1$s';
                INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
                SELECT '%1$s', 'e0000000-0000-0000-0000-000000009821', 'rates-test-funding', current_date_, 'TELLER', 'c', 'perf:teller'
                  FROM tenancy.business_date WHERE tenant_id = '%1$s';
                INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code,
                    subledger_account_id) VALUES
                  ('%1$s', 'e0000000-0000-0000-0000-000000009821', 1, '1020-BANK-TEST', 'D', 20000, 'KES', 'NBO01', NULL),
                  ('%1$s', 'e0000000-0000-0000-0000-000000009821', 2, '2110-SAVINGS-CONTROL', 'C', 20000, 'KES', 'NBO01',
                   'ab000000-0000-0000-0000-000000009821');
                """.formatted(T, MEMBER));
    }

    static String today() {
        return owner().queryForObject("SELECT current_date_::text FROM tenancy.business_date WHERE tenant_id = ?::uuid", String.class, T);
    }

    static BigDecimal accrualRate(String date) {
        return owner().queryForObject("SELECT rate FROM savings.interest_accrual WHERE account_id = 'ab000000-0000-0000-0000-000000009821' "
                + "AND business_date = ?::date", BigDecimal.class, date);
    }

    String send(JwtRequestPostProcessor who, String path, String body, int expected) throws Exception {
        var req = post(S + path).with(who);
        if (body != null) {
            req = req.contentType(MediaType.APPLICATION_JSON).content(body);
        }
        return mvc.perform(req).andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }

    static String proposal(String from, String tiers) {
        return "{\"productCode\":\"SAVP\",\"effectiveFrom\":\"%s\",\"reason\":\"Board resolution 7 of 2026\",\"tiers\":[%s]}"
            .formatted(from, tiers);
    }

    @Test
    void ratesChangeFromTheirDateByTierAndExemptMembersPayNoTax() throws Exception {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(SecurityMockMvcConfigurers.springSecurity()).build();
        seed();
        String account = owner().queryForObject("SELECT account_number FROM savings.deposit_account "
                + "WHERE account_id = 'ab000000-0000-0000-0000-000000009821'", String.class);
        String d0 = today();
        String d1 = LocalDate.parse(d0).plusDays(1).toString();

        // Proposals: after the business date, increasing tiers, finance only; one pending per product.
        send(FIN, "/rates", proposal(d0, "{\"minBalance\":\"0\",\"rate\":\"2\"}"), 400);
        send(FIN, "/rates", proposal(d1, "{\"minBalance\":\"10000\",\"rate\":\"2\"},{\"minBalance\":\"500\",\"rate\":\"3\"}"), 400);
        send(FIN, "/rates", proposal(d1, "{\"minBalance\":\"0\",\"rate\":\"101\"}"), 400);
        send(SUP, "/rates", proposal(d1, "{\"minBalance\":\"0\",\"rate\":\"2\"}"), 403);
        // below 10,000 earns 2%; 10,000 and above earns 7.3% on the whole balance
        String proposed = send(FIN, "/rates", proposal(d1, "{\"minBalance\":\"0\",\"rate\":\"2\"},{\"minBalance\":\"10000\",\"rate\":\"7.3\"}"), 200);
        String rateId = JsonPath.read(proposed, "$.rateId");
        assertEquals("PENDING", JsonPath.read(proposed, "$.status"));
        assertEquals("7.3", JsonPath.read(proposed, "$.tiers[1].rate"));
        send(FIN, "/rates", proposal(d1, "{\"minBalance\":\"0\",\"rate\":\"1\"}"), 409);
        // maker-checker: the proposer cannot decide; a rejection needs a reason
        send(FIN, "/rates/" + rateId + "/approve", null, 403);
        send(TELLER, "/rates/" + rateId + "/approve", null, 403);
        send(FIN2, "/rates/" + rateId + "/reject", "{\"reason\":\"\"}", 400);
        String approved = send(FIN2, "/rates/" + rateId + "/approve", null, 200);
        assertEquals("APPROVED", JsonPath.read(approved, "$.status"));
        assertEquals("user:fin-2", JsonPath.read(approved, "$.decidedBy"));
        send(SUP, "/rates/" + rateId + "/approve", null, 409);
        mvc.perform(get(S + "/rates").with(TELLER)).andExpect(status().isForbidden());
        mvc.perform(get(S + "/rates").with(OPS)).andExpect(status().isOk())
            .andExpect(jsonPath("$[?(@.productCode == 'SAVP')].flatRate").value("6"))
            .andExpect(jsonPath("$[?(@.productCode == 'SAVP')].schedules[0].inForce").value(false));

        // Tonight still earns the flat 6%; from tomorrow the schedule's 7.3% tier: 20,000 x 7.3 / 36,500 = 4.00.
        mvc.perform(post("/api/v1/end-of-day/run").with(OPS)).andExpect(status().isOk());
        mvc.perform(post("/api/v1/end-of-day/run").with(OPS)).andExpect(status().isOk());
        assertEquals(0, new BigDecimal("6").compareTo(accrualRate(d0)));
        assertEquals(0, new BigDecimal("7.3").compareTo(accrualRate(d1)));
        mvc.perform(get(S + "/accounts/" + account + "/closure-quote").with(TELLER)).andExpect(status().isOk())
            .andExpect(jsonPath("$.interestGross").value("7.29")).andExpect(jsonPath("$.interestTax").value("1.09"));
        mvc.perform(get(S + "/rates").with(FIN)).andExpect(status().isOk())
            .andExpect(jsonPath("$[?(@.productCode == 'SAVP')].schedules[0].inForce").value(true));
        // A schedule in force cannot be cancelled; a later one can, until its date.
        send(SUP, "/rates/" + rateId + "/cancel", "{\"reason\":\"Changed our mind\"}", 409);
        String later = JsonPath.read(send(FIN, "/rates", proposal(LocalDate.parse(today()).plusDays(10).toString(),
                "{\"minBalance\":\"0\",\"rate\":\"0\"}"), 200), "$.rateId");
        send(SUP, "/rates/" + later + "/approve", null, 200);
        send(SUP, "/rates/" + later + "/cancel", "{\"reason\":\"\"}", 400);
        assertEquals("CANCELLED", JsonPath.read(send(SUP, "/rates/" + later + "/cancel", "{\"reason\":\"Board withdrew it\"}", 200),
                "$.status"));

        // Tax exemption: requested by finance, approved by someone else; the member's interest is then tax-free.
        String ask = "{\"customerNumber\":\"%s\",\"certificateRef\":\"KRA-EXM-2026-001\",\"reason\":\"Registered charity exemption\","
                + "\"validFrom\":\"%s\"}";
        send(FIN, "/tax-exemptions", ask.formatted("CU26-0000000", today()), 404);
        send(TELLER, "/tax-exemptions", ask.formatted(MEMBER, today()), 403);
        String exemption = JsonPath.read(send(FIN, "/tax-exemptions", ask.formatted(MEMBER, today()), 200), "$.exemptionId");
        send(FIN, "/tax-exemptions", ask.formatted(MEMBER, today()), 409);
        send(FIN, "/tax-exemptions/" + exemption + "/approve", null, 403);
        String active = send(SUP, "/tax-exemptions/" + exemption + "/approve", null, 200);
        assertEquals("ACTIVE", JsonPath.read(active, "$.status"));
        assertEquals(Boolean.TRUE, JsonPath.read(active, "$.exemptToday"));
        mvc.perform(get(S + "/accounts/" + account + "/closure-quote").with(TELLER)).andExpect(status().isOk())
            .andExpect(jsonPath("$.interestGross").value("7.29")).andExpect(jsonPath("$.interestTax").value("0.00"));
        // Revoked from the business date: tax applies again today.
        send(FIN, "/tax-exemptions/" + exemption + "/revoke", "{\"reason\":\"\"}", 400);
        String revoked = send(FIN, "/tax-exemptions/" + exemption + "/revoke", "{\"reason\":\"Certificate withdrawn by KRA\"}", 200);
        assertEquals("REVOKED", JsonPath.read(revoked, "$.status"));
        assertEquals(today(), JsonPath.read(revoked, "$.revokedOn"));
        mvc.perform(get(S + "/accounts/" + account + "/closure-quote").with(TELLER)).andExpect(status().isOk())
            .andExpect(jsonPath("$.interestTax").value("1.09"));

        // An exemption for one account (ADR-0085): only the member's own open account; it excludes a member-wide one.
        String forAccount = "{\"customerNumber\":\"%s\",\"certificateRef\":\"KRA-EXM-2026-002\",\"reason\":\"Pension savings exemption\","
                + "\"validFrom\":\"%s\",\"accountNumber\":\"%s\"}";
        send(FIN, "/tax-exemptions", forAccount.formatted(MEMBER, today(), "NO-SUCH-ACCOUNT"), 404);
        String accountExemption = send(FIN, "/tax-exemptions", forAccount.formatted(MEMBER, today(), account), 200);
        assertEquals(account, JsonPath.read(accountExemption, "$.accountNumber"));
        send(FIN, "/tax-exemptions", ask.formatted(MEMBER, today()), 409);
        String accountExemptionId = JsonPath.read(accountExemption, "$.exemptionId");
        send(SUP, "/tax-exemptions/" + accountExemptionId + "/approve", null, 200);
        mvc.perform(get(S + "/accounts/" + account + "/closure-quote").with(TELLER)).andExpect(status().isOk())
            .andExpect(jsonPath("$.interestTax").value("0.00"));
        send(FIN, "/tax-exemptions/" + accountExemptionId + "/revoke", "{\"reason\":\"Account no longer a pension account\"}", 200);
        mvc.perform(get(S + "/accounts/" + account + "/closure-quote").with(TELLER)).andExpect(status().isOk())
            .andExpect(jsonPath("$.interestTax").value("1.09"));
        mvc.perform(get(S + "/tax-exemptions").with(OPS)).andExpect(status().isOk()).andExpect(jsonPath("$.length()").value(2))
            .andExpect(jsonPath("$[1].accountNumber").doesNotExist());

        // Banded tiers (ADR-0084): each slice earns its own rate. From tomorrow the first 10,000 earns 2% and the rest 7.3%
        // (the balance is 20,000 plus any interest already credited), shown at the highest rate reached (7.3%).
        String tomorrow = LocalDate.parse(today()).plusDays(1).toString();
        String banded = "{\"productCode\":\"SAVP\",\"effectiveFrom\":\"%s\",\"reason\":\"Board resolution 9 of 2026\","
                + "\"tierMethod\":\"%s\",\"tiers\":[{\"minBalance\":\"0\",\"rate\":\"2\"},{\"minBalance\":\"10000\",\"rate\":\"7.3\"}]}";
        send(FIN, "/rates", banded.formatted(tomorrow, "TIERED"), 400);
        String bandedId = JsonPath.read(send(FIN, "/rates", banded.formatted(tomorrow, "BANDED"), 200), "$.rateId");
        assertEquals("BANDED", JsonPath.read(send(SUP, "/rates/" + bandedId + "/approve", null, 200), "$.tierMethod"));
        mvc.perform(post("/api/v1/end-of-day/run").with(OPS)).andExpect(status().isOk());
        mvc.perform(post("/api/v1/end-of-day/run").with(OPS)).andExpect(status().isOk());
        assertEquals(0, new BigDecimal("7.3").compareTo(accrualRate(tomorrow)));
        assertEquals(Boolean.TRUE, owner().queryForObject(
                "SELECT balance >= 20000 AND banded_exact = daily_exact"
                + " AND daily_exact = round((10000 * 2 + (balance - 10000) * 7.3) / 36500, 10)"
                + " AND daily_exact < round(balance * 7.3 / 36500, 10)"
                + " FROM savings.interest_accrual WHERE account_id = 'ab000000-0000-0000-0000-000000009821' AND business_date = ?::date",
                Boolean.class, tomorrow));

        mvc.perform(get("/api/v1/accounting/reconciliation").with(FIN)).andExpect(status().isOk())
            .andExpect(jsonPath("$.differences").value(0));
    }
}
