package ke.co.technopick.mfi.core.member.application;

import java.util.Locale;
import java.util.Map;

/**
 * Every USSD screen in English and Swahili (ADR-0073). The member's language is the one kept for their SMS
 * (notify.member_preference); callers who are not yet known get English. Placeholders are {@code %s} and must appear
 * the same number of times in both languages (checked by UssdTextTest).
 */
final class UssdText {

    enum Lang {
        EN, SW;

        static Lang of(String code) {
            return "sw".equalsIgnoreCase(code) ? SW : EN;
        }

        String code() {
            return this == SW ? "sw" : "en";
        }
    }

    /** key -> {English, Swahili}. */
    static final Map<String, String[]> TEXT = Map.ofEntries(
        Map.entry("visit", new String[] {"Please visit your branch.", "Tafadhali tembelea tawi lako."}),
        Map.entry("dialAgain", new String[] {"Please dial again.", "Tafadhali piga tena."}),
        Map.entry("sessionError", new String[] {"Session error. Please dial again.", "Hitilafu ya kikao. Tafadhali piga tena."}),
        Map.entry("sessionExpired", new String[] {"Your session has expired. Please dial again.",
            "Muda wa kikao umeisha. Tafadhali piga tena."}),
        Map.entry("notActive", new String[] {"Your membership is not active.", "Uanachama wako hauko hai."}),
        Map.entry("notRegistered", new String[] {"This phone number is not registered for mobile banking.",
            "Nambari hii ya simu haijasajiliwa kwa huduma ya simu."}),
        Map.entry("noPin", new String[] {"Mobile banking is not set up for you yet.", "Huduma ya simu bado haijawekwa kwako."}),
        Map.entry("pinLocked", new String[] {"Your PIN is locked after too many wrong attempts.",
            "PIN yako imefungwa baada ya majaribio mengi yasiyo sahihi."}),
        Map.entry("setupExpired", new String[] {"Your PIN setup has expired.", "Muda wa kuweka PIN yako umeisha."}),
        Map.entry("simSwapPending", new String[] {"We are still checking your phone line. Please dial again in a few minutes.",
            "Bado tunakagua laini yako ya simu. Tafadhali piga tena baada ya dakika chache."}),
        Map.entry("simSwapHeld", new String[] {"Your SIM card was changed recently, so for your safety PIN setup is on hold.",
            "Laini yako ya simu ilibadilishwa hivi karibuni, kwa hivyo kwa usalama wako kuweka PIN kumesimamishwa."}),
        Map.entry("loginHeld", new String[] {"Your SIM card was changed recently, so for your safety mobile banking is on hold.",
            "Laini yako ya simu ilibadilishwa hivi karibuni, kwa hivyo kwa usalama wako huduma ya simu imesimamishwa."}),
        Map.entry("welcomePin", new String[] {"Welcome %s.\nEnter your PIN:", "Karibu %s.\nWeka PIN yako:"}),
        Map.entry("wrongPin", new String[] {"Wrong PIN.", "PIN si sahihi."}),
        Map.entry("setupStart", new String[] {"Welcome to mobile banking.\nTo set your PIN, enter your ID number:",
            "Karibu kwenye huduma ya simu.\nIli kuweka PIN, weka nambari ya kitambulisho chako:"}),
        Map.entry("idWrong", new String[] {"The ID number does not match our records.",
            "Nambari ya kitambulisho hailingani na kumbukumbu zetu."}),
        Map.entry("choosePin", new String[] {"Choose a 4-digit PIN:", "Chagua PIN ya tarakimu 4:"}),
        Map.entry("pinAgain", new String[] {"Enter the PIN again:", "Weka PIN tena:"}),
        Map.entry("pinsDiffer", new String[] {"The PINs do not match. Please dial again.", "PIN hazilingani. Tafadhali piga tena."}),
        Map.entry("pinSet", new String[] {"Your PIN is set. Dial again to use mobile banking. Never share your PIN.",
            "PIN yako imewekwa. Piga tena kutumia huduma ya simu. Usimpe mtu yeyote PIN yako."}),
        Map.entry("pinNowLocked", new String[] {"Your PIN is now locked.", "PIN yako sasa imefungwa."}),
        Map.entry("attemptLeft", new String[] {"%s attempt left before your PIN is locked.",
            "Umebakiza jaribio %s kabla PIN yako haijafungwa."}),
        Map.entry("attemptsLeft", new String[] {"%s attempts left before your PIN is locked.",
            "Umebakiza majaribio %s kabla PIN yako haijafungwa."}),
        Map.entry("weakDigits", new String[] {"The PIN must be 4 digits.", "PIN lazima iwe tarakimu 4."}),
        Map.entry("weakEasy", new String[] {"That PIN is too easy to guess.", "PIN hiyo ni rahisi kubahatisha."}),
        Map.entry("weakPersonal", new String[] {"Do not use your birth year or phone number as a PIN.",
            "Usitumie mwaka wako wa kuzaliwa au nambari ya simu kama PIN."}),
        Map.entry("menu", new String[] {
            "1. Balances\n2. Mini statement\n3. My loans\n4. Pay loan\n5. Deposit to savings\n6. Change PIN\n7. Kiswahili\n0. Exit",
            "1. Salio\n2. Taarifa fupi\n3. Mikopo yangu\n4. Lipa mkopo\n5. Weka akiba\n6. Badilisha PIN\n7. English\n0. Ondoka"}),
        Map.entry("thanks", new String[] {"Thank you for banking with us.", "Asante kwa kutumia huduma zetu."}),
        Map.entry("invalid", new String[] {"Invalid choice. Please dial again.", "Chaguo si sahihi. Tafadhali piga tena."}),
        Map.entry("noAccounts", new String[] {"You have no savings accounts.", "Huna akaunti ya akiba."}),
        Map.entry("balances", new String[] {"Available balances:", "Salio linalopatikana:"}),
        Map.entry("chooseAccount", new String[] {"Choose account:", "Chagua akaunti:"}),
        Map.entry("lastTransactions", new String[] {"Last transactions %s:", "Miamala ya mwisho %s:"}),
        Map.entry("noTransactions", new String[] {"None in the last 30 days.", "Hakuna katika siku 30 zilizopita."}),
        Map.entry("balance", new String[] {"Balance", "Salio"}),
        Map.entry("noLoans", new String[] {"You have no active loans.", "Huna mkopo unaoendelea."}),
        Map.entry("nextDue", new String[] {"Next: %s by %s", "Ijayo: %s kabla ya %s"}),
        Map.entry("toClear", new String[] {"To clear today: %s", "Kumaliza leo: %s"}),
        Map.entry("noLoansToPay", new String[] {"You have no active loans to pay into.", "Huna mkopo unaoendelea wa kulipa."}),
        Map.entry("noAccountsToPay", new String[] {"You have no savings accounts to pay into.", "Huna akaunti ya akiba ya kuweka pesa."}),
        Map.entry("chooseLoan", new String[] {"Choose loan:", "Chagua mkopo:"}),
        Map.entry("chooseSavings", new String[] {"Choose savings account:", "Chagua akaunti ya akiba:"}),
        Map.entry("enterAmount", new String[] {"Enter amount to pay to %s (KES):", "Weka kiasi cha kulipa kwa %s (KES):"}),
        Map.entry("wholeAmount", new String[] {"Enter a whole amount in shillings, for example 500. Please dial again.",
            "Weka kiasi kamili kwa shilingi, kwa mfano 500. Tafadhali piga tena."}),
        Map.entry("confirmPay", new String[] {"Pay KES %s to %s from M-Pesa?\n1. Confirm\n2. Cancel",
            "Lipa KES %s kwa %s kutoka M-Pesa?\n1. Thibitisha\n2. Ghairi"}),
        Map.entry("payCancelled", new String[] {"Payment cancelled.", "Malipo yameghairiwa."}),
        Map.entry("promptLoan", new String[] {
            "Enter your M-Pesa PIN on the prompt sent to your phone to pay KES %s to %s. Your loan is credited when M-Pesa confirms.",
            "Weka PIN yako ya M-Pesa kwenye ombi lililotumwa kwa simu yako kulipa KES %s kwa %s. Mkopo wako utalipwa M-Pesa ikithibitisha."}),
        Map.entry("promptSavings", new String[] {
            "Enter your M-Pesa PIN on the prompt sent to your phone to pay KES %s to %s. Your savings account is credited when M-Pesa confirms.",
            "Weka PIN yako ya M-Pesa kwenye ombi lililotumwa kwa simu yako kulipa KES %s kwa %s. Akiba yako itaongezwa M-Pesa ikithibitisha."}),
        Map.entry("limitReached", new String[] {
            "You have reached today's limit for USSD payments. Please try again tomorrow or pay at the branch.",
            "Umefikia kikomo cha leo cha malipo kwa USSD. Tafadhali jaribu kesho au lipa tawini."}),
        Map.entry("limitLeft", new String[] {
            "That is more than you can pay by USSD today. You can pay up to KES %s more today.",
            "Kiasi hicho kinazidi kikomo cha leo cha USSD. Unaweza kulipa hadi KES %s zaidi leo."}),
        Map.entry("tooMany", new String[] {"You have asked for several payments in a short time. Please try again in a few minutes.",
            "Umeomba malipo kadhaa kwa muda mfupi. Tafadhali jaribu tena baada ya dakika chache."}),
        Map.entry("payFailed", new String[] {"We could not start the payment. Please try again later.",
            "Hatukuweza kuanzisha malipo. Tafadhali jaribu tena baadaye."}),
        Map.entry("newPin", new String[] {"Enter your new 4-digit PIN:", "Weka PIN mpya ya tarakimu 4:"}),
        Map.entry("newPinAgain", new String[] {"Enter the new PIN again:", "Weka PIN mpya tena:"}),
        Map.entry("pinChanged", new String[] {"Your PIN has been changed. Never share your PIN.",
            "PIN yako imebadilishwa. Usimpe mtu yeyote PIN yako."}),
        Map.entry("languageChanged", new String[] {"Your language is now English, for USSD and SMS.",
            "Lugha yako sasa ni Kiswahili, kwa USSD na SMS."})
    );

    private UssdText() {
    }

    static String t(Lang lang, String key, Object... args) {
        String[] pair = TEXT.get(key);
        if (pair == null) {
            throw new IllegalArgumentException("no USSD text " + key);
        }
        return args.length == 0 ? pair[lang.ordinal()] : String.format(Locale.ENGLISH, pair[lang.ordinal()], args);
    }
}
