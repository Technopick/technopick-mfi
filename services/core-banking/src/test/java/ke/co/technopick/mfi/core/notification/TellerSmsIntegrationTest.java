package ke.co.technopick.mfi.core.notification;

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
import java.util.UUID;
import java.util.Map;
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
 * SMS for teller cash and resending failed SMS (increment 61, ADR-0061) on the small TEST-ONLY book: till P-T1 at NBO01,
 * members 1-3 of the seed, SMS switched on by a supervisor.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest
class TellerSmsIntegrationTest {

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
        String sql = new String(TellerSmsIntegrationTest.class.getResourceAsStream("/perf/perf-seed-TEST-ONLY.sql").readAllBytes(),
                StandardCharsets.UTF_8).replace("{T}", T).replace("{NS}", "10").replace("{NL}", "10");
        Path file = Files.createTempFile("teller-sms-seed", ".sql");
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

    static final JwtRequestPostProcessor OPS = as("ops-1", "OPERATIONS");
    static final JwtRequestPostProcessor INTEGRATION = jwt().jwt(j -> j.subject("svc").claim("azp", "mfi-integration"))
        .authorities(new SimpleGrantedAuthority("ROLE_INTEGRATION"));

    static String account(int i) {
        return owner().queryForObject("""
                SELECT a.account_number FROM lending.loan l JOIN savings.deposit_account a
                    ON a.tenant_id = l.tenant_id AND a.customer_id = l.customer_id
                 WHERE l.tenant_id = ?::uuid AND l.loan_number = ?
                """, String.class, T, "LN-P%07d".formatted(i));
    }

    static String customer(String account) {
        return owner().queryForObject("SELECT customer_ref FROM savings.deposit_account WHERE tenant_id = ?::uuid AND account_number = ?",
                String.class, T, account);
    }

    static Map<String, Object> sms(String dedupeKey) {
        return owner().queryForMap("SELECT * FROM notify.sms_message WHERE tenant_id = ?::uuid AND dedupe_key = ?", T, dedupeKey);
    }

    static int count(String where) {
        return owner().queryForObject("SELECT count(*) FROM notify.sms_message WHERE tenant_id = '" + T + "'::uuid AND " + where,
                Integer.class);
    }

    String cash(String key, String account, String kind, String amount, String status) throws Exception {
        return mvc.perform(post(S + "/teller/transactions").with(TELLER).contentType(MediaType.APPLICATION_JSON)
                .content("{\"idempotencyKey\":\"%s\",\"accountNumber\":\"%s\",\"kind\":\"%s\",\"amount\":\"%s\"}"
                    .formatted(key, account, kind, amount)))
            .andExpect(status().isOk()).andExpect(jsonPath("$.status").value(status)).andReturn().getResponse().getContentAsString();
    }

    String settings(boolean tellerAlerts) {
        return """
            {"enabled":true,"signature":"Test Sacco","senderId":"TESTSACCO","reminderHour":8,"tellerAlerts":%s}
            """.formatted(tellerAlerts);
    }

    /** The sender claims everything due and reports each claimed message as permanently failed or sent. */
    void sendAll(boolean fail) throws Exception {
        String json = mvc.perform(post("/api/v1/notifications/sms/claim").with(INTEGRATION).contentType(MediaType.APPLICATION_JSON)
                .content("{\"limit\":50}")).andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
        List<String> ids = JsonPath.read(json, "$[*].messageId");
        for (String id : ids) {
            String report = fail
                ? "{\"tenantId\":\"" + T + "\",\"code\":\"INVALID\",\"description\":\"handset off\",\"retryable\":false}"
                : "{\"tenantId\":\"" + T + "\",\"providerMessageId\":\"prov-" + id + "\"}";
            mvc.perform(post("/api/v1/notifications/sms/" + id + (fail ? "/failed" : "/sent")).with(INTEGRATION)
                    .contentType(MediaType.APPLICATION_JSON).content(report)).andExpect(status().isOk());
        }
    }

