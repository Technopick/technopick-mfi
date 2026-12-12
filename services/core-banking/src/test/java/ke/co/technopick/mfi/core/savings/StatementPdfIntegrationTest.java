package ke.co.technopick.mfi.core.savings;

import static org.hamcrest.Matchers.containsString;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors.jwt;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import com.jayway.jsonpath.JsonPath;
import java.math.BigDecimal;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
import org.apache.pdfbox.Loader;
import org.apache.pdfbox.pdmodel.PDDocument;
import org.apache.pdfbox.text.PDFTextStripper;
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
 * PDF statements and their register (increment 60, ADR-0060) on the small TEST-ONLY book.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest
class StatementPdfIntegrationTest {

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
        String sql = new String(StatementPdfIntegrationTest.class.getResourceAsStream("/perf/perf-seed-TEST-ONLY.sql").readAllBytes(),
                StandardCharsets.UTF_8).replace("{T}", T).replace("{NS}", "10").replace("{NL}", "10");
        Path file = Files.createTempFile("statement-seed", ".sql");
        Files.writeString(file, sql);
        PG.copyFileToContainer(MountableFile.forHostPath(file), "/tmp/seed.sql");
        var r = PG.execInContainer("psql", "-v", "ON_ERROR_STOP=1", "-q", "-U", PG.getUsername(), "-d", PG.getDatabaseName(),
                "-f", "/tmp/seed.sql");
        assertEquals(0, r.getExitCode(), r.getStderr());
    }

    static final JwtRequestPostProcessor FINANCE = as("fin-1", "FINANCE");

    record Member(String subject, String customerNumber, String account) { }

    static Member member(int i) {
        Map<String, Object> r = owner().queryForMap("""
                SELECT c.customer_number, a.account_number
                  FROM lending.loan l JOIN customer.customer c ON c.tenant_id = l.tenant_id AND c.customer_id = l.customer_id
                  JOIN savings.deposit_account a ON a.tenant_id = c.tenant_id AND a.customer_id = c.customer_id
                 WHERE l.tenant_id = ?::uuid AND l.loan_number = ?
                """, T, "LN-P%07d".formatted(i));
        return new Member("member-sub-" + i, (String) r.get("customer_number"), (String) r.get("account_number"));
    }

    static JwtRequestPostProcessor memberToken(Member m) {
        return jwt().jwt(j -> j.subject(m.subject()).claim("tenant_id", T).claim("customer_number", m.customerNumber())
                .claim("roles", List.of("MEMBER"))).authorities(new SimpleGrantedAuthority("ROLE_MEMBER"));
    }

    static String text(byte[] pdf) throws Exception {
        try (PDDocument doc = Loader.loadPDF(pdf)) {
            return new PDFTextStripper().getText(doc);
        }
    }

    /** 120 TEST-ONLY credits of 10.00 into the account on the seed's business date, enough for three pages. */
    static void deposits(String account) {
        owner().execute("""
                BEGIN;
                CREATE TEMP TABLE e AS SELECT gen_random_uuid() AS id, g FROM generate_series(1, 120) g;
                INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
                SELECT '%1$s', e.id, 'stmt-test-' || e.g, date '2026-11-28', 'MIGRATION', 'stmt-test', 'perf:migration' FROM e;
                INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code)
                SELECT '%1$s', e.id, 1, '1000-VAULT-' || a.branch_code, 'D', 10, 'KES', a.branch_code
                  FROM e, savings.deposit_account a WHERE a.tenant_id = '%1$s' AND a.account_number = '%2$s';
                INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code,
                    subledger_account_id)
                SELECT '%1$s', e.id, 2, '2110-SAVINGS-CONTROL', 'C', 10, 'KES', a.branch_code, a.account_id
                  FROM e, savings.deposit_account a WHERE a.tenant_id = '%1$s' AND a.account_number = '%2$s';
                COMMIT;
                """.formatted(T, account));
    }

    @Test
    void aPdfStatementIsIssuedRegisteredAndCheckable() throws Exception {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(SecurityMockMvcConfigurers.springSecurity()).build();
        seed();
        Member one = member(1);
        Member two = member(2);
        deposits(one.account());

        // Staff download: a PDF with the reference printed on every page.
        var res = mvc.perform(get(S + "/accounts/" + one.account() + "/statement.pdf").with(TELLER)).andExpect(status().isOk())
            .andExpect(header().string("Content-Type", "application/pdf"))
            .andExpect(header().string("Content-Disposition", containsString("statement-" + one.account())))
            .andReturn().getResponse();
        byte[] pdf = res.getContentAsByteArray();
        String reference = res.getHeader("X-Statement-Reference");
        assertTrue(reference.matches("ST-[A-Z2-9]{10}"), reference);
        assertEquals("%PDF-", new String(pdf, 0, 5, StandardCharsets.US_ASCII));
        String text = text(pdf);
        String json = mvc.perform(get(S + "/accounts/" + one.account() + "/statement").with(TELLER)).andExpect(status().isOk())
            .andReturn().getResponse().getContentAsString();
        String closing = new java.text.DecimalFormat("#,##0.00", java.text.DecimalFormatSymbols.getInstance(java.util.Locale.ENGLISH))
            .format(new BigDecimal((String) JsonPath.read(json, "$.closingBalance")));
        assertTrue(text.contains("TEST-ONLY - NOT A REAL STATEMENT"), text);
        assertTrue(text.contains(one.account()) && text.contains(one.customerNumber()));
        assertTrue(text.contains("Closing balance") && text.contains(closing), "closing " + closing);
        int pages = Integer.parseInt(text.replaceAll("(?s).*Page 1 of (\\d+).*", "$1"));
        assertTrue(pages >= 3, "120 lines do not fit on two pages: " + pages);
        assertTrue(text.contains("Page " + pages + " of " + pages), text);
        assertEquals(pages, text.split("Reference " + reference, -1).length - 1, "the reference on every page");

        // The register: by reference, by account, and by the file itself; a changed file does not match.
        mvc.perform(get(S + "/statements/" + reference.toLowerCase()).with(MANAGER)).andExpect(status().isOk())
            .andExpect(jsonPath("$.accountNumber").value(one.account())).andExpect(jsonPath("$.pages").value(pages))
            .andExpect(jsonPath("$.issuedBy").value("user:teller-1")).andExpect(jsonPath("$.channel").value("STAFF"))
            .andExpect(jsonPath("$.lines").value(JsonPath.<Integer>read(json, "$.lines.length()")));
        mvc.perform(post(S + "/statements/verify").with(MANAGER).contentType("application/pdf").content(pdf))
            .andExpect(status().isOk()).andExpect(jsonPath("$.reference").value(reference));
        byte[] altered = pdf.clone();
        altered[altered.length / 2] ^= 1;
        mvc.perform(post(S + "/statements/verify").with(MANAGER).contentType("application/pdf").content(altered))
            .andExpect(status().isNotFound()).andExpect(jsonPath("$.detail").value(containsString("altered")));
        mvc.perform(get(S + "/accounts/" + one.account() + "/statements").with(TELLER)).andExpect(status().isOk())
            .andExpect(jsonPath("$[0].reference").value(reference));
        mvc.perform(get(S + "/accounts/" + one.account() + "/statement.pdf").with(FINANCE)).andExpect(status().isForbidden());
        mvc.perform(get(S + "/statements/ST-ZZZZZZZZZZ").with(TELLER)).andExpect(status().isNotFound());

        // A member gets their own statement, never another member's.
        var mine = mvc.perform(get("/api/v1/member/accounts/" + one.account() + "/statement.pdf").with(memberToken(one)))
            .andExpect(status().isOk()).andReturn().getResponse();
        mvc.perform(get(S + "/statements/" + mine.getHeader("X-Statement-Reference")).with(TELLER)).andExpect(status().isOk())
            .andExpect(jsonPath("$.channel").value("MEMBER")).andExpect(jsonPath("$.issuedBy").value("member:member-sub-1"));
        mvc.perform(get("/api/v1/member/accounts/" + one.account() + "/statement.pdf").with(memberToken(two)))
            .andExpect(status().isNotFound());
        assertEquals(2, owner().queryForObject("SELECT count(*) FROM savings.statement_issue WHERE tenant_id = ?::uuid",
                Integer.class, T));
    }
}
