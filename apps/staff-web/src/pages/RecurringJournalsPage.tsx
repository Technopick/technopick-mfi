import { useState, type FormEvent } from "react";
import { Link } from "react-router";
import { useApi } from "../api/ApiContext";
import { newIdempotencyKey, type Schemas } from "../api/client";
import { useAuth } from "../auth/AuthContext";
import { actorOf, hasAnyRole } from "../auth/session";
import { Empty, Loading, OwnItemNote, ProblemBox, Section, Status, when } from "../components/ui";
import { useAction, useLoad } from "../hooks";
import { blank, JournalLinesEditor, linesPayload, linesReady, type Draft } from "./FinancePages";

type Recurring = Schemas["RecurringJournalView"];
type Failure = Schemas["ScheduledJournalFailure"];

const BASE = "/api/v1/accounting";
const EVERY: Record<number, string> = { 1: "every month", 3: "every 3 months", 6: "every 6 months", 12: "every year" };

function schedule(r: Recurring) {
  const day = r.dayOfMonth === 31 ? "the last day" : `day ${r.dayOfMonth} (or the last day of a shorter month)`;
  return `${EVERY[r.intervalMonths ?? 1] ?? ""} on ${day}, from ${r.startDate}${r.endDate ? ` to ${r.endDate}` : ""}`
    + (r.reverseNextDay ? "; reversed the next day" : "");
}

