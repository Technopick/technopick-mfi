package ke.co.technopick.mfi.integration.simswap;

import java.time.OffsetDateTime;

/** Asks a mobile network (or an aggregator) when a phone number's SIM card last changed (ADR-0080). */
public interface SimSwapProvider {

    /** The answer: the last SIM change the provider knows of, or null if it knows of none. */
    record Answer(OffsetDateTime lastSwapAt, String provider) { }

    /** The provider could not answer now; core counts the attempt and asks again later. */
    final class Unavailable extends RuntimeException {
        private static final long serialVersionUID = 1L;

        public Unavailable(String message) {
            super(message);
        }
    }

    Answer lastSwap(String msisdn);
}
