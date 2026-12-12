package ke.co.technopick.mfi.core.savings.application;

import java.math.BigDecimal;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.security.SecureRandom;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.time.ZoneId;
import java.time.format.DateTimeFormatter;
import java.util.HexFormat;
import java.util.List;
import java.util.Locale;
import java.util.UUID;
import ke.co.technopick.mfi.core.common.NotFoundException;
import ke.co.technopick.mfi.core.documents.StatementPdf;
import ke.co.technopick.mfi.core.savings.application.SavingsAccountService.SavingsAccountView;
import ke.co.technopick.mfi.core.savings.application.SavingsAccountService.SavingsStatement;
import ke.co.technopick.mfi.core.tenancy.persistence.TenantSession;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * Printable PDF statements of a savings account (ADR-0060). Every PDF issued is registered with its reference, the
 * figures (checked against the ledger by the database, V53) and the SHA-256 of the exact file, so a copy given to a
 * lender can be checked: the reference is printed on every page, and the file itself can be matched to the register.
 */
@Service
public class StatementPdfService {

    public enum Channel { STAFF, MEMBER }

    /** A registered statement; the PDF bytes are returned only when it is issued. */
    public record StatementIssue(String reference, String accountNumber, String customerName, LocalDate from, LocalDate to,
                                 String openingBalance, String totalDebits, String totalCredits, String closingBalance,
                                 int lines, int pages, String sha256, Channel channel, String issuedBy, OffsetDateTime issuedAt) { }

    public record IssuedPdf(StatementIssue issue, byte[] pdf) {
        public String filename() {
            return "statement-" + issue.accountNumber() + "-" + issue.from() + "-" + issue.to() + ".pdf";
        }
    }

    private static final String ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
    private static final SecureRandom RANDOM = new SecureRandom();
    private static final DateTimeFormatter STAMP = DateTimeFormatter.ofPattern("dd MMM yyyy HH:mm", Locale.ENGLISH);

    private final JdbcClient jdbc;
    private final TenantSession session;
    private final SavingsAccountService savings;

    public StatementPdfService(JdbcClient jdbc, TenantSession session, SavingsAccountService savings) {
        this.jdbc = jdbc;
        this.session = session;
        this.savings = savings;
    }

    @Transactional
    public IssuedPdf issue(UUID tenantId, String accountNumber, LocalDate from, LocalDate to, Channel channel, String actor) {
        session.bind(tenantId);
        SavingsAccountView account = savings.view(tenantId, accountNumber);
        SavingsStatement st = savings.statement(tenantId, accountNumber, from, to);
        record Inst(String legalName, String code, String zone, String branch) { }
        Inst inst = jdbc.sql("""
                SELECT t.legal_name, t.code, t.time_zone, b.name FROM tenancy.tenant t
                  LEFT JOIN tenancy.branch b ON b.tenant_id = t.tenant_id AND b.branch_code = :b
                 WHERE t.tenant_id = tenancy.current_tenant()
                """).param("b", account.branchCode())
            .query((rs, i) -> new Inst(rs.getString(1), rs.getString(2), rs.getString(3), rs.getString(4))).single();
        String reference = newReference();
        OffsetDateTime now = OffsetDateTime.now(ZoneId.of(inst.zone()));
        StatementPdf.Rendered r = StatementPdf.render(new StatementPdf.Doc(inst.legalName(), inst.code().startsWith("TEST"),
                reference, now.format(STAMP) + " by " + actor, account.customerName(), account.customerNumber(),
                account.accountNumber(), account.productName(),
                account.branchCode() + (inst.branch() == null ? "" : " - " + inst.branch()), st.currency(), st.from(), st.to(),
                st.openingBalance(), st.totalDebits(), st.totalCredits(), st.closingBalance(),
                st.lines().stream().map(l -> new StatementPdf.Line(l.date(), l.description(), l.debit(), l.credit(), l.balance()))
                    .toList()));
        String sha = sha256(r.bytes());
        UUID accountId = jdbc.sql("SELECT account_id FROM savings.deposit_account WHERE account_number = :n")
            .param("n", account.accountNumber()).query(UUID.class).single();
        jdbc.sql("""
                INSERT INTO savings.statement_issue (tenant_id, reference, account_id, period_from, period_to, opening_balance,
                    total_debits, total_credits, closing_balance, line_count, pages, sha256, channel, issued_by)
                VALUES (tenancy.current_tenant(), :r, :a, :f, :t, :o, :d, :c, :cl, :l, :p, :s, :ch, :by)
                """).param("r", reference).param("a", accountId).param("f", st.from()).param("t", st.to())
            .param("o", new BigDecimal(st.openingBalance())).param("d", new BigDecimal(st.totalDebits()))
            .param("c", new BigDecimal(st.totalCredits())).param("cl", new BigDecimal(st.closingBalance()))
            .param("l", st.lines().size()).param("p", r.pages()).param("s", sha).param("ch", channel.name()).param("by", actor)
            .update();
        return new IssuedPdf(find(reference), r.bytes());
    }

