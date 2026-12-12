import { useState, type FormEvent } from "react";
import { useApi } from "../api/ApiContext";
import { newIdempotencyKey, type Schemas } from "../api/client";
import { useAuth } from "../auth/AuthContext";
import { actorOf, hasAnyRole } from "../auth/session";
import { NoteCountTable, noteCount } from "../components/NoteCount";
import { Empty, Loading, Money, OwnItemNote, ProblemBox, Section, Status, when } from "../components/ui";
import { useAction, useLoad } from "../hooks";
import { formatAmount } from "../money";

type Vault = Schemas["VaultView"];
type VaultCount = Schemas["VaultCountView"];
type Denomination = Schemas["Denomination"];
type CountPolicy = Schemas["VaultCountPolicyView"];
const BASE = "/api/v1/savings";

/**
 * Branch vaults: what each holds by the ledger, a note-by-note count by one person, and the decision by a branch
 * manager or supervisor who did not count. A confirmed difference is posted to the branch shortage or overage account.
 */
export function VaultCounts() {
  const api = useApi();
  const { session } = useAuth();
  const me = session ? actorOf(session) : "";
  const canDecide = hasAnyRole(session, "BRANCH_MANAGER", "SUPERVISOR");
  const canSet = hasAnyRole(session, "SUPERVISOR");
  const vaults = useLoad<Vault[]>(`${BASE}/vaults`);
  const policy = useLoad<CountPolicy>(`${BASE}/vault-count-policy`);
  const [limits, setLimits] = useState<Record<string, string>>({});
  const [every, setEvery] = useState("");
  const [trackFrom, setTrackFrom] = useState("");
  const [chosen, setChosen] = useState<Vault | null>(null);
  const denominations = useLoad<Denomination[]>(chosen ? `${BASE}/denominations?currency=${chosen.currency}` : null);
  const counts = useLoad<VaultCount[]>(`${BASE}/vault-counts`);
  const action = useAction();
  const [quantities, setQuantities] = useState<Record<string, string>>({});
  const [reasons, setReasons] = useState<Record<string, string>>({});
  const [notice, setNotice] = useState<string | null>(null);
  const [key, setKey] = useState(newIdempotencyKey);
  const notes = denominations.data ?? [];
  const tally = noteCount(notes, quantities);

  function reload() {
    vaults.reload();
    counts.reload();
  }

  async function record(e: FormEvent) {
    e.preventDefault();
    if (!chosen) return;
    const r = await action.run(() => api.post<VaultCount>(`${BASE}/vault-counts`, {
      idempotencyKey: key, branchCode: chosen.branchCode, currency: chosen.currency, denominations: tally.lines,
    }));
    if (r) {
      const v = Number(r.variance ?? "0");
      setNotice(`Count of the ${r.branchCode} vault recorded: ${formatAmount(r.countedAmount)} against ${formatAmount(r.expectedAmount)}`
        + (v === 0 ? ", level." : v < 0 ? `, ${formatAmount(r.variance?.replace("-", ""))} short.` : `, ${formatAmount(r.variance)} over.`)
        + " A colleague must confirm it.");
      setChosen(null);
      setQuantities({});
      setKey(newIdempotencyKey());
      reload();
    }
  }

  async function decide(c: VaultCount, how: "confirm" | "reject") {
    const reason = (reasons[c.countId ?? ""] ?? "").trim();
    const r = await action.run(() => api.post<VaultCount>(`${BASE}/vault-counts/${c.countId}/${how}`, reason ? { reason } : {}));
    if (r) {
      setNotice(how === "confirm"
        ? `Count of the ${r.branchCode} vault confirmed${r.entryId ? "; the difference is posted" : ""}.`
        : `Count of the ${r.branchCode} vault rejected.`);
      setReasons({ ...reasons, [c.countId ?? ""]: "" });
      reload();
    }
  }

  async function saveLimit(v: Vault) {
    const k = `${v.branchCode}-${v.currency}`;
    const r = await action.run(() => api.put<Vault>(`${BASE}/vaults/${v.branchCode}/limit`, { currency: v.currency, maxCash: (limits[k] ?? "").trim() }));
    if (r) {
      setNotice(`The ${r.branchCode} vault limit is now ${formatAmount(r.maxCash)}.`);
      setLimits({ ...limits, [k]: "" });
      reload();
    }
  }

  async function savePolicy() {
    const r = await action.run(() => api.put<CountPolicy>(`${BASE}/vault-count-policy`, {
      everyDays: Number(every || policy.data?.everyDays || 7), trackFrom: (trackFrom || policy.data?.trackFrom) || undefined }));
    if (r) {
      setNotice(`Vaults must now be counted every ${r.everyDays} closed day(s).`);
      setEvery("");
      setTrackFrom("");
      policy.reload();
      reload();
    }
  }

  const pending = (counts.data ?? []).filter((c) => c.status === "PENDING");
  return (
    <Section title="Branch vaults">
      <ProblemBox problem={vaults.error ?? counts.error ?? denominations.error ?? action.error} />
      {notice && <p className="ok" role="status">{notice}</p>}
      {vaults.loading && !vaults.data ? <Loading /> : !vaults.data?.length ? <Empty>No vaults.</Empty> : (
        <table>
          <caption>Vault cash by the ledger</caption>
          <thead><tr><th>Branch</th><th className="num">Cash held</th><th className="num">Limit</th><th>Last confirmed count</th>
            <th>Next count due</th><th /></tr></thead>
          <tbody>{vaults.data.map((v) => (
            <tr key={`${v.branchCode}-${v.currency}`}>
              <td>{v.branchCode}</td>
              <td className="num"><Money amount={v.cashHeld} currency={v.currency} /></td>
              <td className="num">{v.maxCash ? formatAmount(v.maxCash) : <span className="muted">none</span>}
                {v.overLimitBy && <div className="warning" role="alert">{formatAmount(v.overLimitBy)} over: bank the excess</div>}
                {canSet && (
                  <div className="row-actions">
                    <input aria-label={`Limit for the ${v.branchCode} vault`} inputMode="decimal" placeholder="new limit"
                      value={limits[`${v.branchCode}-${v.currency}`] ?? ""}
                      onChange={(e) => setLimits({ ...limits, [`${v.branchCode}-${v.currency}`]: e.target.value })} />
                    <button type="button" className="secondary" disabled={action.busy || !(limits[`${v.branchCode}-${v.currency}`] ?? "").trim()}
                      onClick={() => void saveLimit(v)}>Set limit</button>
                  </div>
                )}</td>
              <td>{v.lastConfirmedDate
                ? <>{v.lastConfirmedDate}, confirmed by {v.lastConfirmedBy}{Number(v.lastVariance ?? "0") !== 0 &&
                  <> (<span className="warning">difference {formatAmount(v.lastVariance)}</span>)</>}</>
                : <span className="muted">never counted</span>}</td>
              <td>{(v.countOverdueDays ?? 0) > 0
                ? <span className="warning" role="alert">overdue {v.countOverdueDays} day(s) (was due {v.countDueBy})</span>
                : v.countDueBy ?? <span className="muted">-</span>}</td>
              <td>{v.pendingCountId ? <span className="muted">count waiting</span> : (
                <button type="button" className="secondary" disabled={action.busy}
                  onClick={() => { setChosen(v); setQuantities({}); setNotice(null); }}>Count {v.branchCode} vault</button>
              )}</td>
            </tr>
          ))}</tbody>
        </table>
      )}
      {policy.data && (
        <p className="muted small">Each vault must have a confirmed count every {policy.data.everyDays} closed day(s)
          {policy.data.trackFrom ? `, tracked from ${policy.data.trackFrom}` : ""}{policy.data.defaults ? " (default)" : `, set by ${policy.data.setBy}`}.
          A vault over its limit is flagged; cash from tills is never refused.</p>
      )}
      {canSet && (
        <div className="form">
          <label>Count every (closed days)<input type="number" min={1} max={31} placeholder={String(policy.data?.everyDays ?? 7)} value={every}
            onChange={(e) => setEvery(e.target.value)} /></label>
          <label>Track from<input type="date" value={trackFrom} onChange={(e) => setTrackFrom(e.target.value)} /></label>
          <button type="button" className="secondary" disabled={action.busy || (!every && !trackFrom)} onClick={() => void savePolicy()}>
            Save count frequency</button>
        </div>
      )}
      {chosen && (
        <form onSubmit={(e) => void record(e)}>
          {denominations.loading && !denominations.data ? <Loading /> : (
            <NoteCountTable notes={notes} quantities={quantities} onChange={setQuantities} labelPrefix="Vault "
              caption={`Count of the ${chosen.branchCode} vault, note by note`} />
          )}
          <span className="row-actions">
            <button type="submit" disabled={action.busy || !tally.ok || tally.lines.length === 0}>Record vault count</button>
            <button type="button" className="secondary" onClick={() => setChosen(null)}>Cancel</button>
          </span>
        </form>
      )}
      {pending.length > 0 && (
        <table>
          <caption>Counts waiting for a decision</caption>
          <thead><tr><th>Branch</th><th>Counted by</th><th className="num">Counted</th><th className="num">Expected</th>
            <th className="num">Difference</th><th /></tr></thead>
          <tbody>{pending.map((c) => {
            const variance = Number(c.variance ?? "0");
            const reason = (reasons[c.countId ?? ""] ?? "").trim();
            return (
              <tr key={c.countId}>
                <td>{c.branchCode} ({c.businessDate})</td>
                <td>{c.countedBy}<div className="muted small">{when(c.countedAt)}</div></td>
                <td className="num"><Money amount={c.countedAmount} currency={c.currency} /></td>
                <td className="num"><Money amount={c.expectedAmount} currency={c.currency} /></td>
                <td className="num">{variance === 0 ? "level" : <span className="warning">{formatAmount(c.variance)}</span>}</td>
                <td>{!canDecide ? <span className="muted">waiting for a branch manager</span> : c.countedBy === me ? <OwnItemNote /> : (
                  <span className="row-actions">
                    <input aria-label={`Reason for the ${c.branchCode} count`}
                      placeholder={variance === 0 ? "reason (to reject)" : "reason (required)"}
                      value={reasons[c.countId ?? ""] ?? ""} onChange={(e) => setReasons({ ...reasons, [c.countId ?? ""]: e.target.value })} />
                    <button type="button" disabled={action.busy || (variance !== 0 && reason.length < 3)}
                      onClick={() => void decide(c, "confirm")}>Confirm count</button>
                    <button type="button" className="secondary" disabled={action.busy || reason.length < 3}
                      onClick={() => void decide(c, "reject")}>Reject count</button>
                  </span>
                )}</td>
              </tr>
            );
          })}</tbody>
        </table>
      )}
      {(counts.data ?? []).some((c) => c.status !== "PENDING") && (
        <details>
          <summary>Earlier counts</summary>
          <table>
            <thead><tr><th>Branch</th><th>Status</th><th className="num">Counted</th><th className="num">Difference</th><th>Decided by</th><th>Reason</th></tr></thead>
            <tbody>{(counts.data ?? []).filter((c) => c.status !== "PENDING").map((c) => (
              <tr key={c.countId}>
                <td>{c.branchCode} ({c.businessDate})</td><td><Status value={c.status} /></td>
                <td className="num"><Money amount={c.countedAmount} currency={c.currency} /></td>
                <td className="num">{formatAmount(c.variance)}</td><td>{c.decidedBy}</td><td>{c.decisionReason ?? ""}</td>
              </tr>
            ))}</tbody>
          </table>
        </details>
      )}
    </Section>
  );
}
