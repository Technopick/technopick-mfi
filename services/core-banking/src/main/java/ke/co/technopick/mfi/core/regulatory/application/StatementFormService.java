package ke.co.technopick.mfi.core.regulatory.application;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.function.Function;
import ke.co.technopick.mfi.core.common.NotFoundException;
import ke.co.technopick.mfi.core.tenancy.persistence.TenantSession;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * Grouped financial statements with comparatives in the SASRA layout (LN 95/2010 Reg 52(3); ADR-0064): Form 6
 * statement of financial position, Form 7 statement of comprehensive income and Form 8 other disclosures, each for
 * a closed day and the same day a year earlier. Ledger accounts are mapped to the forms' lines by finance.
 * <p>
 * The figures are on a <em>pre-closing</em> basis: the year-end closing entry of the year being reported is left
 * out, so income and expenses show the year's activity and Form 6 shows "current year's surplus" (13.2) apart from
 * prior years' retained earnings (13.1). Earlier years' closing entries stay in.
 */
@Service
public class StatementFormService {

    public record FormAccount(String accountCode, String name, String current, String prior) { }

    /** One row as printed: a heading, a line accounts are mapped to, a group of lines, or a computed total. */
    public record FormRow(String ref, String label, String kind, int level, String current, String prior, String currentThousands,
                          String priorThousands, List<FormAccount> accounts) { }

    public record UnmappedAccount(String accountCode, String name, String accountClass, String current, String prior) { }

    public record StatementForm(String form, String title, String currency, LocalDate asOf, LocalDate priorAsOf, LocalDate from,
                                LocalDate priorFrom, List<FormRow> rows, List<UnmappedAccount> unmapped, Boolean balanced,
                                List<String> notes) { }

    public record FormLineView(String lineRef, String form, String ref, String label, List<String> accountClasses,
                                    List<FormMappedAccount> accounts) { }

    public record FormMappedAccount(String accountCode, String name, String mappedBy, OffsetDateTime mappedAt) { }

    public record StatementMappingView(List<FormLineView> lines, List<UnmappedAccount> unmapped) { }

    public record StatementMappingChange(String accountCode, String lineRef) { }

    private record Leaf(String lineRef, String ref, String label, boolean debitPositive, String form) { }

    private record Account(String code, String name, String accountClass) { }

    private final JdbcClient jdbc;
    private final TenantSession session;
    private final PrudentialReturnService prudential;
    private final DepositReturnService deposits;
    private final DisclosureRegisterService registers;

    public StatementFormService(JdbcClient jdbc, TenantSession session, PrudentialReturnService prudential, DepositReturnService deposits,
                                DisclosureRegisterService registers) {
        this.jdbc = jdbc;
        this.session = session;
        this.prudential = prudential;
        this.deposits = deposits;
        this.registers = registers;
    }

    // ------------------------------------------------------------------ Form 6

    @Transactional(readOnly = true)
    public StatementForm financialPosition(UUID tenantId, LocalDate asOf) {
        session.bind(tenantId);
        return financialPosition(deposits.requireClosed(asOf));
    }