    @Test
    void membersAreToldOfTellerCashAndFailedMessagesCanBeResent() throws Exception {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(SecurityMockMvcConfigurers.springSecurity()).build();
        seed();
        String one = account(1);
        String two = account(2);
        String three = account(3);
        mvc.perform(put("/api/v1/notifications/settings").with(SUP).contentType(MediaType.APPLICATION_JSON)
                .content("{\"enabled\":true,\"signature\":\"Test Sacco\",\"senderId\":\"TESTSACCO\",\"reminderHour\":8}"))
            .andExpect(status().isOk()).andExpect(jsonPath("$.tellerAlerts").value(true));
        mvc.perform(put("/api/v1/customers/" + customer(three) + "/sms-preferences").with(TELLER).contentType(MediaType.APPLICATION_JSON)
                .content("{\"language\":\"en\",\"paymentAlerts\":false,\"reminders\":true}")).andExpect(status().isOk());

        // The till gets 100,000.00 from the vault.
        String session = JsonPath.read(mvc.perform(post(S + "/till-sessions").with(TELLER).contentType(MediaType.APPLICATION_JSON)
                .content("{\"tillCode\":\"P-T1\"}")).andExpect(status().isOk()).andReturn().getResponse().getContentAsString(), "$.sessionId");
        String transfer = JsonPath.read(mvc.perform(post(S + "/till-sessions/" + session + "/transfers").with(TELLER)
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"idempotencyKey\":\"v-1\",\"direction\":\"VAULT_TO_TILL\",\"amount\":\"100000\"}"))
            .andExpect(status().isOk()).andReturn().getResponse().getContentAsString(), "$.transferId");
        mvc.perform(post(S + "/cash-transfers/" + transfer + "/approve").with(MANAGER)).andExpect(status().isOk());

        // A deposit: one SMS in the posting, with the new balance and the reference the teller sees; a replay adds none.
        String d1 = cash("d-1", one, "DEPOSIT", "1500", "POSTED");
        cash("d-1", one, "DEPOSIT", "1500", "POSTED");
        String ref = JsonPath.read(d1, "$.reference");
        Map<String, Object> dep = sms("teller:" + JsonPath.read(d1, "$.txnId"));
        String body = (String) dep.get("body");
        assertTrue(body.startsWith("Test Sacco: Cash deposit of KES 1,500.00 to account *" + one.substring(6)
                + " at Nairobi (load test) on "), body);
        String balance = JsonPath.read(mvc.perform(get(S + "/accounts/" + one).with(TELLER)).andExpect(status().isOk())
            .andReturn().getResponse().getContentAsString(), "$.ledgerBalance");
        String shown = new java.text.DecimalFormat("#,##0.00", java.text.DecimalFormatSymbols.getInstance(java.util.Locale.ENGLISH))
            .format(new java.math.BigDecimal(balance));
        assertTrue(body.endsWith(". Ref " + ref + ". New balance KES " + shown + "."), body + " / " + shown);
        assertTrue(ref.matches("T[0-9A-F]{9}"), ref);
        assertEquals("TRANSACTIONAL", dep.get("category"));
        assertEquals("user:teller-1", dep.get("created_by"));
        assertEquals(1, count("dedupe_key LIKE 'teller:%'"));

        // A member who chose no payment alerts: the deposit is recorded as not sent, the withdrawal is always sent.
        Map<String, Object> d3 = sms("teller:" + JsonPath.read(cash("d-3", three, "DEPOSIT", "100", "POSTED"), "$.txnId"));
        assertEquals("SUPPRESSED", d3.get("status"));
        Map<String, Object> w3 = sms("teller:" + JsonPath.read(cash("w-3", three, "WITHDRAWAL", "300", "POSTED"), "$.txnId"));
        assertEquals("QUEUED", w3.get("status"));
        assertEquals("SECURITY", w3.get("category"));
        assertTrue(((String) w3.get("body")).contains("Cash withdrawal of KES 300.00 from account *" + three.substring(6)),
                (String) w3.get("body"));
        assertTrue(((String) w3.get("body")).endsWith("Not you? Call your branch at once."));

        // A withdrawal waiting for approval sends nothing until it is posted; the SMS is then written by the approver.
        cash("d-2", two, "DEPOSIT", "60000", "POSTED");
        String w2 = cash("w-2", two, "WITHDRAWAL", "55000", "PENDING_APPROVAL");
        String w2id = JsonPath.read(w2, "$.txnId");
        assertEquals(0, count("dedupe_key = 'teller:" + w2id + "'"));
        mvc.perform(post(S + "/teller/transactions/" + w2id + "/approve").with(MANAGER).contentType(MediaType.APPLICATION_JSON)
                .content("{}")).andExpect(status().isOk()).andExpect(jsonPath("$.status").value("POSTED"));
        Map<String, Object> w2sms = sms("teller:" + w2id);
        assertEquals("user:bm-1", w2sms.get("created_by"));
        assertTrue(((String) w2sms.get("body")).contains("KES 55,000.00"));

        // An institution may switch teller alerts off (a supervisor's choice); other SMS carry on.
        mvc.perform(put("/api/v1/notifications/settings").with(SUP).contentType(MediaType.APPLICATION_JSON).content(settings(false)))
            .andExpect(status().isOk()).andExpect(jsonPath("$.tellerAlerts").value(false));
        String quiet = JsonPath.read(cash("d-4", one, "DEPOSIT", "10", "POSTED"), "$.txnId");
        assertEquals(0, count("dedupe_key = 'teller:" + quiet + "'"));
        mvc.perform(put("/api/v1/notifications/settings").with(SUP).contentType(MediaType.APPLICATION_JSON).content(settings(true)))
            .andExpect(status().isOk()).andExpect(jsonPath("$.tellerAlerts").value(true));

