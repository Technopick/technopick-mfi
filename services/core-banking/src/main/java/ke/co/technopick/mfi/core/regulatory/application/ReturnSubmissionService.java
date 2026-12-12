package ke.co.technopick.mfi.core.regulatory.application;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.time.ZoneId;
import java.time.YearMonth;
import java.util.HexFormat;
import java.util.List;
import java.util.UUID;
import ke.co.technopick.mfi.core.common.ConflictException;
import ke.co.technopick.mfi.core.common.NotFoundException;
import ke.co.technopick.mfi.core.tenancy.persistence.TenantSession;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.security.access.AccessDeniedException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;
import tools.jackson.databind.json.JsonMapper;

/**
 * The register of SASRA returns (LN 95/2010 Second Schedule; ADR-0063): finance prepares a return for a closed month
 * or quarter end, which stores its exact content and SHA-256; two authorising signatories (different people, neither
 * the preparer) sign it, each time the figures are recomputed and must still match; finance then records the
 * submission reference. A wrong return is withdrawn with a reason before submission and prepared again.
 */
@Service
public class ReturnSubmissionService {

    public enum ReturnForm {
        FORM1_CAPITAL("Form 1", "Capital adequacy return", "Reg 11", false, false),
        FORM2_LIQUIDITY("Form 2", "Liquidity statement return", "Reg 14(2)", false, false),
        FORM3_DEPOSITS("Form 3", "Statement of deposit return", "Reg 24", false, false),
        FORM4_CLASSIFICATION("Form 4", "Risk classification of assets and provisioning return", "Reg 46", true, false),
        FORM5_INVESTMENTS("Form 5", "Investment return", "Reg 51", true, false),
        FORM6_FINANCIAL_POSITION("Form 6", "Statement of financial position", "Reg 52(3)", false, true),
        FORM7_COMPREHENSIVE_INCOME("Form 7", "Statement of comprehensive income", "Reg 52(3)", false, false),
        FORM8_OTHER_DISCLOSURES("Form 8", "Other disclosures", "Reg 52(3)", false, true);

        private final String form;
        private final String title;
        private final String regulation;
        private final boolean quarterly;
        private final boolean annual;

        ReturnForm(String form, String title, String regulation, boolean quarterly, boolean annual) {
            this.form = form;
            this.title = title;
            this.regulation = regulation;
            this.quarterly = quarterly;
            this.annual = annual;
        }

        /** Monthly and quarterly returns are due on the 15th of the next month; annual ones three months after the year. */
        LocalDate due(LocalDate periodEnd) {
            return annual ? YearMonth.from(periodEnd).plusMonths(3).atEndOfMonth() : periodEnd.plusDays(15);
        }
    }

    /** What is stored and certified: the form's header and its figures. */
    public record ReturnDocument(String returnCode, String form, String title, String regulation, String institution, String institutionCode,
                                 LocalDate periodStart, LocalDate periodEnd, String currency, Object figures, List<String> notes) { }

    public record ReturnSubmissionView(UUID submissionId, String returnCode, String form, String title, LocalDate periodEnd,
                                       LocalDate dueDate, String status, String sha256, String preparedBy, OffsetDateTime preparedAt,
                                       String signatory1, OffsetDateTime signed1At, String signatory2, OffsetDateTime signed2At,
                                       String submittedReference, LocalDate submittedOn, String submittedBy, String withdrawnBy,
                                       String withdrawnReason, boolean late) { }

    private final JdbcClient jdbc;
    private final TenantSession session;
    private final PrudentialReturnService prudential;
    private final DepositReturnService deposits;
    private final StatementFormService statements;
    /** Its own mapper, so what is stored and hashed never depends on the application's JSON settings. */
    private final JsonMapper json = JsonMapper.builder().build();

    public ReturnSubmissionService(JdbcClient jdbc, TenantSession session, PrudentialReturnService prudential, DepositReturnService deposits,
                                   StatementFormService statements) {
        this.jdbc = jdbc;
        this.session = session;
        this.prudential = prudential;
        this.deposits = deposits;
        this.statements = statements;
    }

    @Transactional
    public ReturnSubmissionView prepare(UUID tenantId, String returnCode, LocalDate periodEnd, String actor) {
        session.bind(tenantId);
        ReturnForm f = form(returnCode);
        checkPeriod(f, periodEnd);
        if (jdbc.sql("SELECT EXISTS (SELECT 1 FROM ledger.return_submission WHERE return_code = :c AND period_end = :d AND status <> 'WITHDRAWN')")
            .param("c", f.name()).param("d", periodEnd).query(Boolean.class).single()) {
            throw new ConflictException(f.form + " for " + periodEnd + " is already prepared; withdraw it first to prepare it again");
        }
        String content = content(tenantId, f, periodEnd);
        UUID id = UUID.randomUUID();
        jdbc.sql("""
                INSERT INTO ledger.return_submission (tenant_id, submission_id, return_code, period_end, due_date, content, sha256, prepared_by)
                VALUES (tenancy.current_tenant(), :id, :c, :d, :due, :content, :sha, :actor)
                """).param("id", id).param("c", f.name()).param("d", periodEnd).param("due", f.due(periodEnd))
            .param("content", content).param("sha", sha256(content)).param("actor", actor).update();
        return view(id);
    }