    StatementForm financialPosition(LocalDate d) {
        LocalDate p = d.minusYears(1);
        Map<String, BigDecimal> cur = balances(d);
        Map<String, BigDecimal> pri = balances(p);
        Values v = new Values("FORM6", cur, pri);
        BigDecimal[] surplus = {yearResult(d), yearResult(p)};
        v.put("13.2", surplus);
        List<FormRow> rows = new ArrayList<>();
        rows.add(heading("Assets"));
        v.group(rows, "1", "Cash and cash equivalent", "1.1", "1.2");
        v.leaf(rows, "2", 1);
        v.group(rows, "3", "Financial investments", "3.1", "3.2", "3.3");
        v.group(rows, "4", "Net loan portfolio", "4.1", "4.2");
        v.group(rows, "5", "Accounts receivables", "5.1", "5.2", "5.3");
        v.group(rows, "6", "Property and equipment", "6.1", "6.2", "6.3", "6.4", "6.5");
        BigDecimal[] assets = v.total(rows, "", "Total assets", "1", "2", "3", "4", "5", "6");
        rows.add(heading("Liabilities"));
        v.leaf(rows, "7", 1);
        v.leaf(rows, "8", 1);
        v.leaf(rows, "9", 1);
        v.group(rows, "10", "Accounts payable and other liabilities", "10.1", "10.2", "10.3", "10.4", "10.5", "10.6");
        BigDecimal[] liabilities = v.total(rows, "", "Total liabilities", "7", "8", "9", "10");
        rows.add(heading("Equity"));
        v.leaf(rows, "11", 1);
        v.leaf(rows, "12", 1);
        v.groupWith(rows, "13", "Retained earnings", "13.1", new String[] {"13.2", "Current year's surplus (pre-closing)"});
        v.group(rows, "14", "Other equity accounts", "14.1", "14.2", "14.3", "14.4", "14.5");
        BigDecimal[] equity = v.total(rows, "", "Total equity", "11", "12", "13", "14");
        BigDecimal[] right = {liabilities[0].add(equity[0]), liabilities[1].add(equity[1])};
        rows.add(row("", "Total liabilities and equity", "TOTAL", 0, right, List.of()));
        List<UnmappedAccount> unmapped = unmapped(cur, pri, List.of("ASSET", "LIABILITY", "EQUITY"));
        boolean balanced = assets[0].compareTo(right[0]) == 0 && assets[1].compareTo(right[1]) == 0;
        List<String> notes = new ArrayList<>();
        notes.add("Pre-closing: the closing entry of the year being reported is left out; 13.2 is that year's surplus to date.");
        if (!unmapped.isEmpty()) {
            notes.add(unmapped.size() + " balance-sheet account(s) with a balance are not mapped to a line, so the form may not balance.");
        }
        if (!balanced) {
            notes.add("Total assets differ from total liabilities and equity by " + m(assets[0].subtract(right[0])) + " (current) and "
                + m(assets[1].subtract(right[1])) + " (prior).");
        }
        return new StatementForm("Form 6", "Statement of financial position", currency(), d, p, null, null, rows, unmapped, balanced, notes);
    }

    // ------------------------------------------------------------------ Form 7

    @Transactional(readOnly = true)
    public StatementForm comprehensiveIncome(UUID tenantId, LocalDate asOf) {
        session.bind(tenantId);
        return comprehensiveIncome(deposits.requireClosed(asOf));
    }

