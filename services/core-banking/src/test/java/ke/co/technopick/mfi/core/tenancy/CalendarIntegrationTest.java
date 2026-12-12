package ke.co.technopick.mfi.core.tenancy;

import static org.junit.jupiter.api.Assertions.assertEquals;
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
 * The institution's calendar of closed days (increment 58, ADR-0058) on the small TEST-ONLY book.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest
class CalendarIntegrationTest {

    static final String T = "00000000-0000-0000-0000-0000000000c3";
    static final String C = "/api/v1/calendar";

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
    static final JwtRequestPostProcessor OPS = as("ops-1", "OPERATIONS");

    void seed() throws Exception {
        String sql = new String(CalendarIntegrationTest.class.getResourceAsStream("/perf/perf-seed-TEST-ONLY.sql").readAllBytes(),
                StandardCharsets.UTF_8).replace("{T}", T).replace("{NS}", "10").replace("{NL}", "10");
        Path file = Files.createTempFile("calendar-seed", ".sql");
        Files.writeString(file, sql);
        PG.copyFileToContainer(MountableFile.forHostPath(file), "/tmp/seed.sql");
        var r = PG.execInContainer("psql", "-v", "ON_ERROR_STOP=1", "-q", "-U", PG.getUsername(), "-d", PG.getDatabaseName(),
                "-f", "/tmp/seed.sql");
        assertEquals(0, r.getExitCode(), r.getStderr());
    }

    static Integer dpd(String loan, String asOf) {
        return owner().queryForObject("SELECT days_past_due FROM lending.arrears_snapshot WHERE loan_id = ?::uuid AND as_of = ?::date",
                Integer.class, loan, asOf);
    }

