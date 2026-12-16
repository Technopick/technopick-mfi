package ke.co.technopick.mfi.core.simswap.application;

import java.time.OffsetDateTime;
import java.util.ArrayList;
import java.util.EnumMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;
import ke.co.technopick.mfi.canonical.Msisdn;
import ke.co.technopick.mfi.core.common.ConflictException;
import ke.co.technopick.mfi.core.common.NotFoundException;
import ke.co.technopick.mfi.core.tenancy.persistence.TenantSession;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.security.access.AccessDeniedException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * SIM-swap checks before an M-Pesa loan payout or a member PIN setup (ADR-0080). With checks on,
 * the approval records a check; the integration runtime asks the provider and reports the answer;
 * a recent SIM change, or a provider that keeps failing, holds the action until a third person
 * releases or blocks it. The database enforces every rule; this class records and explains.
 */
@Service
public class SimSwapService {

    public enum Purpose { B2C_PAYOUT, PIN_SETUP, USSD_LOGIN }

    /** What a USSD login may do now (ADR-0086). */
    public enum LoginCheck { ALLOWED, PENDING, HELD }

    public record SimSwapSettings(boolean enabled, int holdDays, boolean checkLogins, int loginValidHours, boolean defaults,
                                  String setBy, OffsetDateTime setAt, long pending, long held) { }

    public record SimSwapCheckView(UUID checkId, String purpose, UUID subjectId, String reference, String phone, String status,
                                   String holdReason, int holdDays, int attempts, String lastFailure, String provider,
                                   OffsetDateTime lastSwapAt, String requestedBy, OffsetDateTime requestedAt,
                                   OffsetDateTime resultAt, String decidedBy, OffsetDateTime decidedAt, String decisionReason) { }

    public record DueSimSwapCheck(UUID tenantId, UUID checkId, String msisdn) { }

    static final int MAX_ATTEMPTS = 3;

    private static final String VIEW = """
            SELECT check_id, purpose, subject_id, reference, msisdn_masked, status, hold_reason, hold_days, attempts,
                   last_failure, provider, last_swap_at, requested_by, requested_at, result_at, decided_by, decided_at,
                   decision_reason
              FROM member.sim_swap_check
            """;

    private final JdbcClient jdbc;
    private final TenantSession session;
    private final TransactionTemplate tx;
    private final Map<Purpose, SimSwapOutcomes> outcomes = new EnumMap<>(Purpose.class);

    public SimSwapService(JdbcClient jdbc, TenantSession session, PlatformTransactionManager transactions,
                          List<SimSwapOutcomes> outcomes) {
        this.jdbc = jdbc;
        this.session = session;
        this.tx = new TransactionTemplate(transactions);
        for (SimSwapOutcomes o : outcomes) {
            if (this.outcomes.put(o.purpose(), o) != null) {
                throw new IllegalStateException("two SIM-swap outcome handlers for " + o.purpose());
            }
        }
    }

    // ------------------------------------------------------------------ the guarded actions

    /**
     * Called by an approval, inside its transaction with the tenant bound: with checks on, records the
     * check and returns true (the action waits for it); with checks off, returns false.
     */
    public boolean require(Purpose purpose, UUID subjectId, String msisdn, String reference, String actor) {
        record S(boolean enabled, int holdDays) { }
        S s = jdbc.sql("SELECT enabled, hold_days FROM member.effective_sim_swap_settings(tenancy.current_tenant())")
            .query((rs, i) -> new S(rs.getBoolean(1), rs.getInt(2))).single();
        if (!s.enabled()) {
            return false;
        }
        jdbc.sql("""
                INSERT INTO member.sim_swap_check (tenant_id, check_id, purpose, subject_id, reference, msisdn, msisdn_masked,
                    hold_days, requested_by)
                VALUES (tenancy.current_tenant(), :id, :p, :s, :ref, :m, :masked, :days, :actor)
                """).param("id", UUID.randomUUID()).param("p", purpose.name()).param("s", subjectId).param("ref", reference)
            .param("m", msisdn).param("masked", Msisdn.mask(msisdn)).param("days", s.holdDays()).param("actor", actor).update();
        return true;
    }