    StatementForm comprehensiveIncome(LocalDate d) {
        LocalDate p = d.minusYears(1);
        LocalDate from = d.withDayOfYear(1);
        LocalDate priorFrom = p.withDayOfYear(1);
        Map<String, BigDecimal> cur = activity(from, d);
        Map<String, BigDecimal> pri = activity(priorFrom, p);
        Values v = new Values("FORM7", cur, pri);
        BigDecimal[] two = v.sum("2.1", "2.2");
        BigDecimal[] three = v.sum("3.1", "3.2", "3.3", "3.4");
        BigDecimal[] one = add(two, three);
        v.put("1", one);
        List<FormRow> rows = new ArrayList<>();
        rows.add(row("1", "Financial income", "TOTAL", 0, one, List.of()));
        v.group(rows, "2", "Financial income from loan portfolio", "2.1", "2.2");
        v.group(rows, "3", "Financial income from investments", "3.1", "3.2", "3.3", "3.4");
        BigDecimal[] four = v.group(rows, "4", "Financial expense", "4.1", "4.2", "4.3", "4.4", "4.5", "4.6", "4.7");
        BigDecimal[] five = sub(one, four);
        rows.add(row("5", "Net financial income/(loss)", "TOTAL", 0, five, List.of()));
        BigDecimal[] six = v.group(rows, "6", "Allowance for loan loss", "6.1", "6.2");
        BigDecimal[] seven = v.group(rows, "7", "Operating expenses", "7.1", "7.2", "7.3", "7.4", "7.5");
        BigDecimal[] eight = sub(sub(five, six), seven);
        rows.add(row("8", "Net operating income", "TOTAL", 0, eight, List.of()));
        BigDecimal[] nineIncome = v.sum("9.1");
        BigDecimal[] nineExpense = v.sum("9.2");
        BigDecimal[] nine = sub(nineIncome, nineExpense);
        rows.add(row("9", "Net non-operating income/(expense)", "GROUP", 0, nine, List.of()));
        v.leaf(rows, "9.1", 1);
        v.leaf(rows, "9.2", 1);
        BigDecimal[] ten = add(eight, nine);
        rows.add(row("10", "Net income (before taxes and donations)", "TOTAL", 0, ten, List.of()));
        BigDecimal[] eleven = v.group(rows, "11", "Taxes", "11.1", "11.2");
        BigDecimal[] twelve = sub(ten, eleven);
        rows.add(row("12", "Net income (after taxes and before donations)", "TOTAL", 0, twelve, List.of()));
        BigDecimal[] thirteen = v.group(rows, "13", "Donations", "13.1", "13.2");
        BigDecimal[] fourteen = add(twelve, thirteen);
        rows.add(row("14", "Net income (after taxes and donations)", "TOTAL", 0, fourteen, List.of()));
        BigDecimal[] ledger = {yearResult(d), yearResult(p)};
        List<UnmappedAccount> unmapped = unmapped(cur, pri, List.of("INCOME", "EXPENSE"));
        boolean agrees = fourteen[0].compareTo(ledger[0]) == 0 && fourteen[1].compareTo(ledger[1]) == 0;
        List<String> notes = new ArrayList<>();
        notes.add("Year to date from " + from + " (prior year from " + priorFrom + "), before the year-end closing entry.");
        if (!agrees) {
            notes.add("Line 14 differs from the ledger's net income (" + m(ledger[0]) + " current, " + m(ledger[1])
                + " prior): map the income and expense accounts listed as not mapped.");
        }
        return new StatementForm("Form 7", "Statement of comprehensive income", currency(), d, p, from, priorFrom, rows, unmapped, agrees,
                notes);
    }

    // ------------------------------------------------------------------ Form 8

    @Transactional(readOnly = true)
    public StatementForm otherDisclosures(UUID tenantId, LocalDate asOf) {
        session.bind(tenantId);
        return disclosuresAt(tenantId, deposits.requireClosed(asOf));
    }

