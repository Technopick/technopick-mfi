package ke.co.technopick.mfi.core.regulatory;

import static org.hamcrest.Matchers.containsString;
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
import java.util.List;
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
 * The insider and off-balance-sheet registers behind SASRA Form 8 parts 2 and 3 (increment 76, ADR-0076) on the small
 * TEST-ONLY book: member Load1 (a 12,000.00 loan) is registered as a director and Load2 as an employee; a bank guarantee
 * is confirmed; after the day closes Form 8 shows their loans and the guarantee; insiders cannot guarantee a loan
 * until finance allows it.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest
class DisclosureRegisterIntegrationTest {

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

    static final JwtRequestPostProcessor FIN = as("fin-1", "FINANCE");
    static final JwtRequestPostProcessor FIN2 = as("fin-2", "FINANCE");
    static final JwtRequestPostProcessor SUP = as("sup-1", "SUPERVISOR");
    static final JwtRequestPostProcessor OPS = as("ops-1", "OPERATIONS");
    static final JwtRequestPostProcessor OFFICER = as("lo-1", "LOAN_OFFICER");

    void seed() throws Exception {
        String sql = new String(DisclosureRegisterIntegrationTest.class.getResourceAsStream("/perf/perf-seed-TEST-ONLY.sql").readAllBytes(),
                StandardCharsets.UTF_8).replace("{T}", T).replace("{NS}", "10").replace("{NL}", "10");
        Path file = Files.createTempFile("disclosure-seed", ".sql");
        Files.writeString(file, sql);
        PG.copyFileToContainer(MountableFile.forHostPath(file), "/tmp/seed.sql");
        var r = PG.execInContainer("psql", "-v", "ON_ERROR_STOP=1", "-q", "-U", PG.getUsername(), "-d", PG.getDatabaseName(),
                "-f", "/tmp/seed.sql");
        assertEquals(0, r.getExitCode(), r.getStderr());
    }

    Map<String, Object> member(String lastName) {
        return owner().queryForMap("""
                SELECT c.customer_number, a.account_number FROM customer.customer c
                  JOIN savings.deposit_account a ON a.tenant_id = c.tenant_id AND a.customer_id = c.customer_id
                 WHERE c.tenant_id = ?::uuid AND c.last_name = ?
                """, T, lastName);
    }

    static final String R = "/api/v1/regulatory";

    String send(JwtRequestPostProcessor who, String path, String body, int expected) throws Exception {
        var req = post(R + path).with(who);
        if (body != null) {
            req = req.contentType(MediaType.APPLICATION_JSON).content(body);
        }
        return mvc.perform(req).andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }

    static String insider(String customer, String category, String from) {
        return "{\"customerNumber\":\"%s\",\"category\":\"%s\",\"position\":\"Board member\",\"reason\":\"Elected at the AGM\",\"fromDate\":\"%s\"}"
            .formatted(customer, category, from);
    }

    String pledge(String application, String key, Map<String, Object> guarantor, int expected) throws Exception {
        return mvc.perform(post("/api/v1/lending/applications/" + application + "/guarantees").with(OFFICER)
                .contentType(MediaType.APPLICATION_JSON).content("""
                    {"idempotencyKey":"%s","guarantorNumber":"%s","accountNumber":"%s","amount":"500","consentReference":"Form G-%s signed"}
                    """.formatted(key, guarantor.get("customer_number"), guarantor.get("account_number"), key)))
            .andExpect(status().is(expected)).andReturn().getResponse().getContentAsString();
    }