    /**
     * A USSD login with an existing PIN (ADR-0086), inside the session's transaction with the tenant bound. With login
     * checks off, or a clear or released login check within its validity, the login is ALLOWED. Otherwise an open
     * check makes it PENDING or HELD, and with none open a new check is started (PENDING).
     */
    public LoginCheck ussdLogin(UUID customerId, String customerNumber, String msisdn, String sessionId) {
        if (jdbc.sql("SELECT member.ussd_login_allowed(tenancy.current_tenant(), :c)").param("c", customerId)
                .query(Boolean.class).single()) {
            return LoginCheck.ALLOWED;
        }
        String open = jdbc.sql("""
                SELECT c.status FROM member.ussd_login_check l
                  JOIN member.sim_swap_check c ON c.tenant_id = l.tenant_id AND c.purpose = 'USSD_LOGIN'
                                              AND c.subject_id = l.login_check_id
                 WHERE l.customer_id = :c AND c.status IN ('PENDING', 'HELD')
                 ORDER BY l.created_at DESC LIMIT 1
                """).param("c", customerId).query(String.class).optional().orElse(null);
        if (open != null) {
            return "HELD".equals(open) ? LoginCheck.HELD : LoginCheck.PENDING;
        }
        UUID subject = UUID.randomUUID();
        jdbc.sql("""
                INSERT INTO member.ussd_login_check (tenant_id, login_check_id, customer_id, session_id)
                VALUES (tenancy.current_tenant(), :id, :c, :s)
                """).param("id", subject).param("c", customerId).param("s", sessionId).update();
        if (!require(Purpose.USSD_LOGIN, subject, msisdn, customerNumber, "ussd:" + customerNumber)) {
            throw new IllegalStateException("login checks on but SIM-swap checks off");
        }
        return LoginCheck.PENDING;
    }

    /** The status of the check guarding an action, if there is one (tenant already bound). */
    public Optional<String> status(Purpose purpose, UUID subjectId) {
        return jdbc.sql("SELECT status FROM member.sim_swap_check WHERE purpose = :p AND subject_id = :s")
            .param("p", purpose.name()).param("s", subjectId).query(String.class).optional();
    }

    // ------------------------------------------------------------------ staff

    @Transactional(readOnly = true)
    public SimSwapSettings settings(UUID tenantId) {
        session.bind(tenantId);
        return jdbc.sql("""
                SELECT e.enabled, e.hold_days, COALESCE(s.check_logins, false), COALESCE(s.login_valid_hours, 24),
                       e.is_default, s.set_by, s.set_at,
                       (SELECT count(*) FROM member.sim_swap_check WHERE status = 'PENDING'),
                       (SELECT count(*) FROM member.sim_swap_check WHERE status = 'HELD')
                  FROM member.effective_sim_swap_settings(tenancy.current_tenant()) e
                  LEFT JOIN member.sim_swap_settings s ON s.tenant_id = tenancy.current_tenant()
                """)
            .query((rs, i) -> new SimSwapSettings(rs.getBoolean(1), rs.getInt(2), rs.getBoolean(3), rs.getInt(4),
                    rs.getBoolean(5), rs.getString(6), rs.getObject(7, OffsetDateTime.class), rs.getLong(8), rs.getLong(9)))
            .single();
    }

    /** Checks apply to approvals made after the change; checks already recorded keep their hold period. */
    @Transactional
    public SimSwapSettings saveSettings(UUID tenantId, boolean enabled, int holdDays, boolean checkLogins, int loginValidHours,
                                        String actor) {
        session.bind(tenantId);
        if (holdDays < 1 || holdDays > 90) {
            throw new IllegalArgumentException("holdDays must be 1 to 90");
        }
        if (loginValidHours < 1 || loginValidHours > 168) {
            throw new IllegalArgumentException("loginValidHours must be 1 to 168");
        }
        jdbc.sql("""
                INSERT INTO member.sim_swap_settings (tenant_id, enabled, hold_days, check_logins, login_valid_hours, set_by)
                VALUES (tenancy.current_tenant(), :e, :d, :l, :h, :actor)
                ON CONFLICT (tenant_id) DO UPDATE SET enabled = EXCLUDED.enabled, hold_days = EXCLUDED.hold_days,
                       check_logins = EXCLUDED.check_logins, login_valid_hours = EXCLUDED.login_valid_hours,
                       set_by = EXCLUDED.set_by, set_at = clock_timestamp()
                """).param("e", enabled).param("d", holdDays).param("l", checkLogins).param("h", loginValidHours)
            .param("actor", actor).update();
        return settings(tenantId);
    }