        // The provider fails everything queued (handsets off).
        sendAll(true);
        UUID failed = (UUID) w3.get("message_id");
        assertEquals("FAILED", sms((String) w3.get("dedupe_key")).get("status"));

        // Resending: not by a teller, not without a reason; a copy to the same phone with the same text, linked to the original.
        String reason = "{\"reason\":\"Member says the phone is back on\"}";
        mvc.perform(post("/api/v1/notifications/sms/" + failed + "/resend").with(TELLER).contentType(MediaType.APPLICATION_JSON)
                .content(reason)).andExpect(status().isForbidden());
        mvc.perform(post("/api/v1/notifications/sms/" + failed + "/resend").with(MANAGER).contentType(MediaType.APPLICATION_JSON)
                .content("{\"reason\":\"\"}")).andExpect(status().isBadRequest());
        String copy = mvc.perform(post("/api/v1/notifications/sms/" + failed + "/resend").with(MANAGER).contentType(MediaType.APPLICATION_JSON)
                .content(reason)).andExpect(status().isOk()).andExpect(jsonPath("$.status").value("QUEUED"))
            .andExpect(jsonPath("$.resendOf").value(failed.toString())).andExpect(jsonPath("$.createdBy").value("user:bm-1"))
            .andExpect(jsonPath("$.body").value(w3.get("body"))).andReturn().getResponse().getContentAsString();
        String copyId = JsonPath.read(copy, "$.messageId");
        assertEquals(w3.get("msisdn"), owner().queryForObject("SELECT msisdn FROM notify.sms_message WHERE message_id = ?::uuid",
                String.class, copyId));
        assertEquals("FAILED", sms((String) w3.get("dedupe_key")).get("status"), "the original is never changed");
        mvc.perform(post("/api/v1/notifications/sms/" + failed + "/resend").with(MANAGER).contentType(MediaType.APPLICATION_JSON)
                .content(reason)).andExpect(status().isConflict()).andExpect(jsonPath("$.detail").value(containsString("already on its way")));
        mvc.perform(post("/api/v1/notifications/sms/" + copyId + "/resend").with(MANAGER).contentType(MediaType.APPLICATION_JSON)
                .content(reason)).andExpect(status().isConflict()).andExpect(jsonPath("$.detail").value(containsString("resend the original")));
        mvc.perform(get("/api/v1/customers/" + customer(three) + "/sms").with(TELLER)).andExpect(status().isOk())
            .andExpect(jsonPath("$.messages[?(@.messageId == '" + failed + "')].resends").value(hasItem(1)));

        // The copy fails too, so it may be resent again; once a copy is sent, no more.
        sendAll(true);
        mvc.perform(post("/api/v1/notifications/sms/" + failed + "/resend").with(OPS).contentType(MediaType.APPLICATION_JSON)
                .content(reason)).andExpect(status().isOk());
        sendAll(false);
        mvc.perform(post("/api/v1/notifications/sms/" + failed + "/resend").with(OPS).contentType(MediaType.APPLICATION_JSON)
                .content(reason)).andExpect(status().isConflict()).andExpect(jsonPath("$.detail").value(containsString("already been sent")));

        // After an outage: several at once, each checked on its own; old failures are no longer timely.
        UUID dep2 = (UUID) w2sms.get("message_id");
        UUID old = (UUID) dep.get("message_id");
        owner().execute("SET session_replication_role = replica; UPDATE notify.sms_message SET failed_at = now() - interval '4 days' "
                + "WHERE message_id = '" + old + "'");
        String bulk = mvc.perform(post("/api/v1/notifications/sms/resend").with(OPS).contentType(MediaType.APPLICATION_JSON)
                .content("{\"messageIds\":[\"%s\",\"%s\",\"%s\"],\"reason\":\"Provider outage on 28 Nov\"}"
                    .formatted(dep2, old, copyId)))
            .andExpect(status().isOk()).andExpect(jsonPath("$.resent").value(1)).andExpect(jsonPath("$.refused").value(2))
            .andReturn().getResponse().getContentAsString();
        assertTrue(bulk.contains("more than 3 days ago"), bulk);
        mvc.perform(post("/api/v1/notifications/sms/resend").with(MANAGER).contentType(MediaType.APPLICATION_JSON)
                .content("{\"messageIds\":[\"%s\"],\"reason\":\"Outage\"}".formatted(dep2))).andExpect(status().isForbidden());
        assertEquals(3, count("resend_of IS NOT NULL"));
    }
}
