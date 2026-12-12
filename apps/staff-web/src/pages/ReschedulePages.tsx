import { useState, type FormEvent } from "react";
import { Link } from "react-router";
import { useApi } from "../api/ApiContext";
import { newIdempotencyKey, type Schemas } from "../api/client";
import { useAuth } from "../auth/AuthContext";
import { actorOf, hasAnyRole } from "../auth/session";
import { Empty, Loading, Money, OwnItemNote, ProblemBox, Section, Status, when } from "../components/ui";
import { useAction, useLoad } from "../hooks";

type Preview = Schemas["ReschedulePreview"];
type Reschedule = Schemas["RescheduleView"];
type Row = Schemas["ScheduleRow"];
type Settings = Schemas["RestructureSettingsView"];

const KIND_TEXT: Record<string, string> = { RESTRUCTURE: "Restructure", PREPAYMENT: "Partial prepayment" };
const MODE_TEXT: Record<string, string> = { SHORTEN_TERM: "shorter term", REDUCE_INSTALMENT: "lower instalment" };

function describe(r: Reschedule): string {
  if (r.kind !== "RESTRUCTURE") return `KES ${r.prepayment} prepaid, ${MODE_TEXT[r.prepaymentMode ?? ""] ?? r.prepaymentMode}`;
  const extras: string[] = [];
  if (r.capitaliseArrears) {
    extras.push(r.capitalisedInterest != null
      ? `arrears capitalised (interest KES ${r.capitalisedInterest}, penalties KES ${r.capitalisedPenalty})`
      : "overdue interest and penalties capitalised");
  }
  if (r.fee && Number(r.fee) > 0) extras.push(`restructure fee KES ${r.fee} added`);
  return `${r.instalments} instalments${r.graceMonths ? ` after ${r.graceMonths} interest-only month(s)` : ""}`
    + (extras.length ? `; ${extras.join("; ")}` : "");
}

function Rows({ rows, caption }: { rows: Row[]; caption: string }) {
  return (
    <table className="compact">
      <caption>{caption}</caption>
      <thead><tr><th>#</th><th>Due</th><th className="num">Principal</th><th className="num">Interest</th><th className="num">Instalment</th></tr></thead>
      <tbody>{rows.map((r) => (
        <tr key={r.no}><td>{r.no}</td><td>{r.dueDate}</td><td className="num"><Money amount={r.principal} /></td>
          <td className="num"><Money amount={r.interest} /></td><td className="num"><Money amount={r.total} /></td></tr>
      ))}</tbody>
    </table>
  );
}

function Decision({ r, onDone }: { r: Reschedule; onDone: (v: Reschedule) => void }) {
  const api = useApi();
  const { session } = useAuth();
  const action = useAction();
  const [note, setNote] = useState("");
  if (!hasAnyRole(session, "BRANCH_MANAGER", "SUPERVISOR")) return null;
  if (session && r.requestedBy === actorOf(session)) return <OwnItemNote />;
  async function decide(kind: "approve" | "reject") {
    const v = await action.run(() => api.post<Reschedule>(`/api/v1/lending/reschedules/${r.rescheduleId}/${kind}`,
      { reason: note.trim() || undefined }));
    if (v) onDone(v);
  }
  return (
    <span className="row-actions">
      <input aria-label={`Note for reschedule of ${r.loanNumber}`} placeholder="note (needed to reject)" value={note}
        onChange={(e) => setNote(e.target.value)} />
      <button type="button" disabled={action.busy} onClick={() => void decide("approve")}>Approve new schedule</button>
      <button type="button" className="secondary" disabled={action.busy || note.trim().length < 3} onClick={() => void decide("reject")}>Reject</button>
      <ProblemBox problem={action.error} />
    </span>
  );
}