    StatementForm disclosuresAt(UUID tenantId, LocalDate d) {
        LocalDate p = d.minusYears(1);
        PrudentialReturnService.PrudentialReturn c = prudential.prudentialReturn(tenantId, d);
        PrudentialReturnService.PrudentialReturn q = prudential.prudentialReturn(tenantId, p);
        List<FormRow> rows = new ArrayList<>();
        Function<PrudentialReturnService.PrudentialReturn, BigDecimal[]> npl = r -> {
            BigDecimal gross = dec(r.classification().nonPerformingLoans());
            BigDecimal suspense = dec(r.classification().interestInSuspense());
            BigDecimal allowance = dec(r.classification().allowanceHeld().amount());
            return new BigDecimal[] {gross, suspense, gross.subtract(suspense), allowance, gross.subtract(suspense).subtract(allowance)};
        };
        BigDecimal[] nc = npl.apply(c);
        BigDecimal[] nq = npl.apply(q);
        rows.add(heading("1 Non-performing loans and advances"));
        String[][] nplLines = {{"1.1", "Gross non-performing loans"}, {"1.2", "Interest in suspense"},
            {"1.3", "Total non-performing loans (1.1 less 1.2)"}, {"1.4", "Allowance for loan loss"}, {"1.5", "Net non-performing loans"}};
        for (int i = 0; i < nplLines.length; i++) {
            rows.add(row(nplLines[i][0], nplLines[i][1], i == 2 || i == 4 ? "TOTAL" : "LINE", 1, new BigDecimal[] {nc[i], nq[i]}, List.of()));
        }
        // parts 2 and 3 from the insider and off-balance-sheet registers (ADR-0076)
        BigDecimal[] ic = registers.insiderLoans(tenantId, d);
        BigDecimal[] iq = registers.insiderLoans(tenantId, p);
        rows.add(heading("2 Insider loans and advances"));
        rows.add(row("2.1", "Directors", "LINE", 1, new BigDecimal[] {ic[0], iq[0]}, List.of()));
        rows.add(row("2.2", "Employees", "LINE", 1, new BigDecimal[] {ic[1], iq[1]}, List.of()));
        rows.add(row("2.3", "Total insider loans, advances and other facilities", "TOTAL", 1,
                new BigDecimal[] {ic[0].add(ic[1]), iq[0].add(iq[1])}, List.of()));
        String ccy = currency();
        BigDecimal[] oc = registers.offBalance(tenantId, d, ccy);
        BigDecimal[] oq = registers.offBalance(tenantId, p, ccy);
        rows.add(heading("3 Off-balance sheet items"));
        rows.add(row("3.1", "Guarantees and commitments", "LINE", 1, new BigDecimal[] {oc[0], oq[0]}, List.of()));
        rows.add(row("3.2", "Other contingent liabilities", "LINE", 1, new BigDecimal[] {oc[1], oq[1]}, List.of()));
        rows.add(row("3.3", "Total contingent liabilities", "TOTAL", 1, new BigDecimal[] {oc[0].add(oc[1]), oq[0].add(oq[1])}, List.of()));
        rows.add(heading("4 Capital strength"));
        rows.add(row("4.1", "Core capital", "LINE", 1, new BigDecimal[] {dec(c.capital().coreCapital()), dec(q.capital().coreCapital())}, List.of()));
        rows.add(row("4.2", "Institutional capital", "LINE", 1,
                new BigDecimal[] {dec(c.capital().institutionalCapital()), dec(q.capital().institutionalCapital())}, List.of()));
        int n = 3;
        for (String code : List.of("CORE_TO_ASSETS", "INSTITUTIONAL_TO_ASSETS", "CORE_TO_DEPOSITS")) {
            n = ratio(rows, "4.", n, label(code), check(c.capital().checks(), code), check(q.capital().checks(), code));
        }
        rows.add(heading("5 Liquidity"));
        ratio(rows, "5.", 1, "Liquidity ratio", check(c.liquidity().checks(), "LIQUIDITY"), check(q.liquidity().checks(), "LIQUIDITY"));
        rows.add(heading("6 Investments"));
        ratio(rows, "6.", 1, "Land and buildings/total assets", limit(c, "LAND_TO_ASSETS"), limit(q, "LAND_TO_ASSETS"));
        BigDecimal[] investToAssets = {pct(dec(c.investments().financialInvestments()), dec(c.investments().totalAssets())),
            pct(dec(q.investments().financialInvestments()), dec(q.investments().totalAssets()))};
        rows.add(pctRow("6.4", "Financial investments/total assets", investToAssets));
        rows.add(new FormRow("6.5", "Minimum statutory ratio", "LINE", 1, null, null, null, null, List.of()));
        rows.add(new FormRow("6.6", "Excess/(deficiency)", "LINE", 1, null, null, null, null, List.of()));
        List<String> notes = new ArrayList<>();
        notes.add("Part 2 is the outstanding principal, at each date's end of day, of loans to members confirmed as directors or "
                + "employees on that date (a member who is both counts as a director); part 3 is the confirmed off-balance-sheet items "
                + "open on that date (Insiders and contingencies page).");
        int[] counts = registers.registerCounts();
        if (counts[0] == 0) {
            notes.add("No insiders are registered: register the directors and employees before submitting, or part 2 shows no "
                    + "insider loans.");
        }
        if (counts[1] + counts[2] > 0) {
            notes.add(counts[1] + " insider entr" + (counts[1] == 1 ? "y" : "ies") + " and " + counts[2] + " off-balance-sheet item"
                    + (counts[2] == 1 ? "" : "s") + " wait for confirmation and are not counted.");
        }
        notes.add("Ratios are percentages; 6.5 and 6.6 are blank on the official form.");
        return new StatementForm("Form 8", "Other disclosures", ccy, d, p, null, null, rows, List.of(), null, notes);
    }