    @Test
    void insidersAndContingenciesReachForm8() throws Exception {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(SecurityMockMvcConfigurers.springSecurity()).build();
        seed();
        Map<String, Object> m1 = member("Load1");
        Map<String, Object> m2 = member("Load2");
        Map<String, Object> m3 = member("Load3");
        String c1 = (String) m1.get("customer_number");
        String c2 = (String) m2.get("customer_number");
        String today = owner().queryForObject("SELECT current_date_::text FROM tenancy.business_date WHERE tenant_id = ?::uuid", String.class, T);

        // Insiders: finance or a supervisor records; not in the future; a different person confirms; reject needs a reason.
        mvc.perform(get(R + "/insiders").with(OFFICER)).andExpect(status().isForbidden());
        send(FIN, "/insiders", insider(c1, "DIRECTOR", "2099-01-01"), 400);
        String director = send(FIN, "/insiders", insider(c1, "DIRECTOR", "2026-11-01"), 200);
        assertEquals("PENDING", JsonPath.read(director, "$.status"));
        send(FIN, "/insiders", insider(c1, "DIRECTOR", "2026-11-01"), 409);
        String directorId = JsonPath.read(director, "$.insiderId");
        send(FIN, "/insiders/" + directorId + "/confirm", null, 403);
        assertEquals("ACTIVE", JsonPath.read(send(SUP, "/insiders/" + directorId + "/confirm", null, 200), "$.status"));
        String employee = send(SUP, "/insiders", insider(c2, "EMPLOYEE", "2026-11-01"), 200);
        String employeeId = JsonPath.read(employee, "$.insiderId");
        send(FIN, "/insiders/" + employeeId + "/reject", "{}", 400);
        send(FIN, "/insiders/" + employeeId + "/confirm", null, 200);
        // a third entry stays pending and is not counted
        String pending = send(FIN, "/insiders", insider((String) m3.get("customer_number"), "EMPLOYEE", today), 200);

        // Off-balance-sheet items: finance records, another person confirms.
        String item = """
            {"category":"GUARANTEE_COMMITMENT","description":"Bank guarantee for the office lease","counterparty":"Test Landlord Ltd",
             "reference":"BG-001","amount":"250000.00","fromDate":"2026-11-01"}""";
        send(SUP, "/off-balance-items", item, 403);
        String guarantee = send(FIN, "/off-balance-items", item, 200);
        send(FIN, "/off-balance-items", item, 409);
        send(SUP, "/off-balance-items/" + JsonPath.read(guarantee, "$.itemId") + "/confirm", null, 200);
        send(FIN, "/off-balance-items", """
            {"category":"OTHER_CONTINGENT","description":"Pending court claim by a supplier","counterparty":"Test Supplier",
             "reference":"HCCC-12","amount":"80000","fromDate":"2026-11-20"}""", 200);

        // Close the day; Form 8 shows the insiders' loans at that day's end of day and the confirmed guarantee.
        mvc.perform(post("/api/v1/end-of-day/run").with(OPS)).andExpect(status().isOk());
        BigDecimal p1 = owner().queryForObject("""
                SELECT COALESCE(sum(s.outstanding_principal), 0) FROM lending.arrears_snapshot s JOIN lending.loan l ON l.loan_id = s.loan_id
                  JOIN customer.customer c ON c.customer_id = l.customer_id WHERE s.as_of = ?::date AND c.customer_number = ?
                """, BigDecimal.class, today, c1);
        BigDecimal p2 = owner().queryForObject("""
                SELECT COALESCE(sum(s.outstanding_principal), 0) FROM lending.arrears_snapshot s JOIN lending.loan l ON l.loan_id = s.loan_id
                  JOIN customer.customer c ON c.customer_id = l.customer_id WHERE s.as_of = ?::date AND c.customer_number = ?
                """, BigDecimal.class, today, c2);
        assertTrue(p1.signum() > 0 && p2.signum() > 0, "the seeded insiders have loans");
        String f8 = mvc.perform(get(R + "/forms/other-disclosures?asOf=" + today).with(FIN)).andExpect(status().isOk())
            .andReturn().getResponse().getContentAsString();
        assertEquals(List.of(p1.setScale(2).toPlainString()), JsonPath.read(f8, "$.rows[?(@.ref == '2.1')].current"));
        assertEquals(List.of(p2.setScale(2).toPlainString()), JsonPath.read(f8, "$.rows[?(@.ref == '2.2')].current"));
        assertEquals(List.of(p1.add(p2).setScale(2).toPlainString()), JsonPath.read(f8, "$.rows[?(@.ref == '2.3')].current"));
        assertEquals(List.of("0.00"), JsonPath.read(f8, "$.rows[?(@.ref == '2.3')].prior"));
        assertEquals(List.of("250000.00"), JsonPath.read(f8, "$.rows[?(@.ref == '3.1')].current"));
        assertEquals(List.of("0.00"), JsonPath.read(f8, "$.rows[?(@.ref == '3.2')].current"));
        assertEquals(List.of("250000.00"), JsonPath.read(f8, "$.rows[?(@.ref == '3.3')].current"));
        assertTrue(JsonPath.<List<String>>read(f8, "$.notes").stream()
            .anyMatch(n -> n.startsWith("1 insider entry and 1 off-balance-sheet item wait")), f8);
        mvc.perform(get(R + "/insiders").with(SUP)).andExpect(status().isOk()).andExpect(jsonPath("$.length()").value(3))
            .andExpect(jsonPath("$[?(@.customerNumber == '" + c1 + "')].outstandingPrincipal").value(p1.setScale(2).toPlainString()));

        // Insiders cannot guarantee a loan until finance allows it.
        String application = JsonPath.read(mvc.perform(post("/api/v1/lending/applications").with(OFFICER)
                .contentType(MediaType.APPLICATION_JSON).content("""
                {"idempotencyKey":"ins-a1","customerRef":"%s","productCode":"BIASHARA","branchCode":"NBO01",
                 "principal":"5000","termMonths":12,"purpose":"Restock the shop"}
                """.formatted(m3.get("customer_number")))).andExpect(status().isOk()).andReturn().getResponse().getContentAsString(),
                "$.applicationId");
        mvc.perform(post("/api/v1/lending/applications/" + application + "/guarantees").with(OFFICER)
                .contentType(MediaType.APPLICATION_JSON).content("""
                    {"idempotencyKey":"ins-g1","guarantorNumber":"%s","accountNumber":"%s","amount":"500","consentReference":"Form G-1 signed"}
                    """.formatted(c1, m1.get("account_number"))))
            .andExpect(status().isUnprocessableContent()).andExpect(jsonPath("$.code").value("INSIDER_GUARANTOR"));
        mvc.perform(put(R + "/insider-settings").with(SUP).contentType(MediaType.APPLICATION_JSON).content("{\"insidersMayGuarantee\":true}"))
            .andExpect(status().isForbidden());
        mvc.perform(put(R + "/insider-settings").with(FIN).contentType(MediaType.APPLICATION_JSON).content("{\"insidersMayGuarantee\":true}"))
            .andExpect(status().isOk()).andExpect(jsonPath("$.insidersMayGuarantee").value(true));
        pledge(application, "ins-g2", m1, 200);

        // Insider lending (ADR-0081): the report on the closed day lists both confirmed insiders' loans.
        mvc.perform(get(R + "/insider-lending").with(OFFICER)).andExpect(status().isForbidden());
        mvc.perform(get(R + "/insider-lending?date=2099-01-01").with(FIN)).andExpect(status().isBadRequest());
        mvc.perform(get(R + "/insider-lending").with(SUP)).andExpect(status().isOk())
            .andExpect(jsonPath("$.asOf").value(today)).andExpect(jsonPath("$.insiders").value(2))
            .andExpect(jsonPath("$.insidersWithLoans").value(2))
            .andExpect(jsonPath("$.outstandingPrincipal").value(p1.add(p2).setScale(2).toPlainString()))
            .andExpect(jsonPath("$.nonPerformingLoans").value(0)).andExpect(jsonPath("$.restrictedProductLoans").value(0))
            .andExpect(jsonPath("$.lines[?(@.customerNumber == '" + c1 + "')].category").value("DIRECTOR"))
            .andExpect(jsonPath("$.lines[?(@.customerNumber == '" + c1 + "')].productOpenToAllMembers").value(true));

        // An insider's sign-in is recorded with them; they cannot submit their own application.
        Map<String, Object> m4 = member("Load4");
        String c4 = (String) m4.get("customer_number");
        send(FIN, "/insiders", insider(c4, "EMPLOYEE", today).replace("}", ",\"staffLogin\":\"lo 2\"}"), 400);
        String staff = send(FIN, "/insiders", insider(c4, "EMPLOYEE", today).replace("}", ",\"staffLogin\":\"lo-2\"}"), 200);
        assertEquals("user:lo-2", JsonPath.read(staff, "$.staffLogin"));
        String loanApp = """
                {"idempotencyKey":"%s","customerRef":"%s","productCode":"BIASHARA","branchCode":"NBO01",
                 "principal":"5000","termMonths":12,"purpose":"School fees"}
                """;
        mvc.perform(post("/api/v1/lending/applications").with(as("lo-2", "LOAN_OFFICER")).contentType(MediaType.APPLICATION_JSON)
                .content(loanApp.formatted("ins-own", c4)))
            .andExpect(status().isUnprocessableContent()).andExpect(jsonPath("$.code").value("INSIDER_OWN_LOAN"));

        // Insiders borrow only on products open to all members; finance changes that, with a reason.
        mvc.perform(get(R + "/loan-product-access").with(SUP)).andExpect(status().isOk())
            .andExpect(jsonPath("$[?(@.productCode == 'BIASHARA')].openToAllMembers").value(true));
        mvc.perform(put(R + "/loan-product-access/BIASHARA").with(SUP).contentType(MediaType.APPLICATION_JSON)
                .content("{\"openToAllMembers\":false,\"reason\":\"Staff product only\"}")).andExpect(status().isForbidden());
        mvc.perform(put(R + "/loan-product-access/BIASHARA").with(FIN).contentType(MediaType.APPLICATION_JSON)
                .content("{\"openToAllMembers\":false,\"reason\":\"Staff product only\"}")).andExpect(status().isOk())
            .andExpect(jsonPath("$.openToAllMembers").value(false)).andExpect(jsonPath("$.changedBy").value("user:fin-1"));
        mvc.perform(post("/api/v1/lending/applications").with(OFFICER).contentType(MediaType.APPLICATION_JSON)
                .content(loanApp.formatted("ins-terms", c4)))
            .andExpect(status().isUnprocessableContent()).andExpect(jsonPath("$.code").value("INSIDER_TERMS"));
        mvc.perform(put(R + "/loan-product-access/BIASHARA").with(FIN).contentType(MediaType.APPLICATION_JSON)
                .content("{\"openToAllMembers\":true,\"reason\":\"Open to every member again\"}")).andExpect(status().isOk());
        mvc.perform(post("/api/v1/lending/applications").with(OFFICER).contentType(MediaType.APPLICATION_JSON)
                .content(loanApp.formatted("ins-ok", c4))).andExpect(status().isOk());
        assertEquals(2, owner().queryForObject("SELECT count(*) FROM lending.loan_product_access_change WHERE tenant_id = ?::uuid",
                Integer.class, T));

        // Ending: no later than the business date, with a reason; the pending entry can still be rejected.
        send(FIN2, "/insiders/" + directorId + "/end", "{\"lastDay\":\"2099-01-01\",\"reason\":\"Term ended\"}", 400);
        String ended = send(FIN2, "/insiders/" + directorId + "/end", "{\"lastDay\":\"" + today + "\",\"reason\":\"Term ended\"}", 200);
        assertEquals("ENDED", JsonPath.read(ended, "$.status"));
        send(SUP, "/insiders/" + JsonPath.read(pending, "$.insiderId") + "/reject", "{\"reason\":\"Not on the payroll\"}", 200);
        mvc.perform(get(R + "/insiders").with(SUP)).andExpect(status().isOk()).andExpect(jsonPath("$.length()").value(2));
        mvc.perform(get(R + "/insiders?all=true").with(SUP)).andExpect(status().isOk()).andExpect(jsonPath("$.length()").value(4));
    }
}
