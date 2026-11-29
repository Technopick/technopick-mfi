package ke.co.technopick.mfi.core.ops.application;

import java.util.List;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.SmartInitializingSingleton;
import org.springframework.core.env.Environment;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Component;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * Runs {@link ProductionChecks} once all beans exist (migrations done) and before the web server
 * accepts requests; any problem stops the service with every reason listed (ADR-0046).
 */
@Component
public class ProductionSafetyCheck implements SmartInitializingSingleton {

    private static final Logger log = LoggerFactory.getLogger(ProductionSafetyCheck.class);

    private final Environment env;
    private final JdbcClient jdbc;
    private final TransactionTemplate tx;

    public ProductionSafetyCheck(Environment env, JdbcClient jdbc, PlatformTransactionManager transactions) {
        this.env = env;
        this.jdbc = jdbc;
        this.tx = new TransactionTemplate(transactions);
        this.tx.setReadOnly(true);
    }

    @Override
    public void afterSingletonsInstantiated() {
        String environment = env.getProperty("mfi.environment", "production");
        ProductionChecks.Settings settings = new ProductionChecks.Settings(environment,
                env.getProperty("spring.datasource.url"), env.getProperty("spring.datasource.username"),
                env.getProperty("spring.datasource.password"),
                env.getProperty("spring.security.oauth2.resourceserver.jwt.issuer-uri"),
                env.getProperty("mfi.jobs.enabled", Boolean.class, true),
                env.getProperty("springdoc.api-docs.enabled", Boolean.class, false));
        ProductionChecks.DatabaseFacts facts = ProductionChecks.ENVIRONMENTS.contains(environment)
                && ProductionChecks.enforced(environment) ? databaseFacts()
                : new ProductionChecks.DatabaseFacts("", false, false, false, List.of());
        List<String> problems = ProductionChecks.problems(settings, facts);
        if (!problems.isEmpty()) {
            problems.forEach(p -> log.error("STARTUP_REFUSED: {}", p));
            throw new IllegalStateException("core banking refuses to start in environment '" + environment + "': "
                    + String.join("; ", problems));
        }
        log.info("Startup checks for environment '{}' passed", environment);
    }

    private ProductionChecks.DatabaseFacts databaseFacts() {
        return tx.execute(s -> {
            record Role(String name, boolean superuser, boolean bypass, boolean owns) { }
            Role r = jdbc.sql("""
                    SELECT current_user, r.rolsuper, r.rolbypassrls,
                           EXISTS (SELECT 1 FROM pg_namespace n WHERE n.nspname IN ('ledger', 'tenancy', 'audit')
                                     AND n.nspowner = r.oid)
                      FROM pg_roles r WHERE r.rolname = current_user
                    """).query((rs, n) -> new Role(rs.getString(1), rs.getBoolean(2), rs.getBoolean(3), rs.getBoolean(4))).single();
            List<String> tests = jdbc.sql("SELECT DISTINCT tenant_code FROM ops.health_snapshot() WHERE tenant_code LIKE 'TEST%' ORDER BY 1")
                .query(String.class).list();
            return new ProductionChecks.DatabaseFacts(r.name(), r.superuser(), r.bypass(), r.owns(), tests);
        });
    }
}