    @Transactional(readOnly = true)
    public StatementIssue byReference(UUID tenantId, String reference) {
        session.bind(tenantId);
        return find(reference.strip().toUpperCase(Locale.ROOT));
    }

    /** Matches a PDF file to the register by its SHA-256: only an unaltered copy of an issued statement matches. */
    @Transactional(readOnly = true)
    public StatementIssue verify(UUID tenantId, byte[] pdf) {
        session.bind(tenantId);
        if (pdf == null || pdf.length == 0) {
            throw new IllegalArgumentException("send the PDF file to check");
        }
        String sha = sha256(pdf);
        String ref = jdbc.sql("SELECT reference FROM savings.statement_issue WHERE sha256 = :s").param("s", sha)
            .query(String.class).optional()
            .orElseThrow(() -> new NotFoundException("this file does not match any statement issued here; it may have been altered"));
        return find(ref);
    }

    @Transactional(readOnly = true)
    public List<StatementIssue> ofAccount(UUID tenantId, String accountNumber) {
        session.bind(tenantId);
        return jdbc.sql("""
                SELECT s.reference FROM savings.statement_issue s
                  JOIN savings.deposit_account a ON a.tenant_id = s.tenant_id AND a.account_id = s.account_id
                 WHERE a.account_number = :n ORDER BY s.issued_at DESC LIMIT 50
                """).param("n", accountNumber.strip()).query(String.class).list().stream().map(this::find).toList();
    }

    private StatementIssue find(String reference) {
        return jdbc.sql("""
                SELECT s.reference, a.account_number, trim(c.first_name || ' ' || c.last_name), s.period_from, s.period_to,
                       s.opening_balance, s.total_debits, s.total_credits, s.closing_balance, s.line_count, s.pages, s.sha256,
                       s.channel, s.issued_by, s.issued_at
                  FROM savings.statement_issue s
                  JOIN savings.deposit_account a ON a.tenant_id = s.tenant_id AND a.account_id = s.account_id
                  LEFT JOIN customer.customer c ON c.tenant_id = a.tenant_id AND c.customer_id = a.customer_id
                 WHERE s.reference = :r
                """).param("r", reference)
            .query((rs, i) -> new StatementIssue(rs.getString(1), rs.getString(2), rs.getString(3), rs.getObject(4, LocalDate.class),
                    rs.getObject(5, LocalDate.class), plain(rs.getBigDecimal(6)), plain(rs.getBigDecimal(7)), plain(rs.getBigDecimal(8)),
                    plain(rs.getBigDecimal(9)), rs.getInt(10), rs.getInt(11), rs.getString(12), Channel.valueOf(rs.getString(13)),
                    rs.getString(14), rs.getObject(15, OffsetDateTime.class)))
            .optional().orElseThrow(() -> new NotFoundException("no statement with reference " + reference));
    }

    private static String plain(BigDecimal v) {
        return v.setScale(2, java.math.RoundingMode.HALF_EVEN).toPlainString();
    }

    private static String newReference() {
        StringBuilder b = new StringBuilder("ST-");
        for (int i = 0; i < 10; i++) {
            b.append(ALPHABET.charAt(RANDOM.nextInt(ALPHABET.length())));
        }
        return b.toString();
    }

    static String sha256(byte[] data) {
        try {
            return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(data));
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException(e);
        }
    }
}
