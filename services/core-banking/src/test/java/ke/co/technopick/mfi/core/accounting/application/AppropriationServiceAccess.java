package ke.co.technopick.mfi.core.accounting.application;

import java.math.BigDecimal;

/** Test access to package-private calculations. */
public final class AppropriationServiceAccess {

    private AppropriationServiceAccess() {
    }

    public static BigDecimal minimum(BigDecimal net, BigDecimal pct) {
        return AppropriationService.minimum(net, pct);
    }
}
