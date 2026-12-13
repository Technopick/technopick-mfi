package ke.co.technopick.mfi.core.simswap.application;

import java.util.UUID;

/**
 * What happens to the action a SIM-swap check guards once the check allows or stops it (ADR-0080).
 * Each guarded module supplies one implementation, so this module never depends on them. Both
 * methods run inside the transaction that records the outcome, with the tenant bound.
 */
public interface SimSwapOutcomes {

    SimSwapService.Purpose purpose();

    /** The check is clear or a person released the hold: the action may go ahead. */
    void cleared(UUID tenantId, UUID subjectId);

    /** A person blocked the action: it must not happen. */
    void blocked(UUID tenantId, UUID subjectId, String reason);
}
