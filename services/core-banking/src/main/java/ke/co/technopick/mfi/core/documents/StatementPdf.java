package ke.co.technopick.mfi.core.documents;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.UncheckedIOException;
import java.math.BigDecimal;
import java.text.DecimalFormat;
import java.text.DecimalFormatSymbols;
import java.time.LocalDate;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import org.apache.pdfbox.pdmodel.PDDocument;
import org.apache.pdfbox.pdmodel.PDDocumentInformation;
import org.apache.pdfbox.pdmodel.PDPage;
import org.apache.pdfbox.pdmodel.PDPageContentStream;
import org.apache.pdfbox.pdmodel.common.PDRectangle;
import org.apache.pdfbox.pdmodel.font.PDType1Font;
import org.apache.pdfbox.pdmodel.font.Standard14Fonts;

/**
 * Lays out an account statement as an A4 PDF with the standard PDF fonts (ADR-0060). Amounts arrive as exact decimal
 * strings and are only formatted here; layout coordinates are the only floating-point numbers, and they never touch money.
 */
public final class StatementPdf {

    /** One statement line: amounts are plain decimal strings ("1234.50"), debit or credit null when absent. */
    public record Line(LocalDate date, String description, String debit, String credit, String balance) { }

    /** Everything printed on the statement. */
    public record Doc(String legalName, boolean testOnly, String reference, String issued, String memberName, String memberNumber,
                      String accountNumber, String productName, String branch, String currency, LocalDate from, LocalDate to,
                      String openingBalance, String totalDebits, String totalCredits, String closingBalance, List<Line> lines) { }

    public record Rendered(byte[] bytes, int pages) { }

    private static final DateTimeFormatter DAY = DateTimeFormatter.ofPattern("dd MMM yyyy", Locale.ENGLISH);

    private StatementPdf() {
    }

    private static final float W = PDRectangle.A4.getWidth();
    private static final float H = PDRectangle.A4.getHeight();
    private static final float M = 40;
    private static final float ROW = 13;
    private static final float SIZE = 8.5f;
    private static final float FIRST_TABLE_TOP = H - M - 200;
    private static final float NEXT_TABLE_TOP = H - M - 40;
    private static final float BOTTOM = M + 30;
    private static final float END_BLOCK = 3 * ROW;
    // column x positions: date, description (left); money out, money in, balance (right edges)
    private static final float X_DATE = M;
    private static final float X_DESC = M + 62;
    private static final float DESC_WIDTH = 225;
    private static final float R_OUT = M + 368;
    private static final float R_IN = M + 444;
    private static final float R_BAL = W - M;

    static List<List<Line>> paginate(List<Line> lines) {
        List<List<Line>> pages = new ArrayList<>();
        List<Line> current = new ArrayList<>();
        float y = FIRST_TABLE_TOP - 2 * ROW;   // the header row and the opening balance row
        for (Line l : lines) {
            if (y - ROW < BOTTOM) {
                pages.add(current);
                current = new ArrayList<>();
                y = NEXT_TABLE_TOP - ROW;
            }
            current.add(l);
            y -= ROW;
        }
        if (y - END_BLOCK < BOTTOM) {   // the closing lines need their own room
            pages.add(current);
            current = new ArrayList<>();
        }
        pages.add(current);
        return pages;
    }