    // ------------------------------------------------------------------ mapping

    @Transactional(readOnly = true)
    public StatementMappingView mapping(UUID tenantId) {
        session.bind(tenantId);
        Map<String, List<FormMappedAccount>> byLine = new HashMap<>();
        jdbc.sql("""
                SELECT m.line_ref, m.account_code, a.name, m.mapped_by, m.mapped_at FROM ledger.statement_mapping m
                  JOIN ledger.gl_account a ON a.tenant_id = m.tenant_id AND a.account_code = m.account_code ORDER BY m.account_code
                """).query((rs, i) -> byLine.computeIfAbsent(rs.getString(1), k -> new ArrayList<>())
                    .add(new FormMappedAccount(rs.getString(2), rs.getString(3), rs.getString(4), rs.getObject(5, OffsetDateTime.class))))
            .list();
        List<FormLineView> lines = jdbc.sql("""
                SELECT line_ref, form, ref, label, array_to_string(account_classes, ',') FROM ledger.statement_line ORDER BY form, sort_order
                """).query((rs, i) -> new FormLineView(rs.getString(1), rs.getString(2), rs.getString(3), rs.getString(4),
                    List.of(rs.getString(5).split(",")), byLine.getOrDefault(rs.getString(1), List.of())))
            .list();
        List<UnmappedAccount> unmapped = jdbc.sql("""
                SELECT a.account_code, a.name, a.account_class FROM ledger.gl_account a
                 WHERE NOT EXISTS (SELECT 1 FROM ledger.statement_mapping m WHERE m.tenant_id = a.tenant_id AND m.account_code = a.account_code)
                 ORDER BY a.account_code
                """).query((rs, i) -> new UnmappedAccount(rs.getString(1), rs.getString(2), rs.getString(3), null, null)).list();
        return new StatementMappingView(lines, unmapped);
    }

    @Transactional
    public StatementMappingView changeMapping(UUID tenantId, List<StatementMappingChange> changes, String actor) {
        session.bind(tenantId);
        if (changes == null || changes.isEmpty() || changes.size() > 500) {
            throw new IllegalArgumentException("between 1 and 500 changes");
        }
        for (StatementMappingChange c : changes) {
            if (c == null || c.accountCode() == null || c.accountCode().isBlank()) {
                throw new IllegalArgumentException("each change names an account");
            }
            String code = c.accountCode().strip();
            if (!jdbc.sql("SELECT EXISTS (SELECT 1 FROM ledger.gl_account WHERE account_code = :a)").param("a", code)
                .query(Boolean.class).single()) {
                throw new NotFoundException("account " + code + " not found");
            }
            if (c.lineRef() == null || c.lineRef().isBlank()) {
                jdbc.sql("DELETE FROM ledger.statement_mapping WHERE account_code = :a").param("a", code).update();
                continue;
            }
            String line = c.lineRef().strip();
            record Line(String classes) { }
            Line l = jdbc.sql("SELECT array_to_string(account_classes, ',') FROM ledger.statement_line WHERE line_ref = :l").param("l", line)
                .query((rs, i) -> new Line(rs.getString(1))).optional()
                .orElseThrow(() -> new IllegalArgumentException("unknown statement line " + line));
            String cls = jdbc.sql("SELECT account_class FROM ledger.gl_account WHERE account_code = :a").param("a", code).query(String.class).single();
            if (!List.of(l.classes().split(",")).contains(cls)) {
                throw new IllegalArgumentException(code + " is a " + cls + " account; line " + line + " takes " + l.classes().replace(",", " or "));
            }
            jdbc.sql("""
                    INSERT INTO ledger.statement_mapping (tenant_id, account_code, line_ref, mapped_by)
                    VALUES (tenancy.current_tenant(), :a, :l, :actor)
                    ON CONFLICT (tenant_id, account_code) DO UPDATE SET line_ref = EXCLUDED.line_ref, mapped_by = EXCLUDED.mapped_by,
                        mapped_at = clock_timestamp()
                    """).param("a", code).param("l", line).param("actor", actor).update();
        }
        return mapping(tenantId);
    }