    /** One of the two authorising signatures; the figures are recomputed and must still be the ones prepared. */
    @Transactional
    public ReturnSubmissionView sign(UUID tenantId, UUID id, String actor) {
        session.bind(tenantId);
        record Row(String code, LocalDate periodEnd, String status, String sha, String preparedBy, String signatory1) { }
        Row r = jdbc.sql("""
                SELECT return_code, period_end, status, sha256, prepared_by, signatory1 FROM ledger.return_submission
                 WHERE submission_id = :id FOR UPDATE
                """).param("id", id)
            .query((rs, i) -> new Row(rs.getString(1), rs.getObject(2, LocalDate.class), rs.getString(3), rs.getString(4), rs.getString(5),
                    rs.getString(6)))
            .optional().orElseThrow(() -> new NotFoundException("return not found"));
        if (!"PREPARED".equals(r.status())) {
            throw new ConflictException("this return is already " + r.status());
        }
        if (actor.equals(r.preparedBy())) {
            throw new AccessDeniedException("the person who prepared the return cannot sign it");
        }
        if (actor.equals(r.signatory1())) {
            throw new AccessDeniedException("you have already signed this return; a second authorising signatory must sign");
        }
        String now = content(tenantId, ReturnForm.valueOf(r.code()), r.periodEnd());
        if (!sha256(now).equals(r.sha())) {
            throw new ConflictException("the figures have changed since this return was prepared; withdraw it and prepare it again");
        }
        if (r.signatory1() == null) {
            jdbc.sql("UPDATE ledger.return_submission SET signatory1 = :a, signed1_at = clock_timestamp() WHERE submission_id = :id")
                .param("a", actor).param("id", id).update();
        } else {
            jdbc.sql("""
                    UPDATE ledger.return_submission SET signatory2 = :a, signed2_at = clock_timestamp(), status = 'CERTIFIED'
                     WHERE submission_id = :id
                    """).param("a", actor).param("id", id).update();
        }
        return view(id);
    }

    @Transactional
    public ReturnSubmissionView submitted(UUID tenantId, UUID id, String reference, LocalDate submittedOn, String actor) {
        session.bind(tenantId);
        if (reference == null || reference.strip().length() < 3 || reference.strip().length() > 100) {
            throw new IllegalArgumentException("reference: 3 to 100 characters, as given by the SASRA portal or receipt");
        }
        ReturnSubmissionView v = view(id);
        if (!"CERTIFIED".equals(v.status())) {
            throw new ConflictException("only a return signed by two authorising signatories is submitted; this one is " + v.status());
        }
        LocalDate today = LocalDate.now(zone());
        if (submittedOn == null || !submittedOn.isAfter(v.periodEnd()) || submittedOn.isAfter(today)) {
            throw new IllegalArgumentException("submittedOn: after " + v.periodEnd() + " and not later than today");
        }
        jdbc.sql("""
                UPDATE ledger.return_submission SET status = 'SUBMITTED', submitted_reference = :r, submitted_on = :d, submitted_by = :a
                 WHERE submission_id = :id
                """).param("r", reference.strip()).param("d", submittedOn).param("a", actor).param("id", id).update();
        return view(id);
    }

    @Transactional
    public ReturnSubmissionView withdraw(UUID tenantId, UUID id, String reason, String actor) {
        session.bind(tenantId);
        if (reason == null || reason.strip().length() < 3 || reason.strip().length() > 300) {
            throw new IllegalArgumentException("reason: 3 to 300 characters");
        }
        ReturnSubmissionView v = view(id);
        if ("SUBMITTED".equals(v.status()) || "WITHDRAWN".equals(v.status())) {
            throw new ConflictException("this return is already " + v.status());
        }
        jdbc.sql("UPDATE ledger.return_submission SET status = 'WITHDRAWN', withdrawn_by = :a, withdrawn_reason = :w WHERE submission_id = :id")
            .param("a", actor).param("w", reason.strip()).param("id", id).update();
        return view(id);
    }

    @Transactional(readOnly = true)
    public List<ReturnSubmissionView> submissions(UUID tenantId) {
        session.bind(tenantId);
        return jdbc.sql("SELECT submission_id FROM ledger.return_submission ORDER BY period_end DESC, return_code, prepared_at DESC LIMIT 200")
            .query(UUID.class).list().stream().map(this::view).toList();
    }

    @Transactional(readOnly = true)
    public ReturnSubmissionView submission(UUID tenantId, UUID id) {
        session.bind(tenantId);
        return view(id);
    }

    /** The exact content stored and certified (JSON). */
    @Transactional(readOnly = true)
    public String content(UUID tenantId, UUID id) {
        session.bind(tenantId);
        return jdbc.sql("SELECT content FROM ledger.return_submission WHERE submission_id = :id").param("id", id).query(String.class)
            .optional().orElseThrow(() -> new NotFoundException("return not found"));
    }