    /** Open checks (waiting for an answer or on hold), or the latest 100 of every status. */
    @Transactional(readOnly = true)
    public List<SimSwapCheckView> checks(UUID tenantId, boolean all) {
        session.bind(tenantId);
        String where = all ? "" : " WHERE status IN ('PENDING', 'HELD')";
        return jdbc.sql(VIEW + where + " ORDER BY requested_at DESC LIMIT 100").query((rs, i) -> view(rs)).list();
    }

    @Transactional
    public SimSwapCheckView release(UUID tenantId, UUID checkId, String reason, String actor) {
        return decide(tenantId, checkId, true, reason, actor);
    }

    @Transactional
    public SimSwapCheckView block(UUID tenantId, UUID checkId, String reason, String actor) {
        return decide(tenantId, checkId, false, reason, actor);
    }

    private SimSwapCheckView decide(UUID tenantId, UUID checkId, boolean release, String reason, String actor) {
        session.bind(tenantId);
        String why = reason == null ? "" : reason.strip();
        if (why.length() < 10 || why.length() > 300) {
            throw new IllegalArgumentException("a reason of 10 to 300 characters is required: how the member and the SIM change were verified");
        }
        SimSwapCheckView c = lock(checkId);
        if (!"HELD".equals(c.status())) {
            throw new ConflictException("the check is " + c.status() + "; only a held check is released or blocked");
        }
        boolean involved = jdbc.sql("""
                SELECT EXISTS (SELECT 1 FROM member.sim_swap_subject_people(tenancy.current_tenant(), :p, :s)
                                WHERE :actor IN (requested_by, approved_by))
                """).param("p", c.purpose()).param("s", c.subjectId()).param("actor", actor).query(Boolean.class).single();
        if (involved) {
            throw new AccessDeniedException("the person who asked for or approved the action cannot decide its hold");
        }
        jdbc.sql("""
                UPDATE member.sim_swap_check SET status = :st, decided_by = :actor, decided_at = clock_timestamp(),
                       decision_reason = :why
                 WHERE check_id = :id
                """).param("st", release ? "RELEASED" : "BLOCKED").param("actor", actor).param("why", why)
            .param("id", checkId).update();
        SimSwapOutcomes o = handler(c.purpose());
        if (release) {
            o.cleared(tenantId, c.subjectId());
        } else {
            o.blocked(tenantId, c.subjectId(), why);
        }
        return lock(checkId);
    }

    // ------------------------------------------------------------------ integration runtime

    /**
     * Claims up to {@code limit} checks waiting for an answer, across tenants. A claim with no answer
     * is offered again after two minutes, so a stopped runtime delays a check but never loses it.
     */
    public List<DueSimSwapCheck> due(int limit) {
        if (limit < 1 || limit > 100) {
            throw new IllegalArgumentException("limit must be 1 to 100");
        }
        List<DueSimSwapCheck> out = new ArrayList<>();
        List<UUID> tenants = tx.execute(s -> jdbc.sql("SELECT tenancy.active_tenant_ids()").query(UUID.class).list());
        for (UUID tenant : tenants) {
            if (out.size() >= limit) {
                break;
            }
            int room = limit - out.size();
            out.addAll(tx.execute(s -> {
                session.bind(tenant);
                return jdbc.sql("""
                        UPDATE member.sim_swap_check c SET claimed_at = clock_timestamp()
                         WHERE c.check_id IN (SELECT check_id FROM member.sim_swap_check
                                               WHERE status = 'PENDING'
                                                 AND (claimed_at IS NULL OR claimed_at < clock_timestamp() - interval '2 minutes')
                                               ORDER BY requested_at LIMIT :n FOR UPDATE SKIP LOCKED)
                        RETURNING c.check_id, c.msisdn
                        """).param("n", room)
                    .query((rs, i) -> new DueSimSwapCheck(tenant, rs.getObject(1, UUID.class), rs.getString(2))).list();
            }));
        }
        return out;
    }