/** Restructure or partial prepayment for one loan: preview, request, decide, history (ADR-0037). */
export function ReschedulePanel({ loanNumber, onChange }: { loanNumber: string; onChange?: () => void }) {
  const api = useApi();
  const { session } = useAuth();
  const history = useLoad<Reschedule[]>(`/api/v1/lending/loans/${encodeURIComponent(loanNumber)}/reschedules`);
  const previewAction = useAction();
  const requestAction = useAction();
  const [kind, setKind] = useState("RESTRUCTURE");
  const [instalments, setInstalments] = useState("12");
  const [grace, setGrace] = useState("0");
  const [amount, setAmount] = useState("");
  const [mode, setMode] = useState("SHORTEN_TERM");
  const [capitalise, setCapitalise] = useState(false);
  const [reason, setReason] = useState("");
  const [preview, setPreview] = useState<Preview | null>(null);
  const [key, setKey] = useState(newIdempotencyKey);
  const [notice, setNotice] = useState<string | null>(null);
  const canRequest = hasAnyRole(session, "LOAN_OFFICER", "BRANCH_MANAGER");
  const canPreview = hasAnyRole(session, "LOAN_OFFICER", "BRANCH_MANAGER", "SUPERVISOR");
  const settings = useLoad<Settings>(canPreview ? "/api/v1/lending/restructure-settings" : null);
  const canCapitalise = settings.data?.capitaliseAllowed === true;
  const terms = kind === "RESTRUCTURE"
    ? { kind, instalments: Number(instalments), graceMonths: Number(grace), ...(canCapitalise && capitalise ? { capitaliseArrears: true } : {}) }
    : { kind, amount: amount.trim(), mode };
  const pending = history.data?.find((r) => r.status === "REQUESTED");

  async function showPreview(e: FormEvent) {
    e.preventDefault();
    setNotice(null);
    const p = await previewAction.run(() => api.post<Preview>(`/api/v1/lending/loans/${encodeURIComponent(loanNumber)}/reschedules/preview`, terms));
    setPreview(p ?? null);
  }

  async function submit() {
    const r = await requestAction.run(() => api.post<Reschedule>(`/api/v1/lending/loans/${encodeURIComponent(loanNumber)}/reschedules`,
      { ...terms, idempotencyKey: key, reason: reason.trim() }));
    if (r) {
      setNotice(`${KIND_TEXT[r.kind ?? ""]} requested; a branch manager or supervisor must approve it today.`);
      setPreview(null);
      setReason("");
      setKey(newIdempotencyKey());
      history.reload();
    }
  }

  async function showPending(r: Reschedule) {
    const t = r.kind === "RESTRUCTURE"
      ? { kind: r.kind, instalments: r.instalments, graceMonths: r.graceMonths, ...(r.capitaliseArrears ? { capitaliseArrears: true } : {}) }
      : { kind: r.kind, amount: r.prepayment, mode: r.prepaymentMode };
    const p = await previewAction.run(() => api.post<Preview>(`/api/v1/lending/loans/${encodeURIComponent(loanNumber)}/reschedules/preview`, t));
    setPreview(p ?? null);
  }

  function decided(v: Reschedule) {
    setPreview(null);
    setNotice(v.status === "APPROVED" ? `New schedule approved (version ${v.toVersion}).` : "Reschedule rejected.");
    history.reload();
    onChange?.();
  }

  if (!canPreview && !history.data?.length) return null;
  return (
    <Section title="Restructure or prepay">
      <ProblemBox problem={history.error ?? previewAction.error ?? requestAction.error} />
      {notice && <p className="ok" role="status">{notice}</p>}
      {pending && (
        <div className="decision">
          <p>{KIND_TEXT[pending.kind ?? ""]} requested by {pending.requestedBy} on {pending.businessDate}: {describe(pending)}.
            {" "}{pending.reason}</p>
          {canPreview && <p><button type="button" className="secondary" disabled={previewAction.busy}
            onClick={() => void showPending(pending)}>Show proposed schedule</button></p>}
          <Decision r={pending} onDone={decided} />
        </div>
      )}
      {canPreview && !pending && (
        <form className="form" onSubmit={(e) => void showPreview(e)}>
          <label>Change
            <select value={kind} onChange={(e) => { setKind(e.target.value); setPreview(null); }}>
              <option value="RESTRUCTURE">Restructure (new number of instalments)</option>
              <option value="PREPAYMENT">Partial prepayment (from the member's credit)</option>
            </select>
          </label>
          {kind === "RESTRUCTURE" ? (
            <>
              <label>Instalments<input type="number" min={1} max={120} value={instalments} onChange={(e) => setInstalments(e.target.value)} /></label>
              <label>Interest-only months first<input type="number" min={0} max={12} value={grace} onChange={(e) => setGrace(e.target.value)} /></label>
              {canCapitalise && (
                <label className="check"><input type="checkbox" checked={capitalise}
                  onChange={(e) => { setCapitalise(e.target.checked); setPreview(null); }} /> Capitalise overdue interest and penalties</label>
              )}
            </>
          ) : (
            <>
              <label>Prepayment (KES)<input inputMode="decimal" value={amount} onChange={(e) => setAmount(e.target.value)} placeholder="3000.00" /></label>
              <label>Use it to
                <select value={mode} onChange={(e) => setMode(e.target.value)}>
                  <option value="SHORTEN_TERM">Shorten the term</option>
                  <option value="REDUCE_INSTALMENT">Lower the instalment</option>
                </select>
              </label>
            </>
          )}
          <div className="actions"><button type="submit" className="secondary" disabled={previewAction.busy}>Preview new schedule</button></div>
        </form>
      )}
      {preview && (
        <>
          <dl className="facts">
            <div><dt>Principal outstanding</dt><dd><Money amount={preview.outstandingPrincipal} /></dd></div>
            <div><dt>Still due now (overdue interest and penalties)</dt><dd><Money amount={preview.stillDueNow} /></dd></div>
            <div><dt>Instalments</dt><dd>{preview.instalments}, usually <Money amount={preview.instalmentAmount} />, first due {preview.firstDue}</dd></div>
            <div><dt>Interest still to come</dt><dd><Money amount={preview.interestBefore} /> now, <Money amount={preview.interestAfter} /> after</dd></div>
            {preview.kind === "PREPAYMENT" && <div><dt>Member's credit</dt><dd><Money amount={preview.credit} /></dd></div>}
            {preview.capitaliseArrears && (
              <div><dt>Capitalised into principal</dt><dd>interest <Money amount={preview.capitalisedInterest} />, penalties{" "}
                <Money amount={preview.capitalisedPenalty} /></dd></div>
            )}
            {Number(preview.fee ?? 0) > 0 && <div><dt>Restructure fee added to principal</dt><dd><Money amount={preview.fee} /></dd></div>}
            {preview.kind === "RESTRUCTURE" && preview.newPrincipal !== preview.outstandingPrincipal && (
              <div><dt>New principal outstanding</dt><dd><Money amount={preview.newPrincipal} /></dd></div>
            )}
          </dl>
          <Rows rows={preview.proposed ?? []} caption="Proposed schedule from the next instalment" />
          {preview.kind === "PREPAYMENT" && (
            <p className="muted small">The prepayment is added to the next instalment and paid from the member's credit on its due date.</p>
          )}
          {canRequest && !pending && (
            <div className="form">
              <label className="wide">Why, and what the member agreed
                <input value={reason} onChange={(e) => setReason(e.target.value)} minLength={10} maxLength={300} />
              </label>
              <div className="actions">
                <button type="button" disabled={requestAction.busy || reason.trim().length < 10} onClick={() => void submit()}>
                  Request {KIND_TEXT[preview.kind ?? ""]?.toLowerCase()}</button>
              </div>
            </div>
          )}
        </>
      )}
      {history.loading && !history.data ? <Loading /> : history.data && history.data.length > 0 && (
        <table>
          <caption>History</caption>
          <thead><tr><th>Date</th><th>Change</th><th>Status</th><th>Requested</th><th>Decided</th></tr></thead>
          <tbody>{history.data.map((r) => (
            <tr key={r.rescheduleId}><td>{r.businessDate}</td><td>{KIND_TEXT[r.kind ?? ""]}: {describe(r)}</td>
              <td><Status value={r.status ?? ""} /></td><td>{r.requestedBy}</td>
              <td>{r.decidedBy}{r.decisionReason && <div className="muted small">{r.decisionReason}</div>}</td></tr>
          ))}</tbody>
        </table>
      )}
    </Section>
  );
}

/** Restructure settings (ADR-0070): finance edits; branch managers and supervisors read. */
function RestructureSettingsSection() {
  const api = useApi();
  const { session } = useAuth();
  const canEdit = hasAnyRole(session, "FINANCE");
  const settings = useLoad<Settings>("/api/v1/lending/restructure-settings");
  const action = useAction();
  const [draft, setDraft] = useState<{ capitalise: boolean; flat: string; percent: string; max: string } | null>(null);
  const [saved, setSaved] = useState(false);
  const s = settings.data;
  const d = draft ?? (s ? { capitalise: s.capitaliseAllowed ?? false, flat: s.feeFlat ?? "0", percent: s.feePercent ?? "0", max: s.feeMax ?? "" } : null);
  const money = /^\d{1,7}(\.\d{1,2})?$/;
  const ready = d !== null && money.test(d.flat) && /^\d{1,2}(\.\d{1,4})?$/.test(d.percent) && Number(d.percent) <= 10
    && (d.max === "" || (money.test(d.max) && Number(d.max) > 0));
  async function save(e: FormEvent) {
    e.preventDefault();
    if (!d) return;
    const r = await action.run(() => api.put<Settings>("/api/v1/lending/restructure-settings", {
      capitaliseAllowed: d.capitalise, feeFlat: d.flat, feePercent: d.percent, feeMax: d.max === "" ? null : d.max }));
    if (r) {
      setDraft(null);
      setSaved(true);
      settings.reload();
    }
  }
  return (
    <Section title="Restructure settings">
      <ProblemBox problem={settings.error ?? action.error} />
      {saved && <p className="ok" role="status">Restructure settings saved.</p>}
      <p className="muted">Capitalising adds a loan&apos;s overdue interest and penalties to its principal when it is restructured
        (never while interest is held in suspense). The restructure fee is a flat amount plus a share of the principal outstanding,
        optionally capped, added to principal and taken to fee income.</p>
      {settings.loading && !s ? <Loading /> : d && (canEdit ? (
        <form onSubmit={(e) => void save(e)}>
          <div className="form">
            <label className="check"><input type="checkbox" checked={d.capitalise}
              onChange={(e) => setDraft({ ...d, capitalise: e.target.checked })} /> Restructures may capitalise arrears</label>
            <label>Flat fee (KES)<input inputMode="decimal" value={d.flat} onChange={(e) => setDraft({ ...d, flat: e.target.value })} /></label>
            <label>Fee % of principal outstanding<input inputMode="decimal" value={d.percent}
              onChange={(e) => setDraft({ ...d, percent: e.target.value })} /></label>
            <label>Fee cap (KES, empty for none)<input inputMode="decimal" value={d.max} onChange={(e) => setDraft({ ...d, max: e.target.value })} /></label>
          </div>
          <div className="actions"><button type="submit" disabled={action.busy || !ready}>Save restructure settings</button></div>
        </form>
      ) : (
        <p>Capitalising arrears is {d.capitalise ? "allowed" : "switched off"}. Restructure fee: KES {d.flat} plus {d.percent}% of
          principal outstanding{d.max ? `, at most KES ${d.max}` : ""}.{s?.updatedBy ? ` Set by ${s.updatedBy}.` : " (defaults)"}</p>
      ))}
    </Section>
  );
}

/** Reschedules waiting for a branch manager or supervisor; restructure settings. */
export function ReschedulesPage() {
  const { session } = useAuth();
  const canDecide = hasAnyRole(session, "BRANCH_MANAGER", "SUPERVISOR");
  const pending = useLoad<Reschedule[]>(canDecide ? "/api/v1/lending/reschedules" : null);
  const [notice, setNotice] = useState<string | null>(null);
  return (
    <>
      <h1>Loan reschedules</h1>
      <ProblemBox problem={pending.error} />
      {notice && <p className="ok" role="status">{notice}</p>}
      <RestructureSettingsSection />
      {canDecide && <Section title="Waiting">
        {pending.loading && !pending.data ? <Loading /> : !pending.data?.length ? <Empty>Nothing is waiting.</Empty> : (
          <table>
            <thead><tr><th>Loan</th><th>Change</th><th>Reason</th><th>Requested</th><th /></tr></thead>
            <tbody>{pending.data.map((r) => (
              <tr key={r.rescheduleId}>
                <td><Link to={`/loans/${r.loanNumber}`}>{r.loanNumber}</Link></td>
                <td>{KIND_TEXT[r.kind ?? ""]}: {describe(r)}</td><td>{r.reason}</td>
                <td>{r.requestedBy}<div className="muted small">{when(r.requestedAt)}</div></td>
                <td><Decision r={r} onDone={(v) => { setNotice(`${v.loanNumber}: ${v.status === "APPROVED" ? "new schedule approved" : "rejected"}.`); pending.reload(); }} /></td>
              </tr>
            ))}</tbody>
          </table>
        )}
        <p className="muted small">Open each loan to see the proposed schedule before approving. Approval must be on the day of the request.</p>
      </Section>}
    </>
  );
}
