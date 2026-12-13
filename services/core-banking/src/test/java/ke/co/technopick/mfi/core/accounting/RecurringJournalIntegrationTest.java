package ke.co.technopick.mfi.core.accounting;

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
 * Recurring and auto-reversing journals (increment 65, ADR-0065) on the small TEST-ONLY book, closed from
 * 28 November to 1 December 2026: a one-off accrual reversed on 1 December, a month-end audit fee accrual
 * posted at the 30 November close and reversed at the next, and a template whose account was blocked, which
 * fails without stopping end of day.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest
class RecurringJournalIntegrationTest {

    static final String T = "00000000-0000-0000-0000-0000000000c3";
    static final String A = "/api/v1/accounting";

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
        String sql = new String(RecurringJournalIntegrationTest.class.getResourceAsStream("/perf/perf-seed-TEST-ONLY.sql").readAllBytes(),
                StandardCharsets.UTF_8).replace("{T}", T).replace("{NS}", "10").replace("{NL}", "10");
        Path file = Files.createTempFile("rj-seed", ".sql");
        Files.writeString(file, sql);
        PG.copyFileToContainer(MountableFile.forHostPath(file), "/tmp/seed.sql");
        var r = PG.execInContainer("psql", "-v", "ON_ERROR_STOP=1", "-q", "-U", PG.getUsername(), "-d", PG.getDatabaseName(),
                "-f", "/tmp/seed.sql");
        assertEquals(0, r.getExitCode(), r.getStderr());
        owner().update("""
                INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency) VALUES
                  (?::uuid, '5400-AUDIT-FEES', 'Audit fees (TEST)', 'EXPENSE', 'KES'),
                  (?::uuid, '5410-RENT', 'Rent (TEST)', 'EXPENSE', 'KES'),
                  (?::uuid, '5420-UTILITIES', 'Utilities (TEST)', 'EXPENSE', 'KES'),
                  (?::uuid, '2850-ACCRUED-EXPENSES', 'Accrued expenses (TEST)', 'LIABILITY', 'KES')
                """, T, T, T, T);
    }

    static String lines(String debit, String credit, String amount) {
        return "[{\"accountCode\":\"%s\",\"side\":\"DEBIT\",\"amount\":\"%s\",\"branchCode\":\"NBO01\"},"
                .formatted(debit, amount)
                + "{\"accountCode\":\"%s\",\"side\":\"CREDIT\",\"amount\":\"%s\",\"branchCode\":\"NBO01\"}]".formatted(credit, amount);
    }

    String template(JwtRequestPostProcessor who, String key, int interval, int day, String start, boolean reverse, String lines, int expected)
            throws Exception {
        return mvc.perform(post(A + "/recurring-journals").with(who).contentType(MediaType.APPLICATION_JSON)
                .content(("{\"idempotencyKey\":\"%s\",\"narrative\":\"Monthly accrual for the test book\",\"intervalMonths\":%d,"
                        + "\"dayOfMonth\":%d,\"startDate\":\"%s\",\"reverseNextDay\":%s,\"lines\":%s}")
                        .formatted(key, interval, day, start, reverse, lines)))
            .andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }

    String close() throws Exception {
        return mvc.perform(post("/api/v1/end-of-day/run").with(OPS)).andExpect(status().isOk()).andReturn().getResponse()
            .getContentAsString();
    }

    BigDecimal balance(String account) {
        return owner().queryForObject("""
                SELECT COALESCE(sum(CASE side WHEN 'D' THEN amount ELSE -amount END), 0) FROM ledger.journal_line
                 WHERE tenant_id = ?::uuid AND account_code = ?
                """, BigDecimal.class, T, account);
    }

    @Test
    void endOfDayPostsRecurringJournalsAndReversesAccrualsOnTheirDate() throws Exception {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(SecurityMockMvcConfigurers.springSecurity()).build();
        seed();

        // A one-off accrual dated today (28 Nov), reversed on 1 Dec. The reversal must follow the journal, within a year.
        String oneOff = "{\"idempotencyKey\":\"%s\",\"narrative\":\"Accrue November electricity bill\",\"reverseOn\":\"%s\",\"lines\":%s}";
        String utilities = lines("5420-UTILITIES", "2850-ACCRUED-EXPENSES", "1200.00");
        mvc.perform(post(A + "/manual-journals").with(FIN1).contentType(MediaType.APPLICATION_JSON)
                .content(oneOff.formatted("mj-same", "2026-11-28", utilities))).andExpect(status().isBadRequest());
        mvc.perform(post(A + "/manual-journals").with(FIN1).contentType(MediaType.APPLICATION_JSON)
                .content(oneOff.formatted("mj-far", "2027-12-01", utilities))).andExpect(status().isBadRequest());
        String mj = mvc.perform(post(A + "/manual-journals").with(FIN1).contentType(MediaType.APPLICATION_JSON)
                .content(oneOff.formatted("mj-elec", "2026-12-01", utilities))).andExpect(status().isOk())
            .andExpect(jsonPath("$.reverseOn").value("2026-12-01")).andReturn().getResponse().getContentAsString();
        String mjId = JsonPath.read(mj, "$.journalId");
        mvc.perform(post(A + "/manual-journals/" + mjId + "/post").with(FIN2).contentType(MediaType.APPLICATION_JSON).content("{}"))
            .andExpect(status().isOk()).andExpect(jsonPath("$.status").value("POSTED"));

        // A second accrual whose reversal finance cancels (ADR-0082): asked with a reason, decided by someone else.
        String waterId = JsonPath.read(mvc.perform(post(A + "/manual-journals").with(FIN1).contentType(MediaType.APPLICATION_JSON)
                .content(oneOff.formatted("mj-water", "2026-12-01", lines("5420-UTILITIES", "2850-ACCRUED-EXPENSES", "800.00"))))
            .andExpect(status().isOk()).andReturn().getResponse().getContentAsString(), "$.journalId");
        String cancel = A + "/manual-journals/" + waterId + "/reversal-cancellation";
        String keep = "{\"reason\":\"Supplier invoice received; the accrual stays\"}";
        mvc.perform(post(cancel).with(FIN1).contentType(MediaType.APPLICATION_JSON).content(keep)).andExpect(status().isConflict());
        mvc.perform(post(A + "/manual-journals/" + waterId + "/post").with(FIN2).contentType(MediaType.APPLICATION_JSON).content("{}"))
            .andExpect(status().isOk());
        mvc.perform(post(cancel).with(FIN1).contentType(MediaType.APPLICATION_JSON).content("{\"reason\":\"short\"}"))
            .andExpect(status().isBadRequest());
        mvc.perform(post(cancel).with(SUP).contentType(MediaType.APPLICATION_JSON).content(keep)).andExpect(status().isForbidden());
        mvc.perform(post(cancel).with(FIN1).contentType(MediaType.APPLICATION_JSON).content(keep)).andExpect(status().isOk())
            .andExpect(jsonPath("$.reversalCancellation.status").value("REQUESTED"))
            .andExpect(jsonPath("$.reversalCancellation.requestedBy").value("user:fin-1"));
        mvc.perform(post(cancel).with(FIN1).contentType(MediaType.APPLICATION_JSON).content(keep)).andExpect(status().isConflict());
        mvc.perform(post(cancel + "/approve").with(FIN1).contentType(MediaType.APPLICATION_JSON).content("{}"))
            .andExpect(status().isForbidden());
        mvc.perform(post(cancel + "/reject").with(FIN2).contentType(MediaType.APPLICATION_JSON).content("{}"))
            .andExpect(status().isBadRequest());
        mvc.perform(post(cancel + "/reject").with(FIN2).contentType(MediaType.APPLICATION_JSON)
                .content("{\"reason\":\"Attach the invoice first\"}")).andExpect(status().isOk())
            .andExpect(jsonPath("$.reversalCancellation.status").value("REJECTED"));
        mvc.perform(post(cancel).with(FIN1).contentType(MediaType.APPLICATION_JSON).content(keep)).andExpect(status().isOk());
        mvc.perform(post(cancel + "/approve").with(SUP).contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isOk())
            .andExpect(jsonPath("$.reversalCancellation.status").value("APPROVED"))
            .andExpect(jsonPath("$.reversalCancellation.decidedBy").value("user:sup-1"));

        // Templates: not before today, intervals 1/3/6/12, no control accounts; the proposer cannot activate.
        String audit = lines("5400-AUDIT-FEES", "2850-ACCRUED-EXPENSES", "5000.00");
        template(FIN1, "rt-past", 1, 31, "2026-11-27", true, audit, 400);
        template(FIN1, "rt-int", 2, 31, "2026-11-28", true, audit, 400);
        template(FIN1, "rt-ctl", 1, 31, "2026-11-28", true, lines("5400-AUDIT-FEES", "2110-SAVINGS-CONTROL", "5000.00"), 400);
        template(SUP, "rt-sup", 1, 31, "2026-11-28", true, audit, 403);
        String auditT = template(FIN1, "rt-audit", 1, 31, "2026-11-28", true, audit, 200);
        String auditId = JsonPath.read(auditT, "$.recurringId");
        assertEquals(List.of("2026-11-30", "2026-12-31", "2027-01-31"), JsonPath.read(auditT, "$.nextOccurrences"));
        assertEquals(auditT, template(FIN1, "rt-audit", 1, 31, "2026-11-28", true, audit, 200).replace("\"replayed\":true",
                "\"replayed\":false"));
        mvc.perform(post(A + "/recurring-journals/" + auditId + "/activate").with(FIN1)
                .contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isForbidden());
        mvc.perform(post(A + "/recurring-journals/" + auditId + "/activate").with(OPS)
                .contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isForbidden());
        mvc.perform(post(A + "/recurring-journals/" + auditId + "/activate").with(SUP)
                .contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isOk())
            .andExpect(jsonPath("$.status").value("ACTIVE")).andExpect(jsonPath("$.decidedBy").value("user:sup-1"));
        mvc.perform(post(A + "/recurring-journals/" + auditId + "/activate").with(FIN2)
                .contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isConflict());

        // Rent on the 29th, whose account is blocked before it falls due; and one ended before its first date.
        String rentId = JsonPath.read(template(FIN2, "rt-rent", 1, 29, "2026-11-28", false,
                lines("5410-RENT", "2850-ACCRUED-EXPENSES", "30000.00"), 200), "$.recurringId");
        mvc.perform(post(A + "/recurring-journals/" + rentId + "/activate").with(FIN1)
                .contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isOk());
        String endedId = JsonPath.read(template(FIN1, "rt-ended", 1, 30, "2026-11-28", false,
                lines("5420-UTILITIES", "2850-ACCRUED-EXPENSES", "700.00"), 200), "$.recurringId");
        mvc.perform(post(A + "/recurring-journals/" + endedId + "/reject").with(FIN2).contentType(MediaType.APPLICATION_JSON)
                .content("{}")).andExpect(status().isBadRequest());
        mvc.perform(post(A + "/recurring-journals/" + endedId + "/activate").with(FIN2)
                .contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isOk());
        mvc.perform(post(A + "/recurring-journals/" + endedId + "/end").with(FIN2).contentType(MediaType.APPLICATION_JSON)
                .content("{\"reason\":\"x\"}")).andExpect(status().isBadRequest());
        mvc.perform(post(A + "/recurring-journals/" + endedId + "/end").with(SUP).contentType(MediaType.APPLICATION_JSON)
                .content("{\"reason\":\"Utilities now billed directly\"}")).andExpect(status().isOk())
            .andExpect(jsonPath("$.status").value("ENDED")).andExpect(jsonPath("$.nextOccurrences").isEmpty());
        owner().update("UPDATE ledger.gl_account SET status = 'BLOCKED' WHERE tenant_id = ?::uuid AND account_code = '5410-RENT'", T);

        // 28 Nov: nothing due. 29 Nov: the rent cannot post; the failure is recorded and the day still closes.
        assertEquals(0, (int) JsonPath.read(close(), "$.recurringJournalsPosted"));
        String d29 = close();
        assertEquals(0, (int) JsonPath.read(d29, "$.recurringJournalsPosted"));
        assertEquals(1, (int) JsonPath.read(d29, "$.scheduledJournalFailures"));
        mvc.perform(get(A + "/scheduled-journal-failures").with(FIN1)).andExpect(status().isOk())
            .andExpect(jsonPath("$.length()").value(1)).andExpect(jsonPath("$[0].kind").value("RECURRING"))
            .andExpect(jsonPath("$[0].refId").value(rentId)).andExpect(jsonPath("$[0].businessDate").value("2026-11-29"));

        // 30 Nov (month end): the audit fee accrues; the ended template posts nothing.
        String d30 = close();
        assertEquals(1, (int) JsonPath.read(d30, "$.recurringJournalsPosted"));
        assertEquals(0, (int) JsonPath.read(d30, "$.reconciliationDifferences"));
        assertEquals(0, new BigDecimal("5000.00").compareTo(balance("5400-AUDIT-FEES")));
        assertEquals(0, new BigDecimal("-7000.00").compareTo(balance("2850-ACCRUED-EXPENSES")));
        // On 1 Dec the electricity reversal is due: too late to cancel it.
        mvc.perform(post(A + "/manual-journals/" + mjId + "/reversal-cancellation").with(FIN1).contentType(MediaType.APPLICATION_JSON)
                .content("{\"reason\":\"Keep the electricity accrual after all\"}")).andExpect(status().isConflict());
        String generated = mvc.perform(get(A + "/manual-journals?status=POSTED").with(FIN1)).andExpect(status().isOk())
            .andReturn().getResponse().getContentAsString();
        assertEquals(List.of("2026-11-30"), JsonPath.read(generated, "$[?(@.recurringId == '" + auditId + "')].occurrenceDate"));
        assertEquals(List.of("user:fin-1"), JsonPath.read(generated, "$[?(@.recurringId == '" + auditId + "')].requestedBy"));
        assertEquals(List.of("user:sup-1"), JsonPath.read(generated, "$[?(@.recurringId == '" + auditId + "')].decidedBy"));
        assertEquals(List.of("2026-12-01"), JsonPath.read(generated, "$[?(@.recurringId == '" + auditId + "')].reverseOn"));

        // 1 Dec: both accruals reversed, dated 1 Dec; accrued expenses back to zero, November's expenses kept.
        String d1 = close();
        assertEquals(2, (int) JsonPath.read(d1, "$.journalsReversed"));
        assertEquals(0, (int) JsonPath.read(d1, "$.scheduledJournalFailures"));
        // the cancelled water accrual stays
        assertEquals(0, new BigDecimal("-800.00").compareTo(balance("2850-ACCRUED-EXPENSES")));
        assertEquals(0, BigDecimal.ZERO.compareTo(balance("5400-AUDIT-FEES")));
        assertEquals(1, owner().queryForObject("""
                SELECT count(*) FROM ledger.journal_line l JOIN ledger.journal_entry e ON e.tenant_id = l.tenant_id AND e.entry_id = l.entry_id
                 WHERE e.tenant_id = ?::uuid AND e.source = 'MANUAL' AND e.business_date = '2026-11-30' AND l.account_code = '5400-AUDIT-FEES'
                """, Integer.class, T));
        assertEquals(2, owner().queryForObject("""
                SELECT count(*) FROM ledger.journal_entry WHERE tenant_id = ?::uuid AND source = 'MANUAL_REVERSAL'
                   AND business_date = '2026-12-01' AND reverses_entry_id IS NOT NULL
                """, Integer.class, T));
        String posted = mvc.perform(get(A + "/manual-journals?status=POSTED").with(FIN1)).andExpect(status().isOk())
            .andReturn().getResponse().getContentAsString();
        assertEquals(List.of("2026-12-01"), JsonPath.read(posted, "$[?(@.journalId == '" + mjId + "')].reversedOn"));
        String list = mvc.perform(get(A + "/recurring-journals").with(OPS)).andExpect(status().isOk()).andReturn().getResponse()
            .getContentAsString();
        assertEquals(List.of("2026-12-01"), JsonPath.read(list, "$[?(@.recurringId == '" + auditId + "')].occurrences[0].reversedOn"));
        assertEquals(List.of(List.of("2026-12-31", "2027-01-31", "2027-02-28")),
                JsonPath.read(list, "$[?(@.recurringId == '" + auditId + "')].nextOccurrences"));

        // The next close does not post or reverse anything again.
        String d2 = close();
        assertEquals(0, (int) JsonPath.read(d2, "$.recurringJournalsPosted"));
        assertEquals(0, (int) JsonPath.read(d2, "$.journalsReversed"));
        assertTrue(new BigDecimal("-800.00").compareTo(balance("2850-ACCRUED-EXPENSES")) == 0);
        mvc.perform(post(A + "/recurring-journals").with(FIN1).contentType(MediaType.APPLICATION_JSON).content("{}"))
            .andExpect(status().isBadRequest());
        assertTrue(mvc.perform(get(A + "/scheduled-journal-failures").with(FIN1)).andReturn().getResponse().getContentAsString()
            .contains("5410-RENT"));
    }
}
