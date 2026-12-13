package ke.co.technopick.mfi.integration.simswap;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.time.OffsetDateTime;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;
import org.testcontainers.postgresql.PostgreSQLContainer;

/**
 * SIM-swap checks through the integration runtime (ADR-0080) with a TEST-ONLY stub of core banking and
 * the TEST-ONLY simulator as the provider: claim, ask, report each answer or failure.
 */
@Tag("integration")
@Testcontainers
@SpringBootTest(properties = {
    "mfi.outbox.enabled=false",
    "mfi.daraja.processor-enabled=false",
    "mfi.daraja.stk-consumer-enabled=false",
    "mfi.daraja.b2c-consumer-enabled=false",
    "mfi.daraja.reconciler-enabled=false",
    "mfi.sms.enabled=false",
    "mfi.sim-swap.enabled=false",
    "mfi.sim-swap.provider=simulator",
    "mfi.core.client-id=mfi-integration",
    "mfi.core.client-secret=test-only"
})
class SimSwapCheckerIntegrationTest {

    static final String T = "00000000-0000-0000-0000-0000000000a1";

    @Container
    static final PostgreSQLContainer PG = new PostgreSQLContainer("postgres:17").withInitScript("db/test-init.sql");

    static HttpServer stubs;
    static final List<String> coreCalls = new CopyOnWriteArrayList<>();

    static {
        try {
            stubs = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        } catch (IOException e) {
            throw new IllegalStateException(e);
        }
        stubs.createContext("/token", ex -> reply(ex, 200, "{\"access_token\":\"stub-token\",\"token_type\":\"Bearer\",\"expires_in\":300}"));
        stubs.createContext("/api/v1/integration/sim-swap-checks/", ex -> {
            String path = ex.getRequestURI().getPath();
            coreCalls.add(path + " " + new String(ex.getRequestBody().readAllBytes(), StandardCharsets.UTF_8));
            if (path.endsWith("/due")) {
                reply(ex, 200, """
                    [{"tenantId":"%s","checkId":"c1000000-0000-0000-0000-000000000001","msisdn":"254700000099"},
                     {"tenantId":"%s","checkId":"c1000000-0000-0000-0000-000000000002","msisdn":"254700000012"},
                     {"tenantId":"%s","checkId":"c1000000-0000-0000-0000-000000000003","msisdn":"254700000098"}]
                    """.formatted(T, T, T));
            } else {
                reply(ex, 200, "{\"status\":\"OK\"}");
            }
        });
        stubs.start();
    }

    static void reply(HttpExchange ex, int status, String json) throws IOException {
        byte[] bytes = json.getBytes(StandardCharsets.UTF_8);
        ex.getResponseHeaders().add("Content-Type", "application/json");
        ex.sendResponseHeaders(status, bytes.length);
        ex.getResponseBody().write(bytes);
        ex.close();
    }

    @AfterAll
    static void stop() {
        stubs.stop(0);
    }

    @DynamicPropertySource
    static void props(DynamicPropertyRegistry r) {
        r.add("spring.datasource.url", PG::getJdbcUrl);
        r.add("spring.datasource.username", PG::getUsername);
        r.add("spring.datasource.password", PG::getPassword);
        String url = "http://127.0.0.1:" + stubs.getAddress().getPort();
        r.add("mfi.core.base-url", () -> url);
        r.add("mfi.core.token-uri", () -> url + "/token");
    }

    @Autowired
    SimSwapChecker checker;

    @Test
    void answersEachCheckOrReportsTheFailure() {
        assertEquals(2, checker.run());
        assertTrue(coreCalls.getFirst().startsWith("/api/v1/integration/sim-swap-checks/due ") && coreCalls.getFirst().contains("\"limit\":20"),
                coreCalls.toString());
        String recent = coreCalls.stream().filter(c -> c.contains("000000000001/result ")).findFirst().orElseThrow();
        assertTrue(recent.contains("\"provider\":\"TEST-ONLY simulator\"") && recent.contains("\"tenantId\":\"" + T + "\""), recent);
        String last = recent.replaceAll(".*\"lastSwapAt\":\"([^\"]+)\".*", "$1");
        OffsetDateTime swapped = OffsetDateTime.parse(last);
        assertTrue(swapped.isAfter(OffsetDateTime.now().minusDays(3)) && swapped.isBefore(OffsetDateTime.now().minusDays(1)), last);
        assertTrue(coreCalls.stream().anyMatch(c -> c.contains("000000000002/result ") && c.contains("\"lastSwapAt\":null")),
                coreCalls.toString());
        assertTrue(coreCalls.stream().anyMatch(c -> c.contains("000000000003/failure ") && c.contains("provider unavailable")),
                coreCalls.toString());
        assertEquals(4, coreCalls.size());
    }
}
