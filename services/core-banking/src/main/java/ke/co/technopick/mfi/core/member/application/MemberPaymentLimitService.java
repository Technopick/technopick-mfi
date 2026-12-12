package ke.co.technopick.mfi.core.member.application;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.time.OffsetDateTime;
import java.util.UUID;
import ke.co.technopick.mfi.core.tenancy.persistence.TenantSession;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * Daily limits on payments members start themselves, by USSD or in the member app (ADR-0068). A supervisor sets the
 * most one prompt may ask for and, per channel, the most prompts and money per member and day; defaults apply until
 * then. The check here gives members a plain answer; the database (V61) enforces the same limits, one member at a time.
 */
@Service
public class MemberPaymentLimitService {

    public enum Channel { USSD, APP }

    public record MemberPaymentLimitsView(String maxPerPrompt, String ussdMaxPerDay, int ussdMaxPromptsPerDay, String appMaxPerDay,
                                          int appMaxPromptsPerDay, boolean defaults, String setBy, OffsetDateTime setAt) { }

    /** What a member may still ask for today on a channel. */
    public record MemberPaymentAllowance(String channel, String maxPerPrompt, String maxPerDay, String askedToday, String remainingToday,
                                         int promptsToday, int maxPromptsPerDay) { }

    private final JdbcClient jdbc;
    private final TenantSession session;

    public MemberPaymentLimitService(JdbcClient jdbc, TenantSession session) {
        this.jdbc = jdbc;
        this.session = session;
    }

    public static Channel channelOf(String actor) {
        return actor != null && actor.startsWith("ussd:") ? Channel.USSD : Channel.APP;
    }

    @Transactional(readOnly = true)
    public MemberPaymentLimitsView limits(UUID tenantId) {
        session.bind(tenantId);
        return current();
    }

    @Transactional
    public MemberPaymentLimitsView save(UUID tenantId, BigDecimal maxPerPrompt, BigDecimal ussdMaxPerDay, int ussdMaxPrompts,
                                        BigDecimal appMaxPerDay, int appMaxPrompts, String actor) {
        session.bind(tenantId);
        for (BigDecimal v : new BigDecimal[] {maxPerPrompt, ussdMaxPerDay, appMaxPerDay}) {
            if (v == null || v.signum() < 0 || v.stripTrailingZeros().scale() > 0) {
                throw new IllegalArgumentException("limits are whole shillings, zero or more");
            }
        }
        if (maxPerPrompt.signum() == 0) {
            throw new IllegalArgumentException("the most one prompt may ask for must be at least 1 shilling");
        }
        if (ussdMaxPrompts < 0 || ussdMaxPrompts > 100 || appMaxPrompts < 0 || appMaxPrompts > 100) {
            throw new IllegalArgumentException("prompts a day are 0 to 100 (0 switches payments on that channel off)");
        }
        jdbc.sql("""
                INSERT INTO member.payment_limits (tenant_id, max_per_prompt, ussd_max_per_day, ussd_max_prompts_per_day, app_max_per_day,
                    app_max_prompts_per_day, set_by)
                VALUES (tenancy.current_tenant(), :p, :ud, :un, :ad, :an, :a)
                ON CONFLICT (tenant_id) DO UPDATE SET max_per_prompt = EXCLUDED.max_per_prompt, ussd_max_per_day = EXCLUDED.ussd_max_per_day,
                    ussd_max_prompts_per_day = EXCLUDED.ussd_max_prompts_per_day, app_max_per_day = EXCLUDED.app_max_per_day,
                    app_max_prompts_per_day = EXCLUDED.app_max_prompts_per_day, set_by = EXCLUDED.set_by
                """)
            .param("p", maxPerPrompt).param("ud", ussdMaxPerDay).param("un", ussdMaxPrompts).param("ad", appMaxPerDay)
            .param("an", appMaxPrompts).param("a", actor).update();
        return current();
    }

    /** The member's allowance today on a channel (tenant bound by the caller). */
    MemberPaymentAllowance allowance(UUID customerId, Channel channel) {
        MemberPaymentLimitsView l = current();
        record Today(int prompts, BigDecimal amount) { }
        Today t = jdbc.sql("SELECT prompts, amount FROM member.payments_today(tenancy.current_tenant(), :c, :ch)")
            .param("c", customerId).param("ch", channel.name())
            .query((rs, i) -> new Today(rs.getInt(1), rs.getBigDecimal(2))).single();
        BigDecimal max = new BigDecimal(channel == Channel.USSD ? l.ussdMaxPerDay() : l.appMaxPerDay());
        int maxPrompts = channel == Channel.USSD ? l.ussdMaxPromptsPerDay() : l.appMaxPromptsPerDay();
        BigDecimal remaining = max.subtract(t.amount()).max(BigDecimal.ZERO).min(new BigDecimal(l.maxPerPrompt()));
        if (t.prompts() >= maxPrompts) {
            remaining = BigDecimal.ZERO;
        }
        return new MemberPaymentAllowance(channel.name(), l.maxPerPrompt(), plain(max), plain(t.amount()), plain(remaining), t.prompts(),
                maxPrompts);
    }

    /** Refuses, in plain words, a prompt that would go over a limit (tenant bound by the caller). */
    void check(UUID customerId, Channel channel, BigDecimal amount) {
        MemberPaymentAllowance a = allowance(customerId, channel);
        String where = channel == Channel.USSD ? "by USSD" : "in the app";
        if (a.promptsToday() >= a.maxPromptsPerDay()) {
            throw new MemberPaymentLimitException(a.maxPromptsPerDay() == 0 ? "payments " + where + " are switched off"
                    : "at most " + a.maxPromptsPerDay() + " payments a day " + where + "; try again tomorrow", "0.00");
        }
        if (amount.compareTo(new BigDecimal(a.maxPerPrompt())) > 0) {
            throw new MemberPaymentLimitException("one payment can be at most KES " + a.maxPerPrompt(), a.remainingToday());
        }
        if (amount.compareTo(new BigDecimal(a.remainingToday())) > 0) {
            throw new MemberPaymentLimitException("that is more than you can pay " + where + " today; you can pay up to KES "
                    + a.remainingToday() + " more", a.remainingToday());
        }
    }

    private MemberPaymentLimitsView current() {
        return jdbc.sql("""
                SELECT e.max_per_prompt, e.ussd_max_per_day, e.ussd_max_prompts_per_day, e.app_max_per_day, e.app_max_prompts_per_day,
                       e.is_default, l.set_by, l.set_at
                  FROM member.effective_payment_limits(tenancy.current_tenant()) e
                  LEFT JOIN member.payment_limits l ON l.tenant_id = tenancy.current_tenant()
                """)
            .query((rs, i) -> new MemberPaymentLimitsView(plain(rs.getBigDecimal(1)), plain(rs.getBigDecimal(2)), rs.getInt(3),
                    plain(rs.getBigDecimal(4)), rs.getInt(5), rs.getBoolean(6), rs.getString(7), rs.getObject(8, OffsetDateTime.class)))
            .single();
    }

    private static String plain(BigDecimal v) {
        return v.setScale(2, RoundingMode.HALF_UP).toPlainString();
    }
}
