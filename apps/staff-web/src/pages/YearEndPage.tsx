import { useState, type FormEvent } from "react";
import { Link } from "react-router";
import { useApi } from "../api/ApiContext";
import { newIdempotencyKey, type Schemas } from "../api/client";
import { useAuth } from "../auth/AuthContext";
import { actorOf, hasAnyRole } from "../auth/session";
import { Empty, Loading, OwnItemNote, ProblemBox, Section, Status, when } from "../components/ui";
import { downloadCsv } from "../csv";
import { useAction, useLoad } from "../hooks";
import { formatAmount } from "../money";

type Preview = Schemas["YearEndPreview"];
type Close = Schemas["YearEndCloseView"];
type Line = Schemas["YearEndLine"];
type Branch = Schemas["BranchResult"];

const BASE = "/api/v1/accounting/year-end";

/** The financial year that ended most recently (the calendar year before this one). */
function lastYear(): number {
  return new Date().getFullYear() - 1;
}

function BranchTable({ branches, caption }: { branches: Branch[]; caption: string }) {
  return (
    <table>
      <caption>{caption}</caption>
      <thead><tr><th>Branch</th><th className="num">Income</th><th className="num">Expenses</th>
        <th className="num">Surplus (deficit)</th></tr></thead>
      <tbody>{branches.map((b) => (
        <tr key={b.branchCode}><td>{b.branchCode}</td><td className="num">{formatAmount(b.income ?? "0")}</td>
          <td className="num">{formatAmount(b.expenses ?? "0")}</td><td className="num">{formatAmount(b.netResult ?? "0")}</td></tr>
      ))}</tbody>
    </table>
  );
}

function CloseDecision({ close, onDone }: { close: Close; onDone: () => void }) {
  const api = useApi();
  const { session } = useAuth();
  const action = useAction();
  const [note, setNote] = useState("");
  if (session && close.requestedBy === actorOf(session)) return <OwnItemNote />;
  async function decide(kind: "approve" | "reject") {
    if (await action.run(() => api.post<Close>(`${BASE}/closes/${close.closeId}/${kind}`, { reason: note.trim() || undefined }))) onDone();
  }
  return (
    <span className="row-actions">
      <input aria-label={`Note for the ${close.fiscalYear} close`} placeholder="note (needed to reject)" value={note}
        onChange={(e) => setNote(e.target.value)} />
      <button type="button" disabled={action.busy} onClick={() => void decide("approve")}>Approve and post</button>
      <button type="button" className="secondary" disabled={action.busy || note.trim().length < 3} onClick={() => void decide("reject")}>Reject</button>
      <ProblemBox problem={action.error} />
    </span>
  );
}

