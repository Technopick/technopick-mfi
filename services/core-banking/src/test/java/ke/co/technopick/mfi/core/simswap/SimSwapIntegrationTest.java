package ke.co.technopick.mfi.core.simswap;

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
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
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
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;
import org.springframework.test.web.servlet.setup.MockMvcBuilders;
import org.springframework.web.context.WebApplicationContext;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;
import org.testcontainers.postgresql.PostgreSQLContainer;
import org.testcontainers.utility.MountableFile;

/**
 * SIM-swap checks before M-Pesa loan payouts and PIN setups (increment 80, ADR-0080), on the TEST-ONLY
 * seed plus B2C short code 600000 and three approved loans. The provider's answers are TEST-ONLY dates
 * posted the way the integration runtime posts them.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest
class SimSwapIntegrationTest {

    static final String T = "00000000-0000-0000-0000-0000000000c3";
    static final String B = "/api/v1/payments/mpesa/b2c/disbursements";
    static final String S = "/api/v1/sim-swap";
    static final String G = "/api/v1/integration/sim-swap-checks";
    static final String TENANT = "{\"tenantId\":\"" + T + "\"}";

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

    static final JwtRequestPostProcessor OFFICER = as("officer-1", "LOAN_OFFICER");
    static final JwtRequestPostProcessor MANAGER = as("manager-1", "BRANCH_MANAGER");
    static final JwtRequestPostProcessor SUP = as("sup-1", "SUPERVISOR");
    static final JwtRequestPostProcessor OPS = as("ops-1", "OPERATIONS");
    static final JwtRequestPostProcessor TELLER = as("teller-2", "TELLER");
    static final JwtRequestPostProcessor SWITCH = jwt().jwt(j -> j.subject("svc").claim("azp", "mfi-integration"))
        .authorities(new SimpleGrantedAuthority("ROLE_INTEGRATION"));

    void seed() throws Exception {
        String sql = new String(SimSwapIntegrationTest.class.getResourceAsStream("/perf/perf-seed-TEST-ONLY.sql").readAllBytes(),
                StandardCharsets.UTF_8).replace("{T}", T).replace("{NS}", "10").replace("{NL}", "10");
        Path file = Files.createTempFile("simswap-seed", ".sql");
        Files.writeString(file, sql);
        PG.copyFileToContainer(MountableFile.forHostPath(file), "/tmp/seed.sql");
        var r = PG.execInContainer("psql", "-v", "ON_ERROR_STOP=1", "-q", "-U", PG.getUsername(), "-d", PG.getDatabaseName(),
                "-f", "/tmp/seed.sql");
        assertEquals(0, r.getExitCode(), r.getStderr());
        JdbcTemplate db = owner();
        db.update("INSERT INTO payments.mpesa_b2c_account (tenant_id, short_code, branch_code, gl_clearing) "
                + "VALUES (?::uuid, '600000', 'NBO01', '1110-MPESA-B2C-CLEARING')", T);
        for (int i = 1; i <= 3; i++) {
            db.update("""
                    INSERT INTO lending.loan (tenant_id, loan_id, loan_number, customer_ref, product_version_id, branch_code,
                        currency, principal, term_months, created_by, approved_by)
                    VALUES (?::uuid, ?::uuid, ?, 'TEST-ONLY', 'cccccccc-0000-0000-0000-0000000000f1', 'NBO01', 'KES', 20000, 12,
                            'test:officer', 'test:manager')
                    """, T, "5a500000-0000-0000-0000-00000000000" + i, "LN-SIM-000" + i);
            db.update("""
                    INSERT INTO lending.schedule_installment (tenant_id, loan_id, schedule_version, installment_no, due_date,
                        principal, interest) VALUES (?::uuid, ?::uuid, 1, 1, '2026-12-28', 20000, 600)
                    """, T, "5a500000-0000-0000-0000-00000000000" + i);
        }
    }

    ResultActions call(MockHttpServletRequestBuilder b, JwtRequestPostProcessor who, String body) throws Exception {
        b = b.with(who);
        if (body != null) {
            b = b.contentType(MediaType.APPLICATION_JSON).content(body);
        }
        return mvc.perform(b);
    }

    static String body(ResultActions r) throws Exception {
        return r.andReturn().getResponse().getContentAsString();
    }

    /** Requested by an officer and approved by a manager; with checks on, it waits for its check. */
    String approved(int n) throws Exception {
        String id = JsonPath.read(body(call(post(B), OFFICER,
                "{\"idempotencyKey\":\"sim-" + n + "\",\"loanNumber\":\"LN-SIM-000" + n + "\",\"phoneNumber\":\"0712345678\"}")
                .andExpect(status().isOk())), "$.disbursementId");
        call(post(B + "/" + id + "/approve"), MANAGER, null).andExpect(status().isOk());
        return id;
    }

    /** The one check the integration runtime is offered now. */
    String due() throws Exception {
        String json = body(call(post(G + "/due"), SWITCH, "{\"limit\":10}").andExpect(status().isOk())
            .andExpect(jsonPath("$.length()").value(1)));
        return JsonPath.read(json, "$[0].checkId");
    }

    static String answer(Integer daysAgo) {
        String last = daysAgo == null ? "null"
                : "\"" + OffsetDateTime.now(ZoneOffset.ofHours(3)).minusDays(daysAgo).withNano(0) + "\"";
        return "{\"tenantId\":\"" + T + "\",\"lastSwapAt\":" + last + ",\"provider\":\"TEST-ONLY simulator\"}";
    }

    static long events(String type, String aggregateId) {
        return owner().queryForObject("SELECT count(*) FROM messaging.outbox_event WHERE event_type = ? AND aggregate_id = ?",
                Long.class, type, aggregateId);
    }

    String ussd(String session, String phone, String text) throws Exception {
        String req = """
            {"tenantId":"%s","sessionId":"%s","serviceCode":"*483*1#","phoneNumber":"%s","text":"%s"}
            """.formatted(T, session, phone, text);
        String json = body(call(post("/api/v1/channels/ussd/sessions"), SWITCH, req).andExpect(status().isOk()));
        String response = JsonPath.read(json, "$.response");
        assertTrue(response.length() <= 182, "screen too long: " + response.length());
        return response;
    }

    static void starts(String expected, String actual) {
        assertTrue(actual.startsWith(expected), () -> "expected «" + expected + "» but was «" + actual + "»");
    }

    @Test
    void heldPayoutsAndPinSetupsWaitForAPersonAndBlockedOnesNeverHappen() throws Exception {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(SecurityMockMvcConfigurers.springSecurity()).build();
        seed();

        // 1. Off by default (7 days); only a supervisor switches checks on.
        call(get(S + "/settings"), MANAGER, null).andExpect(status().isOk())
            .andExpect(jsonPath("$.enabled").value(false)).andExpect(jsonPath("$.holdDays").value(7))
            .andExpect(jsonPath("$.defaults").value(true));
        call(get(S + "/settings"), TELLER, null).andExpect(status().isForbidden());
        call(put(S + "/settings"), MANAGER, "{\"enabled\":true,\"holdDays\":7}").andExpect(status().isForbidden());
        call(put(S + "/settings"), SUP, "{\"enabled\":true,\"holdDays\":0}").andExpect(status().isBadRequest());
        call(put(S + "/settings"), SUP, "{\"enabled\":true,\"holdDays\":7}").andExpect(status().isOk())
            .andExpect(jsonPath("$.enabled").value(true)).andExpect(jsonPath("$.setBy").value("user:sup-1"));

        // 2. A payout waits for its check; an old SIM change clears it and only then is it handed on.
        String d1 = approved(1);
        assertEquals(0, events("MpesaDisbursementApproved", d1));
        call(post(B + "/" + d1 + "/dispatch"), SWITCH, TENANT).andExpect(status().isUnprocessableContent())
            .andExpect(jsonPath("$.code").value("SIM_SWAP_HOLD"));
        call(post(G + "/due"), OPS, "{\"limit\":10}").andExpect(status().isForbidden());
        String json = body(call(post(G + "/due"), SWITCH, "{\"limit\":10}").andExpect(status().isOk())
            .andExpect(jsonPath("$.length()").value(1)).andExpect(jsonPath("$[0].msisdn").value("254712345678"))
            .andExpect(jsonPath("$[0].tenantId").value(T)));
        String c1 = JsonPath.read(json, "$[0].checkId");
        call(post(G + "/due"), SWITCH, "{\"limit\":10}").andExpect(jsonPath("$.length()").value(0));
        call(post(G + "/" + c1 + "/result"), SWITCH, answer(30)).andExpect(status().isOk())
            .andExpect(jsonPath("$.status").value("CLEAR")).andExpect(jsonPath("$.phone").value("2547*****678"));
        assertEquals(1, events("MpesaDisbursementApproved", d1));
        assertEquals(null, owner().queryForObject("SELECT msisdn FROM member.sim_swap_check WHERE check_id = ?::uuid",
                String.class, c1));
        call(post(G + "/" + c1 + "/result"), SWITCH, answer(1)).andExpect(status().isConflict());
        call(post(B + "/" + d1 + "/dispatch"), SWITCH, TENANT).andExpect(status().isOk())
            .andExpect(jsonPath("$.msisdn").value("254712345678"));

        // 3. A SIM changed two days ago holds the payout until a third person releases it.
        String d2 = approved(2);
        String c2 = due();
        call(post(G + "/" + c2 + "/result"), SWITCH, answer(2)).andExpect(status().isOk())
            .andExpect(jsonPath("$.status").value("HELD")).andExpect(jsonPath("$.holdReason").value("RECENT_SWAP"));
        call(get(S + "/settings"), OPS, null).andExpect(jsonPath("$.held").value(1));
        call(get(S + "/checks"), OPS, null).andExpect(status().isOk()).andExpect(jsonPath("$.length()").value(1))
            .andExpect(jsonPath("$[0].reference").value("LN-SIM-0002")).andExpect(jsonPath("$[0].purpose").value("B2C_PAYOUT"));
        call(get(S + "/checks?all=true"), OPS, null).andExpect(jsonPath("$.length()").value(2));
        String reason = "{\"reason\":\"Borrower came in with ID; new SIM bought after the old phone was stolen\"}";
        call(post(S + "/checks/" + c2 + "/release"), MANAGER, reason).andExpect(status().isForbidden());
        call(post(S + "/checks/" + c2 + "/release"), OPS, "{\"reason\":\"ok\"}").andExpect(status().isBadRequest());
        call(post(S + "/checks/" + c2 + "/release"), OPS, reason).andExpect(status().isOk())
            .andExpect(jsonPath("$.status").value("RELEASED")).andExpect(jsonPath("$.decidedBy").value("user:ops-1"));
        assertEquals(1, events("MpesaDisbursementApproved", d2));
        call(post(S + "/checks/" + c2 + "/block"), SUP, reason).andExpect(status().isConflict());
        call(post(B + "/" + d2 + "/dispatch"), SWITCH, TENANT).andExpect(status().isOk());

        // 4. A provider that keeps failing holds the payout; a block fails it with no money sent.
        String d3 = approved(3);
        String c3 = due();
        String fail = "{\"tenantId\":\"" + T + "\",\"description\":\"TEST-ONLY provider timeout\"}";
        call(post(G + "/" + c3 + "/failure"), SWITCH, fail).andExpect(jsonPath("$.status").value("PENDING"))
            .andExpect(jsonPath("$.attempts").value(1));
        call(post(G + "/" + c3 + "/failure"), SWITCH, fail).andExpect(jsonPath("$.attempts").value(2));
        call(post(G + "/" + c3 + "/failure"), SWITCH, fail).andExpect(jsonPath("$.status").value("HELD"))
            .andExpect(jsonPath("$.holdReason").value("CHECK_FAILED")).andExpect(jsonPath("$.attempts").value(3));
        call(post(G + "/" + c3 + "/failure"), SWITCH, fail).andExpect(status().isConflict());
        call(post(S + "/checks/" + c3 + "/block"), SUP, "{\"reason\":\"Borrower says they never changed their SIM\"}")
            .andExpect(status().isOk()).andExpect(jsonPath("$.status").value("BLOCKED"));
        call(get(B + "/" + d3), OFFICER, null).andExpect(jsonPath("$.status").value("FAILED"))
            .andExpect(jsonPath("$.resultCode").value("SIM_SWAP"));
        assertEquals(0, events("MpesaDisbursementApproved", d3));
        assertEquals(1, events("MpesaDisbursementFailed", d3));
        assertEquals("APPROVED", owner().queryForObject("SELECT status FROM lending.loan WHERE loan_number = 'LN-SIM-0003'",
                String.class));

        // 5. A PIN setup: the member is told to wait, then that it is on hold, and can choose a PIN once released.
        String cn = owner().queryForObject("SELECT customer_number FROM customer.customer WHERE tenant_id = ?::uuid "
                + "AND msisdn = '254700000001'", String.class, T);
        String setup = JsonPath.read(body(call(post("/api/v1/customers/" + cn + "/member-pin/setups"), TELLER,
                "{\"idempotencyKey\":\"sim-pin-1\",\"reason\":\"Member enrolled at the counter, ID seen\"}")
                .andExpect(status().isOk())), "$.setupId");
        call(post("/api/v1/member-pin-setups/" + setup + "/approve"), SUP, "{}").andExpect(status().isOk());
        String phone = "0700000001";
        starts("END We are still checking your phone line.", ussd("p1", phone, ""));
        String c4 = due();
        call(post(G + "/" + c4 + "/result"), SWITCH, answer(1)).andExpect(jsonPath("$.status").value("HELD"));
        starts("END Your SIM card was changed recently", ussd("p2", phone, ""));
        String pinReason = "{\"reason\":\"Member present with ID and the receipt for the new SIM\"}";
        call(post(S + "/checks/" + c4 + "/release"), SUP, pinReason).andExpect(status().isForbidden());
        call(post(S + "/checks/" + c4 + "/release"), MANAGER, pinReason).andExpect(status().isOk());
        starts("CON Welcome to mobile banking.", ussd("p3", phone, ""));
        starts("END Your PIN is set.", ussd("p4", phone, "20000001*4826*4826"));
        assertEquals(2L, owner().queryForObject("SELECT count(*) FROM member.ussd_event WHERE event IN "
                + "('SIM_SWAP_PENDING', 'SIM_SWAP_HELD')", Long.class));

        // 6. USSD logins (ADR-0086): off unless switched on; then a login waits for a clear or released check, and a
        //    blocked one locks the PIN until a new approved setup.
        starts("CON Welcome", ussd("l0", phone, ""));
        starts("CON ", ussd("l0", phone, "4826"));
        call(put(S + "/settings"), SUP, "{\"enabled\":true,\"holdDays\":7,\"checkLogins\":true,\"loginValidHours\":0}")
            .andExpect(status().isBadRequest());
        call(put(S + "/settings"), SUP, "{\"enabled\":true,\"holdDays\":7,\"checkLogins\":true}").andExpect(status().isOk())
            .andExpect(jsonPath("$.checkLogins").value(true)).andExpect(jsonPath("$.loginValidHours").value(24));
        starts("CON Welcome", ussd("l1", phone, ""));
        String c5 = due();
        starts("END We are still checking your phone line.", ussd("l1", phone, "4826"));
        call(post(G + "/" + c5 + "/result"), SWITCH, answer(2)).andExpect(jsonPath("$.status").value("HELD"));
        call(get(S + "/checks"), OPS, null).andExpect(jsonPath("$[0].purpose").value("USSD_LOGIN"))
            .andExpect(jsonPath("$[0].reference").value(cn));
        starts("CON Welcome", ussd("l2", phone, ""));
        starts("END Your SIM card was changed recently, so for your safety mobile banking is on hold.", ussd("l2", phone, "4826"));
        call(post(S + "/checks/" + c5 + "/block"), OPS, "{\"reason\":\"Member says they never changed their SIM card\"}")
            .andExpect(status().isOk()).andExpect(jsonPath("$.status").value("BLOCKED"));
        starts("END Your PIN is locked", ussd("l3", phone, ""));
        // A new approved setup (with its own clear check) opens it again; the next login gets a fresh check.
        String setup2 = JsonPath.read(body(call(post("/api/v1/customers/" + cn + "/member-pin/setups"), TELLER,
                "{\"idempotencyKey\":\"sim-pin-2\",\"reason\":\"Member came in after the SIM-swap block, ID seen\"}")
                .andExpect(status().isOk())), "$.setupId");
        call(post("/api/v1/member-pin-setups/" + setup2 + "/approve"), SUP, "{}").andExpect(status().isOk());
        call(post(G + "/" + due() + "/result"), SWITCH, answer(30)).andExpect(jsonPath("$.status").value("CLEAR"));
        starts("END Your PIN is set.", ussd("l4", phone, "20000001*5937*5937"));
        starts("CON Welcome", ussd("l5", phone, ""));
        call(post(G + "/" + due() + "/result"), SWITCH, answer(30)).andExpect(jsonPath("$.status").value("CLEAR"));
        starts("CON ", ussd("l5", phone, "5937"));
        starts("CON Welcome", ussd("l6", phone, ""));
        call(post(G + "/due"), SWITCH, "{\"limit\":10}").andExpect(jsonPath("$.length()").value(0));
        starts("CON ", ussd("l6", phone, "5937"));
        assertEquals(2L, owner().queryForObject("SELECT count(*) FROM member.ussd_event WHERE detail = 'login'", Long.class));

        // 7. Nothing is left open; the monitoring snapshot agrees.
        call(get(S + "/checks"), OPS, null).andExpect(jsonPath("$.length()").value(0));
        assertEquals(0, owner().queryForObject("SELECT value FROM ops.health_snapshot() WHERE tenant_code = "
                + "(SELECT code FROM tenancy.tenant WHERE tenant_id = ?::uuid) AND metric = 'sim_swap_holds'", Integer.class, T));
    }
}