    // ------------------------------------------------------------------ figures

    /** Debit-positive balances at the end of {@code d}, leaving out the closing entry of {@code d}'s year. */
    private Map<String, BigDecimal> balances(LocalDate d) {
        Map<String, BigDecimal> out = new LinkedHashMap<>();
        jdbc.sql("""
                SELECT l.account_code, sum(CASE l.side WHEN 'D' THEN l.amount ELSE -l.amount END)
                  FROM ledger.journal_line l
                  JOIN ledger.journal_entry e ON e.tenant_id = l.tenant_id AND e.entry_id = l.entry_id
                  JOIN ledger.gl_account a ON a.tenant_id = l.tenant_id AND a.account_code = l.account_code
                 WHERE e.business_date <= :d AND a.currency = (SELECT base_currency FROM tenancy.tenant)
                   AND NOT (e.source = 'YEAR_END' AND e.business_date >= :jan1)
                 GROUP BY l.account_code
                """).param("d", d).param("jan1", d.withDayOfYear(1))
            .query((rs, i) -> out.put(rs.getString(1), rs.getBigDecimal(2))).list();
        return out;
    }

    /** Debit-positive movements of income and expense accounts from {@code from} to {@code to}, without closing entries. */
    private Map<String, BigDecimal> activity(LocalDate from, LocalDate to) {
        Map<String, BigDecimal> out = new LinkedHashMap<>();
        jdbc.sql("""
                SELECT l.account_code, sum(CASE l.side WHEN 'D' THEN l.amount ELSE -l.amount END)
                  FROM ledger.journal_line l
                  JOIN ledger.journal_entry e ON e.tenant_id = l.tenant_id AND e.entry_id = l.entry_id
                  JOIN ledger.gl_account a ON a.tenant_id = l.tenant_id AND a.account_code = l.account_code
                 WHERE e.business_date BETWEEN :f AND :t AND a.account_class IN ('INCOME', 'EXPENSE')
                   AND a.currency = (SELECT base_currency FROM tenancy.tenant) AND e.source <> 'YEAR_END'
                 GROUP BY l.account_code
                """).param("f", from).param("t", to)
            .query((rs, i) -> out.put(rs.getString(1), rs.getBigDecimal(2))).list();
        return out;
    }

    /** Income less expenses from 1 January of {@code d}'s year to {@code d}, without the closing entry. */
    private BigDecimal yearResult(LocalDate d) {
        return jdbc.sql("""
                SELECT COALESCE(sum(CASE l.side WHEN 'C' THEN l.amount ELSE -l.amount END), 0)
                  FROM ledger.journal_line l
                  JOIN ledger.journal_entry e ON e.tenant_id = l.tenant_id AND e.entry_id = l.entry_id
                  JOIN ledger.gl_account a ON a.tenant_id = l.tenant_id AND a.account_code = l.account_code
                 WHERE e.business_date BETWEEN :f AND :t AND a.account_class IN ('INCOME', 'EXPENSE')
                   AND a.currency = (SELECT base_currency FROM tenancy.tenant) AND e.source <> 'YEAR_END'
                """).param("f", d.withDayOfYear(1)).param("t", d).query(BigDecimal.class).single();
    }

    private List<UnmappedAccount> unmapped(Map<String, BigDecimal> cur, Map<String, BigDecimal> pri, List<String> classes) {
        List<UnmappedAccount> out = new ArrayList<>();
        jdbc.sql("""
                SELECT a.account_code, a.name, a.account_class FROM ledger.gl_account a
                 WHERE NOT EXISTS (SELECT 1 FROM ledger.statement_mapping m WHERE m.tenant_id = a.tenant_id AND m.account_code = a.account_code)
                 ORDER BY a.account_code
                """).query((rs, i) -> new Account(rs.getString(1), rs.getString(2), rs.getString(3))).list().forEach(a -> {
                    BigDecimal c = cur.getOrDefault(a.code(), BigDecimal.ZERO);
                    BigDecimal p = pri.getOrDefault(a.code(), BigDecimal.ZERO);
                    if (classes.contains(a.accountClass()) && (c.signum() != 0 || p.signum() != 0)) {
                        boolean debit = "ASSET".equals(a.accountClass()) || "EXPENSE".equals(a.accountClass());
                        out.add(new UnmappedAccount(a.code(), a.name(), a.accountClass(), m(debit ? c : c.negate()), m(debit ? p : p.negate())));
                    }
                });
        return out;
    }