    /** Draws the statement; returns the PDF and its page count. */
    public static Rendered render(Doc st) {
        String legalName = st.legalName();
        String reference = st.reference();
        List<List<Line>> pages = paginate(st.lines());
        try (PDDocument doc = new PDDocument(); ByteArrayOutputStream out = new ByteArrayOutputStream()) {
            PDType1Font regular = new PDType1Font(Standard14Fonts.FontName.HELVETICA);
            PDType1Font bold = new PDType1Font(Standard14Fonts.FontName.HELVETICA_BOLD);
            for (int p = 0; p < pages.size(); p++) {
                PDPage page = new PDPage(PDRectangle.A4);
                doc.addPage(page);
                try (PDPageContentStream cs = new PDPageContentStream(doc, page)) {
                    Pen pen = new Pen(cs);
                    float top;
                    if (p == 0) {
                        float y = H - M;
                        pen.text(bold, 14, M, y - 12, legalName);
                        pen.text(regular, 11, M, y - 28, "Savings account statement");
                        if (st.testOnly()) {
                            cs.setNonStrokingColor(0.75f, 0f, 0f);
                            pen.text(bold, 11, M + 220, y - 28, "TEST-ONLY - NOT A REAL STATEMENT");
                            cs.setNonStrokingColor(0f, 0f, 0f);
                        }
                        float ly = y - 52;
                        String[][] left = {
                            {"Member", st.memberName()}, {"Member number", st.memberNumber()},
                            {"Account", st.accountNumber()}, {"Product", st.productName()}, {"Branch", st.branch()}};
                        String[][] right = {
                            {"Period", st.from().format(DAY) + " to " + st.to().format(DAY)}, {"Currency", st.currency()},
                            {"Statement reference", reference}, {"Issued", st.issued()}};
                        for (int i = 0; i < left.length; i++) {
                            pen.text(bold, 9, M, ly - i * 13, left[i][0]);
                            pen.text(regular, 9, M + 85, ly - i * 13, left[i][1]);
                        }
                        for (int i = 0; i < right.length; i++) {
                            pen.text(bold, 9, M + 290, ly - i * 13, right[i][0]);
                            pen.text(regular, 9, M + 395, ly - i * 13, right[i][1]);
                        }
                        float sy = ly - 5 * 13 - 14;
                        String[][] summary = {{"Opening balance", st.openingBalance()}, {"Money out", st.totalDebits()},
                            {"Money in", st.totalCredits()}, {"Closing balance", st.closingBalance()}};
                        for (int i = 0; i < summary.length; i++) {
                            float x = M + i * 129;
                            pen.text(regular, 8, x, sy, summary[i][0]);
                            pen.text(bold, 11, x, sy - 14, money(summary[i][1]));
                        }
                        top = FIRST_TABLE_TOP;
                    } else {
                        pen.text(bold, 10, M, H - M - 12, legalName + " - statement " + reference + " (continued)");
                        top = NEXT_TABLE_TOP;
                    }
                    // table header
                    pen.text(bold, SIZE, X_DATE, top, "Date");
                    pen.text(bold, SIZE, X_DESC, top, "Description");
                    pen.right(bold, SIZE, R_OUT, top, "Money out");
                    pen.right(bold, SIZE, R_IN, top, "Money in");
                    pen.right(bold, SIZE, R_BAL, top, "Balance");
                    pen.line(M, top - 4, W - M, top - 4);
                    float y = top - ROW - 2;
                    if (p == 0) {
                        pen.text(regular, SIZE, X_DATE, y, st.from().format(DAY));
                        pen.text(regular, SIZE, X_DESC, y, "Opening balance");
                        pen.right(regular, SIZE, R_BAL, y, money(st.openingBalance()));
                        y -= ROW;
                    }
                    for (Line l : pages.get(p)) {
                        pen.text(regular, SIZE, X_DATE, y, l.date().format(DAY));
                        pen.text(regular, SIZE, X_DESC, y, pen.fit(regular, SIZE, l.description(), DESC_WIDTH));
                        if (l.debit() != null) {
                            pen.right(regular, SIZE, R_OUT, y, money(l.debit()));
                        }
                        if (l.credit() != null) {
                            pen.right(regular, SIZE, R_IN, y, money(l.credit()));
                        }
                        pen.right(regular, SIZE, R_BAL, y, money(l.balance()));
                        y -= ROW;
                    }
                    if (p == pages.size() - 1) {
                        pen.line(M, y + ROW - 4, W - M, y + ROW - 4);
                        pen.text(bold, SIZE, X_DESC, y - 2, "Closing balance");
                        pen.right(bold, SIZE, R_OUT, y - 2, money(st.totalDebits()));
                        pen.right(bold, SIZE, R_IN, y - 2, money(st.totalCredits()));
                        pen.right(bold, SIZE, R_BAL, y - 2, money(st.closingBalance()));
                        if (st.lines().isEmpty()) {
                            pen.text(regular, SIZE, X_DESC, y - ROW - 2, "No transactions in this period.");
                        }
                    }
                    // footer
                    pen.text(regular, 7.5f, M, M, "Reference " + reference + ". To check that this statement is genuine and "
                            + "unaltered, ask " + legalName + " to verify the reference or the file.");
                    pen.right(regular, 7.5f, W - M, M - 10, "Page " + (p + 1) + " of " + pages.size());
                }
            }
            PDDocumentInformation info = doc.getDocumentInformation();
            info.setTitle("Statement " + st.accountNumber() + " " + st.from() + " to " + st.to());
            info.setSubject(reference);
            info.setCreator("Technopick MFI core banking");
            doc.save(out);
            return new Rendered(out.toByteArray(), pages.size());
        } catch (IOException e) {
            throw new UncheckedIOException("statement could not be written", e);
        }
    }

    /** Draws text with the standard PDF fonts, replacing characters they cannot show. */
    private static final class Pen {
        private final PDPageContentStream cs;

        Pen(PDPageContentStream cs) {
            this.cs = cs;
        }

        void text(PDType1Font font, float size, float x, float y, String s) throws IOException {
            cs.beginText();
            cs.setFont(font, size);
            cs.newLineAtOffset(x, y);
            cs.showText(safe(font, s));
            cs.endText();
        }

        void right(PDType1Font font, float size, float rightEdge, float y, String s) throws IOException {
            String t = safe(font, s);
            text(font, size, rightEdge - font.getStringWidth(t) / 1000 * size, y, t);
        }

        void line(float x1, float y1, float x2, float y2) throws IOException {
            cs.setLineWidth(0.5f);
            cs.moveTo(x1, y1);
            cs.lineTo(x2, y2);
            cs.stroke();
        }

        String fit(PDType1Font font, float size, String s, float width) throws IOException {
            String t = safe(font, s);
            if (font.getStringWidth(t) / 1000 * size <= width) {
                return t;
            }
            while (!t.isEmpty() && font.getStringWidth(t + "...") / 1000 * size > width) {
                t = t.substring(0, t.length() - 1);
            }
            return t + "...";
        }

        static String safe(PDType1Font font, String s) {
            if (s == null) {
                return "";
            }
            StringBuilder b = new StringBuilder();
            s.codePoints().forEach(cp -> {
                String ch = new String(Character.toChars(cp));
                try {
                    font.encode(ch);
                    b.append(ch);
                } catch (IOException | IllegalArgumentException e) {
                    b.append('?');
                }
            });
            return b.toString();
        }
    }

    static String money(String plain) {
        DecimalFormat f = new DecimalFormat("#,##0.00", DecimalFormatSymbols.getInstance(Locale.ENGLISH));
        return f.format(new BigDecimal(plain));
    }

}
