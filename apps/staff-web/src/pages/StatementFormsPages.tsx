import { useState } from "react";
import { Link, useSearchParams } from "react-router";
import { useApi } from "../api/ApiContext";
import type { Schemas } from "../api/client";
import { useAuth } from "../auth/AuthContext";
import { hasAnyRole } from "../auth/session";
import { downloadCsv, type Cell } from "../csv";
import { Empty, Loading, ProblemBox, Section } from "../components/ui";
import { useAction, useLoad } from "../hooks";
import { formatAmount } from "../money";

type StatementForm = Schemas["StatementForm"];
type FormRow = Schemas["FormRow"];
type MappingView = Schemas["StatementMappingView"];

const BASE = "/api/v1/regulatory";
const FORMS: Record<string, { path: string; label: string }> = {
  "6": { path: "financial-position", label: "Form 6 - Statement of financial position" },
  "7": { path: "comprehensive-income", label: "Form 7 - Statement of comprehensive income" },
  "8": { path: "other-disclosures", label: "Form 8 - Other disclosures" },
};

function cell(r: FormRow, v: string | null | undefined, thousands: boolean, k: string | null | undefined) {
  if (v == null) return "";
  if (r.kind === "RATIO") return v;
  return thousands ? (k ?? "") : formatAmount(v);
}

/** SASRA Forms 6, 7 and 8 with the prior year beside the current one (ADR-0064). */
export function StatementFormsPage() {
  const [params, setParams] = useSearchParams();
  const requested = params.get("form") ?? "6";
  const form = requested in FORMS ? requested : "6";
  const current = FORMS[form] ?? { path: "financial-position", label: "" };
  const [asOf, setAsOf] = useState(params.get("asOf") ?? "");
  const [thousands, setThousands] = useState(true);
  const q = params.get("asOf") ? `?asOf=${params.get("asOf")}` : "";
  const ret = useLoad<StatementForm>(`${BASE}/forms/${current.path}${q}`);
  const f = ret.data;
  const { session } = useAuth();

  function show(nextForm: string, date: string) {
    const next = new URLSearchParams({ form: nextForm });
    if (date) next.set("asOf", date);
    setParams(next);
  }

  function csv(x: StatementForm) {
    downloadCsv(`${(x.form ?? "form").toLowerCase().replace(" ", "")}-${x.asOf}.csv`, [
      ["Ref No.", "Line", `Current year (${x.asOf})`, `Prior year (${x.priorAsOf})`, "Current KSh '000", "Prior KSh '000"],
      ...(x.rows ?? []).map((r): Cell[] => [r.ref, r.label, r.current, r.prior, r.currentThousands, r.priorThousands]),
    ]);
  }

  return (
    <>
      <p><Link to="/regulatory/returns">SASRA returns register</Link>
        {hasAnyRole(session, "FINANCE") && <> · <Link to="/regulatory/statement-mapping">Map accounts to the forms</Link></>}</p>
      <h1>Financial statements (SASRA Forms 6 to 8)</h1>
      <div className="tabs" role="tablist">
        {Object.entries(FORMS).map(([k, v]) => (
          <button key={k} type="button" role="tab" aria-selected={form === k} className={form === k ? "" : "secondary"}
            onClick={() => show(k, params.get("asOf") ?? "")}>{v.label}</button>
        ))}
      </div>
      <form className="search" onSubmit={(e) => { e.preventDefault(); show(form, asOf); }}>
        <label>As at (a closed day; 31 December for the annual forms)<input type="date" value={asOf} onChange={(e) => setAsOf(e.target.value)} /></label>
        <label className="check"><input type="checkbox" checked={thousands} onChange={(e) => setThousands(e.target.checked)} /> In KSh &apos;000</label>
        <button type="submit">Show</button>
      </form>
      <ProblemBox problem={ret.error} />
      {ret.loading && !f ? <Loading /> : f && (
        <Section title={`${f.form} - ${f.title}`}>
          {(f.notes ?? []).map((n) => <p key={n} className={f.balanced === false ? "warning" : "muted small"}>{n}</p>)}
          <p><button type="button" className="secondary" onClick={() => csv(f)}>Download CSV</button></p>
          <table>
            <thead><tr><th>Ref</th><th>Line</th><th className="num">Current year ({f.from ? `${f.from} to ` : ""}{f.asOf})</th>
              <th className="num">Prior year ({f.priorFrom ? `${f.priorFrom} to ` : ""}{f.priorAsOf})</th></tr></thead>
            <tbody>{(f.rows ?? []).map((r, i) => (
              <tr key={`${r.ref}-${i}`} className={r.kind === "TOTAL" || r.kind === "HEADING" ? "strong" : ""}>
                <td>{r.ref}</td>
                <td style={{ paddingLeft: `${(r.level ?? 0) * 1.5}em` }}>{r.kind === "TOTAL" || r.kind === "HEADING" ? <strong>{r.label}</strong> : r.label}
                  {(r.accounts ?? []).map((a) => <div key={a.accountCode} className="muted small">
                    <Link to={`/ledger/accounts/${encodeURIComponent(a.accountCode ?? "")}`}>{a.accountCode}</Link> {a.name} {formatAmount(a.current ?? "0")}</div>)}</td>
                <td className="num">{cell(r, r.current, thousands, r.currentThousands)}</td>
                <td className="num">{cell(r, r.prior, thousands, r.priorThousands)}</td>
              </tr>
            ))}</tbody>
          </table>
          {(f.unmapped ?? []).length > 0 && (
            <>
              <h3>Accounts with balances not mapped to any line</h3>
              <table><tbody>{f.unmapped!.map((a) => (
                <tr key={a.accountCode}><td>{a.accountCode}</td><td>{a.name}</td><td>{a.accountClass}</td>
                  <td className="num">{formatAmount(a.current ?? "0")}</td></tr>
              ))}</tbody></table>
            </>
          )}
        </Section>
      )}
    </>
  );
}