    /** Line values of one form, built from the mapping; groups and totals are added as rows are written. */
    private final class Values {
        private final Map<String, Leaf> leaves = new HashMap<>();
        private final Map<String, BigDecimal[]> values = new HashMap<>();
        private final Map<String, List<FormAccount>> accounts = new HashMap<>();

        Values(String form, Map<String, BigDecimal> cur, Map<String, BigDecimal> pri) {
            jdbc.sql("SELECT line_ref, ref, label, debit_positive, form FROM ledger.statement_line WHERE form = :f").param("f", form)
                .query((rs, i) -> leaves.put(rs.getString(2), new Leaf(rs.getString(1), rs.getString(2), rs.getString(3), rs.getBoolean(4),
                        rs.getString(5)))).list();
            for (Leaf l : leaves.values()) {
                values.put(l.ref(), new BigDecimal[] {BigDecimal.ZERO, BigDecimal.ZERO});
                accounts.put(l.ref(), new ArrayList<>());
            }
            jdbc.sql("""
                    SELECT m.account_code, a.name, s.ref FROM ledger.statement_mapping m
                      JOIN ledger.statement_line s ON s.line_ref = m.line_ref
                      JOIN ledger.gl_account a ON a.tenant_id = m.tenant_id AND a.account_code = m.account_code
                     WHERE s.form = :f ORDER BY m.account_code
                    """).param("f", form).query((rs, i) -> {
                        String ref = rs.getString(3);
                        int sign = leaves.get(ref).debitPositive() ? 1 : -1;
                        BigDecimal c = cur.getOrDefault(rs.getString(1), BigDecimal.ZERO).multiply(BigDecimal.valueOf(sign));
                        BigDecimal p = pri.getOrDefault(rs.getString(1), BigDecimal.ZERO).multiply(BigDecimal.valueOf(sign));
                        BigDecimal[] v = values.get(ref);
                        v[0] = v[0].add(c);
                        v[1] = v[1].add(p);
                        if (c.signum() != 0 || p.signum() != 0) {
                            accounts.get(ref).add(new FormAccount(rs.getString(1), rs.getString(2), m(c), m(p)));
                        }
                        return null;
                    }).list();
        }

        void put(String ref, BigDecimal[] v) {
            values.put(ref, v);
        }

        BigDecimal[] get(String ref) {
            return values.getOrDefault(ref, new BigDecimal[] {BigDecimal.ZERO, BigDecimal.ZERO});
        }

        BigDecimal[] sum(String... refs) {
            BigDecimal[] s = {BigDecimal.ZERO, BigDecimal.ZERO};
            for (String r : refs) {
                s = add(s, get(r));
            }
            return s;
        }

        void leaf(List<FormRow> rows, String ref, int level) {
            Leaf l = leaves.get(ref);
            rows.add(row(ref, l.label(), "LINE", level, get(ref), accounts.getOrDefault(ref, List.of())));
        }

        BigDecimal[] group(List<FormRow> rows, String ref, String label, String... children) {
            BigDecimal[] s = sum(children);
            values.put(ref, s);
            rows.add(row(ref, label, "GROUP", 0, s, List.of()));
            for (String c : children) {
                leaf(rows, c, 1);
            }
            return s;
        }

        /** A group with one computed child (its ref and label) after the mapped ones. */
        void groupWith(List<FormRow> rows, String ref, String label, String child, String[] computed) {
            BigDecimal[] s = add(get(child), get(computed[0]));
            values.put(ref, s);
            rows.add(row(ref, label, "GROUP", 0, s, List.of()));
            leaf(rows, child, 1);
            rows.add(row(computed[0], computed[1], "COMPUTED", 1, get(computed[0]), List.of()));
        }

