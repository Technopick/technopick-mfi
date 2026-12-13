package ke.co.technopick.mfi.integration.startup;

import java.util.ArrayList;
import java.util.List;
import java.util.stream.Stream;
import ke.co.technopick.mfi.integration.core.CoreProperties;
import ke.co.technopick.mfi.integration.daraja.DarajaProperties;
import ke.co.technopick.mfi.integration.simswap.SimSwapProperties;
import ke.co.technopick.mfi.integration.sms.SmsProperties;
import ke.co.technopick.mfi.integration.ussd.UssdProperties;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.SmartInitializingSingleton;
import org.springframework.core.env.Environment;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Component;

/** Runs {@link ProductionChecks} before the runtime starts its routes and web server (ADR-0046). */
@Component
public class ProductionSafetyCheck implements SmartInitializingSingleton {

    private static final Logger log = LoggerFactory.getLogger(ProductionSafetyCheck.class);

    private final Environment env;
    private final JdbcClient jdbc;
    private final CoreProperties core;
    private final DarajaProperties daraja;
    private final UssdProperties ussd;
    private final SmsProperties sms;
    private final SimSwapProperties simSwap;

    public ProductionSafetyCheck(Environment env, JdbcClient jdbc, CoreProperties core, DarajaProperties daraja, UssdProperties ussd,
                                 SmsProperties sms, SimSwapProperties simSwap) {
        this.env = env;
        this.jdbc = jdbc;
        this.core = core;
        this.daraja = daraja;
        this.ussd = ussd;
        this.sms = sms;
        this.simSwap = simSwap;
    }

    @Override
    public void afterSingletonsInstantiated() {
        String environment = env.getProperty("mfi.environment", "production");
        boolean sending = daraja.stkConsumerEnabled() || daraja.b2cConsumerEnabled()
                || env.getProperty("mfi.daraja.reconciler-enabled", Boolean.class, true)
                || env.getProperty("mfi.daraja.b2c-queries-enabled", Boolean.class, true);
        ProductionChecks.Settings s = new ProductionChecks.Settings(environment,
                env.getProperty("spring.datasource.url"), env.getProperty("spring.datasource.password"),
                env.getProperty("spring.rabbitmq.host"), env.getProperty("spring.rabbitmq.password"),
                env.getProperty("spring.rabbitmq.ssl.enabled", Boolean.class, false),
                core.baseUrl(), core.tokenUri(), core.clientSecret(),
                daraja.baseUrl(), daraja.callbackBaseUrl(), daraja.allowInsecureTestEndpoint(), sending,
                Stream.concat(daraja.paybills().stream().map(DarajaProperties.Paybill::token),
                        daraja.b2cAccounts().stream().map(DarajaProperties.B2cAccount::token)).toList(),
                daraja.allowedCidrs(),
                ussd.services().stream().map(UssdProperties.Service::token).toList(), ussd.allowedCidrs(),
                sms.enabled(), sms.providerUrl(), sms.apiKey(), sms.callbackBaseUrl(), sms.deliveryToken(), sms.allowedCidrs());
        ProductionChecks.DatabaseFacts facts = ProductionChecks.ENVIRONMENTS.contains(environment)
                && ProductionChecks.enforced(environment)
                ? jdbc.sql("SELECT current_user, rolsuper, rolbypassrls FROM pg_roles WHERE rolname = current_user")
                    .query((rs, n) -> new ProductionChecks.DatabaseFacts(rs.getString(1), rs.getBoolean(2), rs.getBoolean(3))).single()
                : new ProductionChecks.DatabaseFacts("", false, false);
        List<String> problems = new ArrayList<>(ProductionChecks.problems(s, facts));
        problems.addAll(ProductionChecks.simSwapProblems(environment, simSwap.enabled(), simSwap.provider()));
        if (!problems.isEmpty()) {
            problems.forEach(p -> log.error("STARTUP_REFUSED: {}", p));
            throw new IllegalStateException("the integration runtime refuses to start in environment '" + environment + "': "
                    + String.join("; ", problems));
        }
        log.info("Startup checks for environment '{}' passed", environment);
    }
}
