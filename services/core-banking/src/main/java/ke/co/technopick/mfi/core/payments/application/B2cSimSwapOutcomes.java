package ke.co.technopick.mfi.core.payments.application;

import java.util.UUID;
import ke.co.technopick.mfi.core.common.ConflictException;
import ke.co.technopick.mfi.core.messaging.persistence.Outbox;
import ke.co.technopick.mfi.core.simswap.application.SimSwapOutcomes;
import ke.co.technopick.mfi.core.simswap.application.SimSwapService;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Component;

/**
 * An M-Pesa loan payout held for its SIM-swap check (ADR-0080): a clear or released check hands
 * it to the integration runtime; a blocked one fails it without sending money (result code
 * SIM_SWAP), so the loan stays approved and can be paid another way.
 */
@Component
public class B2cSimSwapOutcomes implements SimSwapOutcomes {

    private final JdbcClient jdbc;
    private final Outbox outbox;

    public B2cSimSwapOutcomes(JdbcClient jdbc, Outbox outbox) {
        this.jdbc = jdbc;
        this.outbox = outbox;
    }

    @Override
    public SimSwapService.Purpose purpose() {
        return SimSwapService.Purpose.B2C_PAYOUT;
    }

    @Override
    public void cleared(UUID tenantId, UUID disbursementId) {
        String shortCode = approvedShortCode(disbursementId);
        B2cDisbursementService.approved(outbox, tenantId, disbursementId, shortCode);
    }

    @Override
    public void blocked(UUID tenantId, UUID disbursementId, String reason) {
        approvedShortCode(disbursementId);
        String why = "Blocked after a SIM-swap check: " + reason;
        jdbc.sql("""
                UPDATE payments.b2c_disbursement SET status = 'FAILED', result_code = 'SIM_SWAP', result_desc = :why, msisdn = NULL
                 WHERE disbursement_id = :id
                """).param("why", why.length() > 200 ? why.substring(0, 200) : why).param("id", disbursementId).update();
        outbox.record(tenantId, "MpesaDisbursementFailed", "b2c_disbursement", disbursementId.toString(),
                "{\"disbursementId\":\"%s\",\"resultCode\":\"SIM_SWAP\"}".formatted(disbursementId), "b2c:" + disbursementId);
    }

    private String approvedShortCode(UUID disbursementId) {
        record D(String status, String shortCode) { }
        D d = jdbc.sql("SELECT status, short_code FROM payments.b2c_disbursement WHERE disbursement_id = :id FOR UPDATE")
            .param("id", disbursementId).query((rs, i) -> new D(rs.getString(1), rs.getString(2))).single();
        if (!"APPROVED".equals(d.status())) {
            throw new ConflictException("the disbursement is " + d.status() + ", not waiting for its SIM-swap check");
        }
        return d.shortCode();
    }
}