/** Finance maps balance-sheet accounts to Form 6 lines and income and expense accounts to Form 7 lines. */
export function StatementMappingPage() {
  const api = useApi();
  const mapping = useLoad<MappingView>(`${BASE}/statement-mapping`);
  const action = useAction();
  const [chosen, setChosen] = useState<Record<string, string>>({});
  const m = mapping.data;

  async function save(changes: { accountCode: string; lineRef: string | null }[]) {
    if (await action.run(() => api.put<MappingView>(`${BASE}/statement-mapping`, { changes }))) {
      setChosen({});
      mapping.reload();
    }
  }

  const linesFor = (cls: string) => (m?.lines ?? []).filter((l) => (l.accountClasses ?? []).includes(cls));
  const pending = Object.entries(chosen).filter(([, v]) => v);

  return (
    <>
      <p><Link to="/regulatory/forms">Financial statements (Forms 6 to 8)</Link></p>
      <h1>Map accounts to the statement forms</h1>
      <ProblemBox problem={mapping.error ?? action.error} />
      {mapping.loading && !m ? <Loading /> : m && (
        <>
          <Section title={`Accounts not mapped (${m.unmapped?.length ?? 0})`}>
            {!m.unmapped?.length ? <Empty>Every account is mapped.</Empty> : (
              <>
                <table>
                  <thead><tr><th>Account</th><th>Class</th><th>Line</th></tr></thead>
                  <tbody>{m.unmapped.map((a) => (
                    <tr key={a.accountCode}>
                      <td>{a.accountCode} {a.name}</td><td>{a.accountClass}</td>
                      <td><select aria-label={`Line for ${a.accountCode}`} value={chosen[a.accountCode ?? ""] ?? ""}
                        onChange={(e) => setChosen({ ...chosen, [a.accountCode ?? ""]: e.target.value })}>
                        <option value="">choose a line</option>
                        {linesFor(a.accountClass ?? "").map((l) => (
                          <option key={l.lineRef} value={l.lineRef}>{l.form === "FORM6" ? "Form 6" : "Form 7"} {l.ref} {l.label}</option>))}
                      </select></td>
                    </tr>
                  ))}</tbody>
                </table>
                <button type="button" disabled={action.busy || pending.length === 0}
                  onClick={() => void save(pending.map(([accountCode, lineRef]) => ({ accountCode, lineRef })))}>Save mapping ({pending.length})</button>
              </>
            )}
          </Section>
          <Section title="Lines and their accounts">
            <table>
              <thead><tr><th>Form</th><th>Ref</th><th>Line</th><th>Accounts</th></tr></thead>
              <tbody>{(m.lines ?? []).map((l) => (
                <tr key={l.lineRef}>
                  <td>{l.form === "FORM6" ? "Form 6" : "Form 7"}</td><td>{l.ref}</td><td>{l.label}</td>
                  <td>{(l.accounts ?? []).map((a) => (
                    <div key={a.accountCode}>{a.accountCode} {a.name}{" "}
                      <button type="button" className="link" disabled={action.busy}
                        onClick={() => void save([{ accountCode: a.accountCode ?? "", lineRef: null }])}>remove</button></div>))}</td>
                </tr>
              ))}</tbody>
            </table>
          </Section>
        </>
      )}
    </>
  );
}