        BigDecimal[] total(List<FormRow> rows, String ref, String label, String... parts) {
            BigDecimal[] s = sum(parts);
            rows.add(row(ref, label, "TOTAL", 0, s, List.of()));
            return s;
        }
    }

    private static FormRow row(String ref, String label, String kind, int level, BigDecimal[] v, List<FormAccount> accounts) {
        return new FormRow(ref, label, kind, level, m(v[0]), m(v[1]), thousands(v[0]), thousands(v[1]), accounts);
    }

    private static FormRow heading(String label) {
        return new FormRow("", label, "HEADING", 0, null, null, null, null, List.of());
    }

    private static FormRow pctRow(String ref, String label, BigDecimal[] v) {
        return new FormRow(ref, label + " (%)", "RATIO", 1, v[0] == null ? null : v[0].toPlainString(), v[1] == null ? null : v[1].toPlainString(),
                null, null, List.of());
    }

    /** Ratio, minimum (or limit) and excess rows, numbered from {@code n}; returns the next number. */
    private static int ratio(List<FormRow> rows, String prefix, int n, String label, String[] cur, String[] pri) {
        rows.add(new FormRow(prefix + n, label + " (%)", "RATIO", 1, cur[0], pri[0], null, null, List.of()));
        rows.add(new FormRow(prefix + (n + 1), "Minimum statutory ratio (%)", "RATIO", 1, cur[1], pri[1], null, null, List.of()));
        rows.add(new FormRow(prefix + (n + 2), "Excess/(deficiency) (%)", "RATIO", 1, cur[2], pri[2], null, null, List.of()));
        return n + 3;
    }

    private static String[] check(List<PrudentialReturnService.RatioCheck> checks, String code) {
        return checks.stream().filter(c -> c.code().equals(code)).findFirst()
            .map(c -> new String[] {c.valuePct(), c.minimum(),
                c.valuePct() == null ? null : new BigDecimal(c.valuePct()).subtract(new BigDecimal(c.minimum())).toPlainString()})
            .orElse(new String[3]);
    }

    private static String[] limit(PrudentialReturnService.PrudentialReturn r, String code) {
        return r.investments().checks().stream().filter(c -> c.code().equals(code)).findFirst()
            .map(c -> new String[] {c.valuePct(), c.limitPct(), c.excessPct()})
            .orElse(new String[3]);
    }

    private static String label(String code) {
        return switch (code) {
            case "CORE_TO_ASSETS" -> "Core capital to total assets ratio";
            case "INSTITUTIONAL_TO_ASSETS" -> "Institutional capital to total assets ratio";
            default -> "Core capital/deposit liabilities ratio";
        };
    }

    private String currency() {
        return jdbc.sql("SELECT base_currency FROM tenancy.tenant").query(String.class).single();
    }

    private static BigDecimal pct(BigDecimal num, BigDecimal den) {
        return den.signum() == 0 ? null : num.multiply(BigDecimal.valueOf(100)).divide(den, 2, RoundingMode.HALF_UP);
    }

    private static BigDecimal[] add(BigDecimal[] a, BigDecimal[] b) {
        return new BigDecimal[] {a[0].add(b[0]), a[1].add(b[1])};
    }

    private static BigDecimal[] sub(BigDecimal[] a, BigDecimal[] b) {
        return new BigDecimal[] {a[0].subtract(b[0]), a[1].subtract(b[1])};
    }

    private static BigDecimal dec(String s) {
        return s == null ? BigDecimal.ZERO : new BigDecimal(s);
    }

    private static String m(BigDecimal v) {
        return v.setScale(2, RoundingMode.HALF_UP).toPlainString();
    }

    /** KSh '000, as the forms print amounts. */
    private static String thousands(BigDecimal v) {
        return v.movePointLeft(3).setScale(0, RoundingMode.HALF_UP).toPlainString();
    }
}