/** Financial year-end close (ADR-0053): preview a year, ask to close it, a second person approves. */
export function YearEndPage() {
  const api = useApi();
  const { session } = useAuth();
  const isFinance = hasAnyRole(session, "FINANCE");
  const [year, setYear] = useState(lastYear);
  const [shown, setShown] = useState<number | null>(null);
  const [account, setAccount] = useState("");
  const [key, setKey] = useState(newIdempotencyKey);
  const [notice, setNotice] = useState<string | null>(null);
  const preview = useLoad<Preview>(shown ? `${BASE}/preview?fiscalYear=${shown}` : null);
  const closes = useLoad<Close[]>(`${BASE}/closes`);
  const request = useAction();
  const download = useAction();
  const p = preview.data;

  async function ask(e: FormEvent) {
    e.preventDefault();
    const r = await request.run(() => api.post<Close>(`${BASE}/closes`, { idempotencyKey: key, fiscalYear: shown, retainedEarningsAccount: account.trim() }));
    if (r) {
      setNotice(`Close of ${r.fiscalYear} requested: ${formatAmount(r.netResult ?? "0")} to ${r.retainedEarningsAccount}. `
        + "Another finance user or a supervisor must approve it.");
      setKey(newIdempotencyKey());
      closes.reload();
      preview.reload();
    }
  }

  async function downloadLines(c: Close) {
    const lines = await download.run(() => api.get<Line[]>(`${BASE}/closes/${c.closeId}/lines`));
    if (lines) downloadCsv(`year-end-${c.fiscalYear}.csv`, [
      ["Branch", "Account", "Name", "Class", "Balance closed"],
      ...lines.map((l) => [l.branchCode, l.accountCode, l.name, l.accountClass, l.balance]),
    ]);
  }

  return (
    <>
      <h1>Year-end close</h1>
      <p className="muted">The financial year runs from 1 January to 31 December. Once every month of the year is
        closed (<Link to="/ledger/periods">accounting periods</Link>), closing the year posts one entry dated 31 December
        that moves every income and expense balance, branch by branch, into retained earnings. It is final. Then
        appropriate the result (<Link to="/ledger/appropriations">statutory reserve and other appropriations</Link>).</p>
      {notice && <p className="ok" role="status">{notice}</p>}
      <Section title="Preview">
        <form className="form" onSubmit={(e) => { e.preventDefault(); setShown(year); setNotice(null); }}>
          <label>Financial year<input type="number" min={2000} max={2200} value={year} onChange={(e) => setYear(Number(e.target.value))} /></label>
          <div className="actions"><button type="submit">Show</button></div>
        </form>
        <ProblemBox problem={preview.error} />
        {preview.loading && <Loading />}
        {p && (
          <>
            {p.blocker && <p className="warning">Cannot close {p.fiscalYear} yet: {p.blocker}.</p>}
            {p.problems && p.problems.length > 0 && <ul className="warning">{p.problems.map((x) => <li key={x}>{x}</li>)}</ul>}
            {p.openCloseId && <p className="warning">A close is waiting for approval (below).</p>}
            <BranchTable branches={p.branches ?? []} caption={`Income and expenses at ${p.yearEnd} (${p.lines?.length ?? 0} balances)`} />
            <dl className="facts">
              <div><dt>Total income</dt><dd>{formatAmount(p.totalIncome ?? "0")}</dd></div>
              <div><dt>Total expenses</dt><dd>{formatAmount(p.totalExpenses ?? "0")}</dd></div>
              <div><dt>Surplus (deficit) to retained earnings</dt><dd>{formatAmount(p.netResult ?? "0")}</dd></div>
            </dl>
            {isFinance && p.closable && (
              <form className="form" onSubmit={(e) => void ask(e)}>
                <label>Retained earnings account (an equity account)
                  <input value={account} required onChange={(e) => setAccount(e.target.value)} /></label>
                <ProblemBox problem={request.error} />
                <div className="actions"><button type="submit" disabled={request.busy}>Request close of {p.fiscalYear}</button></div>
              </form>
            )}
          </>
        )}
      </Section>
      <Section title="Year-end closes">
        <ProblemBox problem={closes.error ?? download.error} />
        {closes.loading && !closes.data ? <Loading /> : !closes.data?.length ? <Empty>No year-end closes yet.</Empty> : (
          <table>
            <thead><tr><th>Year</th><th>Status</th><th className="num">Surplus (deficit)</th><th>Retained earnings</th>
              <th>Requested</th><th>Decided</th><th /></tr></thead>
            <tbody>{closes.data.map((c) => (
              <tr key={c.closeId}>
                <td>{c.fiscalYear}</td><td><Status value={c.status ?? ""} /></td>
                <td className="num">{formatAmount(c.netResult ?? "0")}</td><td>{c.retainedEarningsAccount}</td>
                <td>{c.requestedBy}<div className="muted small">{when(c.requestedAt)}</div></td>
                <td>{c.decidedBy}{c.decisionReason && <div className="muted small">{c.decisionReason}</div>}
                  {c.entryId && <div className="small"><Link to={`/ledger/entries/${c.entryId}`}>Closing entry</Link></div>}</td>
                <td>
                  {c.status === "REQUESTED" && <CloseDecision close={c} onDone={() => { closes.reload(); if (shown) preview.reload(); }} />}
                  <button type="button" className="secondary" onClick={() => void downloadLines(c)}>Download balances</button>
                </td>
              </tr>
            ))}</tbody>
          </table>
        )}
      </Section>
    </>
  );
}
