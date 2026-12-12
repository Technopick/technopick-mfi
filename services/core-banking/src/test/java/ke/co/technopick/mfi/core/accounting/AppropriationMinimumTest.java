package ke.co.technopick.mfi.core.accounting;

import static org.junit.jupiter.api.Assertions.assertEquals;

import java.math.BigDecimal;
import ke.co.technopick.mfi.core.accounting.application.AppropriationServiceAccess;
import org.junit.jupiter.api.Test;

/** The statutory share of a surplus is rounded up to the cent, nothing for a deficit (ADR-0062, same as V55). */
class AppropriationMinimumTest {

    static String min(String net, String pct) {
        return AppropriationServiceAccess.minimum(new BigDecimal(net), new BigDecimal(pct)).toPlainString();
    }

    @Test
    void roundsUpToTheCent() {
        assertEquals("670.00", min("3350.0000", "20.00"));
        assertEquals("246.91", min("1234.5500", "20.00"));
        assertEquals("154.32", min("1234.5500", "12.50"));
        assertEquals("0.01", min("0.0100", "20.00"));
        assertEquals("0.00", min("0.0000", "20.00"));
        assertEquals("0.00", min("-500.0000", "20.00"));
        assertEquals("1234.55", min("1234.5500", "100.00"));
    }
}
