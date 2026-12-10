import type { Schemas } from "../api/client";
import { formatAmount, fromCents, toCents } from "../money";

type Denomination = Schemas["Denomination"];

const quantityOk = (q: string | undefined) => (q ?? "").trim() === "" || /^\d{1,8}$/.test((q ?? "").trim());

/** What a note-by-note count adds up to, in exact cents, and the lines to send. */
export function noteCount(notes: Denomination[], quantities: Record<string, string>) {
  const ok = notes.every((d) => quantityOk(quantities[d.value ?? ""]));
  let cents = 0n;
  const lines: { denomination: string; quantity: number }[] = [];
  for (const d of notes) {
    const q = (quantities[d.value ?? ""] ?? "").trim();
    if (q && quantityOk(q)) {
      cents += (toCents(d.value ?? "0") ?? 0n) * BigInt(q);
      lines.push({ denomination: d.value ?? "", quantity: Number(q) });
    }
  }
  return { ok, cents, lines, total: fromCents(cents) };
}

/** A grid of notes and coins with how many of each, their value and the total. */
export function NoteCountTable({ notes, quantities, onChange, caption, labelPrefix = "" }: {
  notes: Denomination[]; quantities: Record<string, string>; onChange: (q: Record<string, string>) => void;
  caption: string; labelPrefix?: string;
}) {
  const { cents } = noteCount(notes, quantities);
  return (
    <table className="count">
      <caption>{caption}</caption>
      <thead><tr><th>Note or coin</th><th className="num">How many</th><th className="num">Value</th></tr></thead>
      <tbody>{notes.map((d) => {
        const q = (quantities[d.value ?? ""] ?? "").trim();
        const name = `${formatAmount(d.value).replace(/\.00$/, "")} ${d.kind === "COIN" ? "coins" : "notes"}`;
        return (
          <tr key={d.value}>
            <td>{name}</td>
            <td className="num"><input aria-label={`${labelPrefix}${name}`} inputMode="numeric" size={8} value={quantities[d.value ?? ""] ?? ""}
              onChange={(e) => onChange({ ...quantities, [d.value ?? ""]: e.target.value })} /></td>
            <td className="num">{q && quantityOk(q) ? formatAmount(fromCents((toCents(d.value ?? "0") ?? 0n) * BigInt(q))) : ""}</td>
          </tr>
        );
      })}</tbody>
      <tfoot><tr><th>Counted cash</th><td /><td className="num" aria-label={`${labelPrefix}Counted cash total`}>{formatAmount(fromCents(cents))}</td></tr></tfoot>
    </table>
  );
}
