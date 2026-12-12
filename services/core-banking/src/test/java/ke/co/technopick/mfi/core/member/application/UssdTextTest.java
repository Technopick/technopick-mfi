package ke.co.technopick.mfi.core.member.application;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.time.LocalDate;
import java.util.Map;
import ke.co.technopick.mfi.core.member.application.UssdText.Lang;
import org.junit.jupiter.api.Test;

/** Every USSD text exists in English and Swahili, with the same placeholders, and fits a screen (ADR-0073). */
class UssdTextTest {

    static int placeholders(String s) {
        return s.split("%s", -1).length - 1;
    }

    @Test
    void everyTextHasBothLanguagesWithTheSamePlaceholdersAndFitsAScreen() {
        for (Map.Entry<String, String[]> e : UssdText.TEXT.entrySet()) {
            String[] pair = e.getValue();
            assertEquals(2, pair.length, e.getKey());
            assertFalse(pair[0].isBlank() || pair[1].isBlank(), e.getKey());
            assertEquals(placeholders(pair[0]), placeholders(pair[1]), "placeholders of " + e.getKey());
            assertFalse(pair[1].contains("%d") || pair[0].contains("%d"), "use %s only: " + e.getKey());
            if (!e.getKey().equals("balance")) {
                assertNotEquals(pair[0], pair[1], "not translated: " + e.getKey());
            }
            for (String text : pair) {
                assertTrue(text.length() <= UssdService.MAX_SCREEN - 4, e.getKey() + " is too long for a screen: " + text.length());
            }
        }
    }

    @Test
    void menusOfferTheOtherLanguageAsOptionSeven() {
        assertTrue(UssdText.t(Lang.EN, "menu").contains("7. Kiswahili"));
        assertTrue(UssdText.t(Lang.SW, "menu").contains("7. English"));
        assertTrue(UssdText.t(Lang.SW, "menu").length() <= UssdService.MAX_SCREEN - 4);
    }

    @Test
    void textsAreFilledAndLanguagesParsed() {
        assertEquals("Karibu Wanjiku.\nWeka PIN yako:", UssdText.t(Lang.SW, "welcomePin", "Wanjiku"));
        assertEquals("Lipa KES 500.00 kwa LN-1 kutoka M-Pesa?\n1. Thibitisha\n2. Ghairi",
                UssdText.t(Lang.SW, "confirmPay", "500.00", "LN-1"));
        assertEquals(Lang.SW, Lang.of("sw"));
        assertEquals(Lang.EN, Lang.of("en"));
        assertEquals(Lang.EN, Lang.of(null));
        assertEquals("sw", Lang.SW.code());
    }

    @Test
    void pinWeaknessesAreTextKeys() {
        LocalDate born = LocalDate.of(1985, 3, 3);
        for (String pin : new String[] {"12", "1111", "1234", "1985", "0001"}) {
            String key = UssdService.weakness(pin, born, "254700000001");
            assertTrue(UssdText.TEXT.containsKey(key), pin + " -> " + key);
        }
    }
}