    /**
     * The provider's answer: the last SIM change it knows of, or none. A change within the hold
     * period holds the action; otherwise the action goes ahead. A repeated identical answer changes nothing.
     */
    @Transactional
    public SimSwapCheckView result(UUID tenantId, UUID checkId, OffsetDateTime lastSwapAt, String provider) {
        session.bind(tenantId);
        if (provider == null || provider.isBlank() || provider.length() > 40) {
            throw new IllegalArgumentException("provider (up to 40 characters) is required");
        }
        SimSwapCheckView c = lock(checkId);
        if (!"PENDING".equals(c.status())) {
            boolean same = provider.strip().equals(c.provider())
                    && (lastSwapAt == null ? c.lastSwapAt() == null : c.lastSwapAt() != null && lastSwapAt.isEqual(c.lastSwapAt()));
            if (same) {
                return c;
            }
            throw new ConflictException("the check already has an outcome: " + c.status());
        }
        jdbc.sql("""
                UPDATE member.sim_swap_check
                   SET provider = :p, last_swap_at = CAST(:l AS timestamptz),
                       status = CASE WHEN CAST(:l AS timestamptz) > clock_timestamp() - hold_days * interval '24 hours'
                                     THEN 'HELD' ELSE 'CLEAR' END,
                       hold_reason = CASE WHEN CAST(:l AS timestamptz) > clock_timestamp() - hold_days * interval '24 hours'
                                          THEN 'RECENT_SWAP' END
                 WHERE check_id = :id
                """).param("p", provider.strip()).param("l", lastSwapAt).param("id", checkId).update();
        SimSwapCheckView done = lock(checkId);
        if ("CLEAR".equals(done.status())) {
            handler(done.purpose()).cleared(tenantId, done.subjectId());
        }
        return done;
    }

    /** The provider could not answer; the third failure holds the action for a person to decide. */
    @Transactional
    public SimSwapCheckView failure(UUID tenantId, UUID checkId, String description) {
        session.bind(tenantId);
        String why = description == null || description.isBlank() ? "no reason given" : description.strip();
        why = why.length() > 200 ? why.substring(0, 200) : why;
        SimSwapCheckView c = lock(checkId);
        if (!"PENDING".equals(c.status())) {
            throw new ConflictException("the check already has an outcome: " + c.status());
        }
        boolean last = c.attempts() + 1 >= MAX_ATTEMPTS;
        jdbc.sql("""
                UPDATE member.sim_swap_check SET attempts = attempts + 1, last_failure = :why,
                       status = CASE WHEN :last THEN 'HELD' ELSE status END,
                       hold_reason = CASE WHEN :last THEN 'CHECK_FAILED' END
                 WHERE check_id = :id
                """).param("why", why).param("last", last).param("id", checkId).update();
        return lock(checkId);
    }

    // ------------------------------------------------------------------ helpers

    private SimSwapOutcomes handler(String purpose) {
        SimSwapOutcomes o = outcomes.get(Purpose.valueOf(purpose.toUpperCase(Locale.ROOT)));
        if (o == null) {
            throw new IllegalStateException("no SIM-swap outcome handler for " + purpose);
        }
        return o;
    }

    private SimSwapCheckView lock(UUID checkId) {
        return jdbc.sql(VIEW + " WHERE check_id = :id FOR UPDATE").param("id", checkId).query((rs, i) -> view(rs)).optional()
            .orElseThrow(() -> new NotFoundException("SIM-swap check not found"));
    }

    private static SimSwapCheckView view(java.sql.ResultSet rs) throws java.sql.SQLException {
        return new SimSwapCheckView(rs.getObject(1, UUID.class), rs.getString(2), rs.getObject(3, UUID.class), rs.getString(4),
                rs.getString(5), rs.getString(6), rs.getString(7), rs.getInt(8), rs.getInt(9), rs.getString(10), rs.getString(11),
                rs.getObject(12, OffsetDateTime.class), rs.getString(13), rs.getObject(14, OffsetDateTime.class),
                rs.getObject(15, OffsetDateTime.class), rs.getString(16), rs.getObject(17, OffsetDateTime.class), rs.getString(18));
    }
}
