import { useEffect, useState, type FormEvent } from "react";
import { Link } from "react-router";
import { useApi } from "../api/ApiContext";
import { newIdempotencyKey, type Schemas } from "../api/client";
import { useAuth } from "../auth/AuthContext";
import { actorOf, hasAnyRole } from "../auth/session";
import { Empty, Loading, OwnItemNote, ProblemBox, Section, Status, when } from "../components/ui";
import { useAction, useLoad } from "../hooks";
import { formatAmount } from "../money";

type Settings = Schemas["AppropriationSettings"];
type Preview = Schemas["AppropriationPreview"];
type View = Schemas["AppropriationView"];
type Purpose = "STATUTORY_RESERVE" | "OTHER_RESERVE" | "PAYABLE";
type LineInput = { purpose: Purpose; accountCode: string; amount: string; narrative: string };

const BASE = "/api/v1/accounting/appropriations";
const PURPOSE_TEXT: Record<string, string> = {
  STATUTORY_RESERVE: "Statutory reserve",
  OTHER_RESERVE: "Other reserve (equity)",
  PAYABLE: "Payable (liability)",
};
const AMOUNT = /^\d{1,15}(\.\d{1,2})?$/;

/** Adds decimal strings exactly, in cents, without floating point. */
function sum(amounts: string[]): string {
  let cents = 0n;
  for (const a of amounts) {
    if (!AMOUNT.test(a)) continue;
    const [whole, frac = ""] = a.split(".");
    cents += BigInt(whole ?? "0") * 100n + BigInt((frac + "00").slice(0, 2));
  }
  const s = cents.toString().padStart(3, "0");
  return `${s.slice(0, -2)}.${s.slice(-2)}`;
}

function SettingsForm() {
  const api = useApi();
  const { session } = useAuth();
  const canEdit = hasAnyRole(session, "FINANCE");
  const settings = useLoad<Settings>(`${BASE}/settings`);
  const action = useAction();
  const [account, setAccount] = useState("");
  const [pct, setPct] = useState("20");
  const [notice, setNotice] = useState<string | null>(null);

  useEffect(() => {
    const s = settings.data;
    if (s) {
      setAccount(s.statutoryReserveAccount ?? "");
      setPct(s.statutoryPct ?? "20");
    }
  }, [settings.data]);

  async function save(e: FormEvent) {
    e.preventDefault();
    const r = await action.run(() => api.put<Settings>(`${BASE}/settings`, { statutoryReserveAccount: account.trim(), statutoryPct: pct }));
    if (r) {
      setNotice("Statutory reserve settings saved.");
      settings.reload();
    }
  }

  if (settings.loading && !settings.data) return <Loading />;
  return (
    <Section title="Statutory reserve">
      <p className="muted small">The Co-operative Societies Rules (rule 37) ask for one-fifth of each year's net surplus to go to the
        reserve fund, and nothing to be taken out of it without the Commissioner's written consent: the system refuses any
        debit to this account.</p>
      <ProblemBox problem={settings.error ?? action.error} />
      {notice && <p className="ok" role="status">{notice}</p>}
      <form className="form" onSubmit={(e) => void save(e)}>
        <fieldset disabled={!canEdit}>
          <label>Statutory reserve account (equity)<input value={account} required onChange={(e) => setAccount(e.target.value)} /></label>
          <label>Share of the net surplus (%)<input value={pct} inputMode="decimal" required onChange={(e) => setPct(e.target.value)} /></label>
          {canEdit && <div className="actions"><button type="submit" disabled={action.busy}>Save statutory reserve settings</button></div>}
        </fieldset>
      </form>
      {!canEdit && <p className="muted small">Only finance changes these settings.</p>}
      {settings.data?.updatedBy && <p className="muted small">Last changed by {settings.data.updatedBy}, {when(settings.data.updatedAt)}</p>}
    </Section>
  );
}

function Decision({ item, onDone }: { item: View; onDone: () => void }) {
  const api = useApi();
  const { session } = useAuth();
  const action = useAction();
  const [note, setNote] = useState("");
  if (session && item.requestedBy === actorOf(session)) return <OwnItemNote />;
  async function decide(kind: "approve" | "reject") {
    if (await action.run(() => api.post<View>(`${BASE}/${item.appropriationId}/${kind}`, { reason: note.trim() || undefined }))) onDone();
  }
  return (
    <span className="row-actions">
      <input aria-label={`Note for the ${item.fiscalYear} appropriation`} placeholder="note (needed to reject)" value={note}
        onChange={(e) => setNote(e.target.value)} />
      <button type="button" disabled={action.busy} onClick={() => void decide("approve")}>Approve and post</button>
      <button type="button" className="secondary" disabled={action.busy || note.trim().length < 3} onClick={() => void decide("reject")}>Reject</button>
      <ProblemBox problem={action.error} />
    </span>
  );
}