    // ------------------------------------------------------------------

    private String content(UUID tenantId, ReturnForm f, LocalDate d) {
        record Institution(String name, String code, String currency) { }
        Institution inst = jdbc.sql("SELECT legal_name, code, base_currency FROM tenancy.tenant")
            .query((rs, i) -> new Institution(rs.getString(1), rs.getString(2), rs.getString(3))).single();
        LocalDate start = f.annual || f == ReturnForm.FORM7_COMPREHENSIVE_INCOME ? d.withDayOfYear(1)
            : f.quarterly ? YearMonth.from(d).minusMonths(2).atDay(1) : d.withDayOfMonth(1);
        Object figures;
        List<String> notes;
        if (f == ReturnForm.FORM6_FINANCIAL_POSITION || f == ReturnForm.FORM7_COMPREHENSIVE_INCOME || f == ReturnForm.FORM8_OTHER_DISCLOSURES) {
            StatementFormService.StatementForm form = switch (f) {
                case FORM6_FINANCIAL_POSITION -> statements.financialPosition(d);
                case FORM7_COMPREHENSIVE_INCOME -> statements.comprehensiveIncome(d);
                default -> statements.otherDisclosures(tenantId, d);
            };
            figures = form;
            notes = form.notes();
        } else if (f == ReturnForm.FORM3_DEPOSITS) {
            DepositReturnService.DepositReturn r = deposits.compute(d);
            figures = r;
            notes = r.notes();
        } else {
            PrudentialReturnService.PrudentialReturn p = prudential.prudentialReturn(tenantId, d);
            figures = switch (f) {
                case FORM1_CAPITAL -> p.capital();
                case FORM2_LIQUIDITY -> p.liquidity();
                case FORM4_CLASSIFICATION -> p.classification();
                default -> p.investments();
            };
            notes = p.notes();
        }
        return json.writeValueAsString(new ReturnDocument(f.name(), f.form, f.title, "LN 95/2010 " + f.regulation, inst.name(), inst.code(),
                start, d, inst.currency(), figures, notes));
    }

    private void checkPeriod(ReturnForm f, LocalDate d) {
        if (d == null || !d.equals(YearMonth.from(d).atEndOfMonth())) {
            throw new IllegalArgumentException("periodEnd must be the last day of a month");
        }
        if (f.annual && d.getMonthValue() != 12) {
            throw new IllegalArgumentException(f.form + " is annual: periodEnd is the financial year end, 31 December");
        }
        if (f.quarterly && d.getMonthValue() % 3 != 0) {
            throw new IllegalArgumentException(f.form + " is quarterly: periodEnd must be 31 March, 30 June, 30 September or 31 December");
        }
        deposits.requireClosed(d);
    }

    private static ReturnForm form(String code) {
        try {
            return ReturnForm.valueOf(code == null ? "" : code.strip());
        } catch (IllegalArgumentException e) {
            throw new IllegalArgumentException("returnCode is one of FORM1_CAPITAL, FORM2_LIQUIDITY, FORM3_DEPOSITS, "
                + "FORM4_CLASSIFICATION, FORM5_INVESTMENTS, FORM6_FINANCIAL_POSITION, FORM7_COMPREHENSIVE_INCOME, FORM8_OTHER_DISCLOSURES");
        }
    }

    private ReturnSubmissionView view(UUID id) {
        LocalDate today = LocalDate.now(zone());
        return jdbc.sql("""
                SELECT submission_id, return_code, period_end, due_date, status, sha256, prepared_by, prepared_at, signatory1, signed1_at,
                       signatory2, signed2_at, submitted_reference, submitted_on, submitted_by, withdrawn_by, withdrawn_reason
                  FROM ledger.return_submission WHERE submission_id = :id
                """).param("id", id)
            .query((rs, i) -> {
                ReturnForm f = ReturnForm.valueOf(rs.getString(2));
                LocalDate due = rs.getObject(4, LocalDate.class);
                String status = rs.getString(5);
                LocalDate submittedOn = rs.getObject(14, LocalDate.class);
                boolean late = submittedOn != null ? submittedOn.isAfter(due) : !"WITHDRAWN".equals(status) && today.isAfter(due);
                return new ReturnSubmissionView(rs.getObject(1, UUID.class), f.name(), f.form, f.title, rs.getObject(3, LocalDate.class), due,
                        status, rs.getString(6), rs.getString(7), rs.getObject(8, OffsetDateTime.class), rs.getString(9),
                        rs.getObject(10, OffsetDateTime.class), rs.getString(11), rs.getObject(12, OffsetDateTime.class), rs.getString(13),
                        submittedOn, rs.getString(15), rs.getString(16), rs.getString(17), late);
            })
            .optional().orElseThrow(() -> new NotFoundException("return not found"));
    }

    private ZoneId zone() {
        return ZoneId.of(jdbc.sql("SELECT time_zone FROM tenancy.tenant").query(String.class).single());
    }

    static String sha256(String content) {
        try {
            return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(content.getBytes(StandardCharsets.UTF_8)));
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException(e);
        }
    }
}
