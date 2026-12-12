package ke.co.technopick.mfi.core.member.application;

import ke.co.technopick.mfi.core.common.ConflictException;

/** A member's payment prompt would go over a daily or per-prompt limit (ADR-0068). {@code remaining} is what is left today. */
public class MemberPaymentLimitException extends ConflictException {

    private static final long serialVersionUID = 1L;

    private final String remaining;

    public MemberPaymentLimitException(String message, String remaining) {
        super(message);
        this.remaining = remaining;
    }

    public String remaining() {
        return remaining;
    }
}