    /**
     * A loan disbursed on 1 Nov falls due on Tuesday 1 Dec, made a holiday here: it may be paid on Wednesday 2 Dec, so it
     * is not in arrears that day and the flat penalty (3 grace days) comes on 6 Dec, not 5 Dec.
     */
    @Test
    void anInstallmentDueOnAHolidayMayBePaidTheNextOpenDay() throws Exception {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(SecurityMockMvcConfigurers.springSecurity()).build();
        seed();
        String loan = owner().queryForObject("SELECT l.loan_id::text FROM lending.loan l JOIN lending.schedule_installment s "
                + "ON s.tenant_id = l.tenant_id AND s.loan_id = l.loan_id WHERE l.tenant_id = ?::uuid AND l.status = 'ACTIVE' "
                + "AND s.installment_no = 1 AND s.due_date = date '2026-12-01' ORDER BY l.loan_number LIMIT 1", String.class, T);
        String inArrears = owner().queryForObject("SELECT l.loan_id::text FROM lending.loan l JOIN lending.schedule_installment s "
                + "ON s.tenant_id = l.tenant_id AND s.loan_id = l.loan_id WHERE l.tenant_id = ?::uuid AND l.status = 'ACTIVE' "
                + "AND s.installment_no = 1 AND s.due_date = date '2026-10-01' ORDER BY l.loan_number LIMIT 1", String.class, T);
        Integer arrearsBefore = null;

        // Who may change the calendar, and which dates.
        mvc.perform(get(C).with(TELLER)).andExpect(status().isOk()).andExpect(jsonPath("$.businessDate").value("2026-11-28"))
            .andExpect(jsonPath("$.holidays.length()").value(0)).andExpect(jsonPath("$.nextBusinessDay").value("2026-11-29"));
        String body = "{\"date\":\"2026-12-01\",\"name\":\"Public holiday (TEST)\"}";
        mvc.perform(post(C + "/holidays").with(TELLER).contentType(MediaType.APPLICATION_JSON).content(body)).andExpect(status().isForbidden());
        mvc.perform(post(C + "/holidays").with(OPS).contentType(MediaType.APPLICATION_JSON)
                .content("{\"date\":\"2026-11-28\",\"name\":\"Today\"}")).andExpect(status().isBadRequest());
        String added = mvc.perform(post(C + "/holidays").with(OPS).contentType(MediaType.APPLICATION_JSON).content(body))
            .andExpect(status().isOk()).andExpect(jsonPath("$.addedBy").value("user:ops-1"))
            .andReturn().getResponse().getContentAsString();
        mvc.perform(post(C + "/holidays").with(SUP).contentType(MediaType.APPLICATION_JSON).content(body)).andExpect(status().isConflict());
        String christmas = JsonPath.read(mvc.perform(post(C + "/holidays").with(SUP).contentType(MediaType.APPLICATION_JSON)
                .content("{\"date\":\"2026-12-25\",\"name\":\"Christmas Day (TEST)\"}")).andExpect(status().isOk())
                .andReturn().getResponse().getContentAsString(), "$.holidayId");
        mvc.perform(post(C + "/holidays/" + christmas + "/remove").with(OPS).contentType(MediaType.APPLICATION_JSON).content("{}"))
            .andExpect(status().isBadRequest());
        mvc.perform(post(C + "/holidays/" + christmas + "/remove").with(OPS).contentType(MediaType.APPLICATION_JSON)
                .content("{\"reason\":\"Entered twice by mistake\"}")).andExpect(status().isOk())
            .andExpect(jsonPath("$.removedBy").value("user:ops-1"));
        mvc.perform(put(C + "/settings").with(OPS).contentType(MediaType.APPLICATION_JSON)
                .content("{\"saturdayClosed\":false,\"sundayClosed\":true}")).andExpect(status().isForbidden());
        mvc.perform(put(C + "/settings").with(SUP).contentType(MediaType.APPLICATION_JSON)
                .content("{\"saturdayClosed\":false,\"sundayClosed\":true}")).andExpect(status().isOk())
            .andExpect(jsonPath("$.sundayClosed").value(true)).andExpect(jsonPath("$.nextBusinessDay").value("2026-11-30"));
        mvc.perform(put(C + "/settings").with(SUP).contentType(MediaType.APPLICATION_JSON)
                .content("{\"saturdayClosed\":false,\"sundayClosed\":false}")).andExpect(status().isOk());
        assertEquals("2026-12-01", JsonPath.read(added, "$.date"));

        // Close 28 Nov to 5 Dec.
        for (int i = 0; i < 8; i++) {
            mvc.perform(post("/api/v1/end-of-day/run").with(OPS)).andExpect(status().isOk());
            if (i == 0) {
                arrearsBefore = dpd(inArrears, "2026-11-28");
            }
        }
        assertEquals(0, dpd(loan, "2026-12-01"));
        assertEquals(0, dpd(loan, "2026-12-02"), "1 Dec was a holiday: paying on the 2nd is on time");
        assertEquals(1, dpd(loan, "2026-12-03"));
        assertEquals(3, dpd(loan, "2026-12-05"));
        assertEquals(0, owner().queryForObject("SELECT count(*) FROM lending.penalty_charge WHERE loan_id = ?::uuid AND installment_no = 1",
                Integer.class, loan), "no penalty yet: the 3 grace days run from the 2nd");
        assertEquals(arrearsBefore + 7, dpd(inArrears, "2026-12-05"), "a loan already in arrears counts on as before");
        mvc.perform(post("/api/v1/end-of-day/run").with(OPS)).andExpect(status().isOk());
        assertEquals("2026-12-06", owner().queryForObject("SELECT business_date::text FROM lending.penalty_charge WHERE loan_id = ?::uuid "
                + "AND installment_no = 1", String.class, loan));

        // A holiday already reached cannot be removed.
        mvc.perform(post(C + "/holidays/" + JsonPath.read(added, "$.holidayId") + "/remove").with(OPS)
                .contentType(MediaType.APPLICATION_JSON).content("{\"reason\":\"Too late now\"}")).andExpect(status().isConflict());
    }
}