/** Recurring journals (ADR-0065): templates that end of day posts on each occurrence date, and what could not be posted. */
export function RecurringJournalsPage() {
  const api = useApi();
  const { session } = useAuth();
  const me = session ? actorOf(session) : "";
  const canPropose = hasAnyRole(session, "FINANCE");
  const canDecide = hasAnyRole(session, "FINANCE", "SUPERVISOR");
  const templates = useLoad<Recurring[]>(`${BASE}/recurring-journals`);
  const failures = useLoad<Failure[]>(`${BASE}/scheduled-journal-failures`);
  const action = useAction();
  const [key, setKey] = useState(newIdempotencyKey);
  const [narrative, setNarrative] = useState("");
  const [every, setEvery] = useState("1");
  const [day, setDay] = useState("31");
  const [start, setStart] = useState("");
  const [end, setEnd] = useState("");
  const [reverse, setReverse] = useState(true);
  const [lines, setLines] = useState<Draft[]>([blank("DEBIT"), blank("CREDIT")]);
  const [notes, setNotes] = useState<Record<string, string>>({});
  const [notice, setNotice] = useState<string | null>(null);
  const dayNo = Number(day);
  const ready = narrative.trim().length >= 10 && start !== "" && Number.isInteger(dayNo) && dayNo >= 1 && dayNo <= 31 && linesReady(lines);
  const note = (id: string | undefined) => (notes[id ?? ""] ?? "").trim();

  async function propose(e: FormEvent) {
    e.preventDefault();
    const r = await action.run(() => api.post<Recurring>(`${BASE}/recurring-journals`, {
      idempotencyKey: key, narrative: narrative.trim(), intervalMonths: Number(every), dayOfMonth: dayNo, startDate: start,
      endDate: end || undefined, reverseNextDay: reverse, lines: linesPayload(lines),
    }));
    if (r) {
      setNotice(`Recurring journal for ${r.totalDebit} proposed; first on ${r.nextOccurrences?.[0] ?? "-"}. Another person must activate it.`);
      setKey(newIdempotencyKey());
      setNarrative("");
      setLines([blank("DEBIT"), blank("CREDIT")]);
      templates.reload();
    }
  }

  async function act(r: Recurring, kind: "activate" | "reject" | "end") {
    const done = await action.run(() => api.post<Recurring>(`${BASE}/recurring-journals/${r.recurringId}/${kind}`,
      { reason: note(r.recurringId) || undefined }));
    if (done) {
      setNotice(kind === "activate" ? "Recurring journal activated: end of day posts it on each date."
        : kind === "reject" ? "Recurring journal rejected." : "Recurring journal ended: nothing more will be posted.");
      setNotes({ ...notes, [r.recurringId ?? ""]: "" });
      templates.reload();
    }
  }

  return (
    <>
      <p><Link to="/ledger/journals">Manual journals</Link> · <Link to="/ledger/periods">Accounting periods</Link></p>
      <h1>Recurring journals</h1>
      <p className="muted">A recurring journal is posted by end of day at the close of each date in its schedule, exactly as approved:
        requested by its proposer and approved by the person who activated it. Use one for month-end accruals that are the same each
        month; tick &quot;reversed the next day&quot; so the accrual comes out again when the bill is paid.</p>
      <ProblemBox problem={action.error ?? templates.error} />
      {notice && <p className="ok" role="status">{notice}</p>}
      {canPropose && (
        <Section title="Propose a recurring journal">
          <form onSubmit={(e) => void propose(e)}>
            <div className="form">
              <label className="wide">Narrative<input value={narrative} onChange={(e) => setNarrative(e.target.value)} maxLength={300} /></label>
              <label>Repeat<select value={every} onChange={(e) => setEvery(e.target.value)}>
                {Object.entries(EVERY).map(([k, v]) => <option key={k} value={k}>{v}</option>)}</select></label>
              <label>Day of the month (31 = last day)<input type="number" min={1} max={31} value={day} onChange={(e) => setDay(e.target.value)} /></label>
              <label>Start date<input type="date" value={start} onChange={(e) => setStart(e.target.value)} /></label>
              <label>End date (optional)<input type="date" value={end} onChange={(e) => setEnd(e.target.value)} /></label>
              <label className="check"><input type="checkbox" checked={reverse} onChange={(e) => setReverse(e.target.checked)} /> Reversed the next day</label>
            </div>
            <JournalLinesEditor lines={lines} setLines={setLines} />
            <div className="actions"><button type="submit" disabled={action.busy || !ready}>Propose recurring journal</button></div>
          </form>
        </Section>
      )}
      <Section title="Templates">
        {templates.loading && !templates.data ? <Loading /> : !templates.data?.length ? <Empty>No recurring journals.</Empty> : templates.data.map((r) => (
          <div key={r.recurringId} className="card">
            <p><strong>{r.narrative}</strong> <Status value={r.status} /> <span className="muted">({r.requestedBy}, {when(r.requestedAt)})</span></p>
            <p>{r.totalDebit}, {schedule(r)}.
              {r.nextOccurrences?.length ? ` Next: ${r.nextOccurrences.join(", ")}.` : ""}
              {r.decidedBy && <span className="muted"> {r.status === "REJECTED" ? "Rejected" : "Activated"} by {r.decidedBy}{r.decisionReason ? `: ${r.decisionReason}` : ""}.</span>}
              {r.endedBy && <span className="muted"> Ended by {r.endedBy}: {r.endReason}.</span>}</p>
            <table className="compact">
              <thead><tr><th>Account</th><th>Branch</th><th className="num">Debit</th><th className="num">Credit</th></tr></thead>
              <tbody>{(r.lines ?? []).map((l) => (
                <tr key={l.lineNo}><td>{l.accountCode} {l.accountName}</td><td>{l.branchCode}</td>
                  <td className="num">{l.side === "DEBIT" ? l.amount : ""}</td><td className="num">{l.side === "CREDIT" ? l.amount : ""}</td></tr>
              ))}</tbody>
            </table>
            {(r.occurrences ?? []).length > 0 && (
              <p className="small">Posted: {r.occurrences!.map((o) => (
                <span key={o.journalId}>{o.entryId ? <Link to={`/ledger/entries/${o.entryId}`}>{o.occurrenceDate}</Link> : o.occurrenceDate}
                  {o.reversedOn ? ` (reversed ${o.reversedOn})` : o.reverseOn ? ` (reverses ${o.reverseOn})` : ""}{" "}</span>))}</p>
            )}
            {canDecide && r.status === "PENDING" && (r.requestedBy === me ? <OwnItemNote /> : (
              <span className="row-actions">
                <input aria-label={`Note for ${r.narrative}`} placeholder="note (needed to reject)" value={notes[r.recurringId ?? ""] ?? ""}
                  onChange={(e) => setNotes({ ...notes, [r.recurringId ?? ""]: e.target.value })} />
                <button type="button" disabled={action.busy} onClick={() => void act(r, "activate")}>Activate</button>
                <button type="button" className="secondary" disabled={action.busy || note(r.recurringId).length < 3}
                  onClick={() => void act(r, "reject")}>Reject</button>
              </span>
            ))}
            {canDecide && r.status === "ACTIVE" && (
              <span className="row-actions">
                <input aria-label={`Reason to end ${r.narrative}`} placeholder="reason to end it" value={notes[r.recurringId ?? ""] ?? ""}
                  onChange={(e) => setNotes({ ...notes, [r.recurringId ?? ""]: e.target.value })} />
                <button type="button" className="secondary" disabled={action.busy || note(r.recurringId).length < 3}
                  onClick={() => void act(r, "end")}>End</button>
              </span>
            )}
          </div>
        ))}
      </Section>
      <Section title="Could not be posted">
        <ProblemBox problem={failures.error} />
        {!failures.data?.length ? <Empty>Every scheduled journal and reversal was posted.</Empty> : (
          <>
            <p className="warning">End of day could not post these. Post a manual journal instead where it is still needed; a reversal is
              tried again at every close.</p>
            <table>
              <thead><tr><th>Day</th><th>What</th><th>Journal</th><th>Why</th></tr></thead>
              <tbody>{failures.data.map((f) => (
                <tr key={`${f.kind}-${f.refId}-${f.businessDate}`}><td>{f.businessDate}</td>
                  <td>{f.kind === "RECURRING" ? "Recurring journal" : "Reversal"}</td><td>{f.narrative}</td><td className="small">{f.reason}</td></tr>
              ))}</tbody>
            </table>
          </>
        )}
      </Section>
    </>
  );
}