/** Appropriations of a closed year's result (ADR-0062): statutory reserve first, then other reserves and payables. */
export function AppropriationsPage() {
  const api = useApi();
  const { session } = useAuth();
  const isFinance = hasAnyRole(session, "FINANCE");
  const [year, setYear] = useState(new Date().getFullYear() - 1);
  const [shown, setShown] = useState<number | null>(null);
  const preview = useLoad<Preview>(shown ? `${BASE}/preview?fiscalYear=${shown}` : null);
  const list = useLoad<View[]>(BASE);
  const request = useAction();
  const [key, setKey] = useState(newIdempotencyKey);
  const [branch, setBranch] = useState("");
  const [resolution, setResolution] = useState("");
  const [lines, setLines] = useState<LineInput[]>([]);
  const [notice, setNotice] = useState<string | null>(null);
  const p = preview.data;

  useEffect(() => {
    if (p?.closed && p.statutoryReserveAccount) {
      setLines([{ purpose: "STATUTORY_RESERVE", accountCode: p.statutoryReserveAccount, amount: p.statutoryMinimum ?? "0.00",
        narrative: `Statutory reserve ${p.statutoryPct ?? ""}% of ${p.fiscalYear} surplus` }]);
    }
  }, [p]);

  const total = sum(lines.map((l) => l.amount));
  const invalid = lines.some((l) => !AMOUNT.test(l.amount) || !l.accountCode.trim() || l.narrative.trim().length < 3);

  function update(i: number, change: Partial<LineInput>) {
    setLines(lines.map((l, j) => (j === i ? { ...l, ...change } : l)));
  }

  async function ask(e: FormEvent) {
    e.preventDefault();
    const r = await request.run(() => api.post<View>(BASE, { idempotencyKey: key, fiscalYear: shown, branchCode: branch.trim(),
      resolution: resolution.trim(), lines: lines.map((l) => ({ ...l, accountCode: l.accountCode.trim(), narrative: l.narrative.trim() })) }));
    if (r) {
      setNotice(`Appropriation of ${r.fiscalYear} requested: ${formatAmount(r.total ?? "0")} from ${r.retainedEarningsAccount}. `
        + "Another finance user or a supervisor must approve it.");
      setKey(newIdempotencyKey());
      list.reload();
      preview.reload();
    }
  }

  return (
    <>
      <h1>Appropriations</h1>
      <p className="muted">After a year is closed (<Link to="/ledger/year-end">year-end close</Link>), its result is appropriated
        from retained earnings: the statutory reserve, then other reserves or amounts payable as the board or general meeting
        resolved. A second person approves; the entry is posted on the business date and is final.</p>
      {notice && <p className="ok" role="status">{notice}</p>}
      <SettingsForm />
      <Section title="Appropriate a year">
        <form className="form" onSubmit={(e) => { e.preventDefault(); setShown(year); setNotice(null); }}>
          <label>Financial year<input type="number" min={2000} max={2200} value={year} onChange={(e) => setYear(Number(e.target.value))} /></label>
          <div className="actions"><button type="submit">Show</button></div>
        </form>
        <ProblemBox problem={preview.error} />
        {preview.loading && <Loading />}
        {p && (
          <>
            {(p.blockers ?? []).map((b) => <p key={b} className="warning">{b}</p>)}
            {p.closed && (
              <dl className="facts">
                <div><dt>Net surplus (deficit) of {p.fiscalYear}</dt><dd>{formatAmount(p.netResult ?? "0")}</dd></div>
                <div><dt>At least to the statutory reserve ({p.statutoryPct}%)</dt><dd>{formatAmount(p.statutoryMinimum ?? "0")}</dd></div>
                <div><dt>Retained earnings {p.retainedEarningsAccount} now</dt><dd>{formatAmount(p.retainedEarningsBalance ?? "0")}</dd></div>
                {p.statutoryReserveAccount && <div><dt>Statutory reserve {p.statutoryReserveAccount} now</dt>
                  <dd>{formatAmount(p.statutoryReserveBalance ?? "0")}</dd></div>}
              </dl>
            )}
            {isFinance && p.closed && !(p.blockers ?? []).length && (
              <form className="form" onSubmit={(e) => void ask(e)}>
                <table>
                  <caption>Lines</caption>
                  <thead><tr><th>Purpose</th><th>Account</th><th className="num">Amount</th><th>Narrative</th><th /></tr></thead>
                  <tbody>{lines.map((l, i) => (
                    <tr key={i}>
                      <td>{l.purpose === "STATUTORY_RESERVE" ? PURPOSE_TEXT[l.purpose] : (
                        <select aria-label={`Purpose of line ${i + 1}`} value={l.purpose}
                          onChange={(e) => update(i, { purpose: e.target.value as Purpose })}>
                          <option value="OTHER_RESERVE">{PURPOSE_TEXT.OTHER_RESERVE}</option>
                          <option value="PAYABLE">{PURPOSE_TEXT.PAYABLE}</option>
                        </select>)}</td>
                      <td><input aria-label={`Account of line ${i + 1}`} value={l.accountCode} readOnly={l.purpose === "STATUTORY_RESERVE"}
                        onChange={(e) => update(i, { accountCode: e.target.value })} /></td>
                      <td className="num"><input aria-label={`Amount of line ${i + 1}`} value={l.amount} inputMode="decimal"
                        onChange={(e) => update(i, { amount: e.target.value })} /></td>
                      <td><input aria-label={`Narrative of line ${i + 1}`} value={l.narrative} maxLength={140}
                        onChange={(e) => update(i, { narrative: e.target.value })} /></td>
                      <td>{l.purpose !== "STATUTORY_RESERVE" && (
                        <button type="button" className="secondary" onClick={() => setLines(lines.filter((_, j) => j !== i))}>Remove</button>)}</td>
                    </tr>
                  ))}</tbody>
                  <tfoot><tr><th colSpan={2}>Total from retained earnings</th><th className="num">{formatAmount(total)}</th><th colSpan={2} /></tr></tfoot>
                </table>
                <div className="actions">
                  <button type="button" className="secondary" disabled={lines.length >= 20}
                    onClick={() => setLines([...lines, { purpose: "OTHER_RESERVE", accountCode: "", amount: "", narrative: "" }])}>Add a line</button>
                </div>
                <label>Branch the entry is posted in<input value={branch} required placeholder="e.g. head office branch code"
                  onChange={(e) => setBranch(e.target.value)} /></label>
                <label>Resolution (board or general meeting)<input value={resolution} required minLength={5} maxLength={300}
                  placeholder="e.g. AGM of 20 March 2027, resolution 4" onChange={(e) => setResolution(e.target.value)} /></label>
                <ProblemBox problem={request.error} />
                <div className="actions">
                  <button type="submit" disabled={request.busy || invalid || lines.length === 0}>Request appropriation of {p.fiscalYear}</button>
                </div>
              </form>
            )}
          </>
        )}
      </Section>
      <Section title="Appropriations">
        <ProblemBox problem={list.error} />
        {list.loading && !list.data ? <Loading /> : !list.data?.length ? <Empty>No appropriations yet.</Empty> : (
          <table>
            <thead><tr><th>Year</th><th>Status</th><th>Lines</th><th className="num">Total</th><th>Resolution</th>
              <th>Requested</th><th>Decided</th><th /></tr></thead>
            <tbody>{list.data.map((a) => (
              <tr key={a.appropriationId}>
                <td>{a.fiscalYear}</td><td><Status value={a.status ?? ""} /></td>
                <td>{(a.lines ?? []).map((l) => (
                  <div key={l.lineNo} className="small">{PURPOSE_TEXT[l.purpose ?? ""] ?? l.purpose}: {l.accountCode} {l.accountName}
                    {" "}{formatAmount(l.amount ?? "0")}</div>))}</td>
                <td className="num">{formatAmount(a.total ?? "0")}</td>
                <td>{a.resolution}<div className="muted small">branch {a.branchCode}</div></td>
                <td>{a.requestedBy}<div className="muted small">{when(a.requestedAt)}</div></td>
                <td>{a.decidedBy}{a.decisionReason && <div className="muted small">{a.decisionReason}</div>}
                  {a.entryId && <div className="small"><Link to={`/ledger/entries/${a.entryId}`}>Entry</Link></div>}</td>
                <td>{a.status === "REQUESTED" && <Decision item={a} onDone={() => { list.reload(); if (shown) preview.reload(); }} />}</td>
              </tr>
            ))}</tbody>
          </table>
        )}
      </Section>
    </>
  );
}
