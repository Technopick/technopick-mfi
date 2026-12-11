import { useCallback, useEffect, useState, type FormEvent } from "react";
import { useApi } from "../api/ApiContext";
import { ApiError, newIdempotencyKey, type Problem, type Schemas } from "../api/client";
import { useAuth } from "../auth/AuthContext";
import { actorOf, hasAnyRole } from "../auth/session";
import { Empty, Loading, Money, OwnItemNote, ProblemBox, Section, Status, when } from "../components/ui";
import { toProblem, useAction, useLoad } from "../hooks";
import { NoteCountTable, noteCount } from "../components/NoteCount";
import { formatAmount, isAmount, toCents } from "../money";

type TillSession = Schemas["TillSessionView"];
type Till = Schemas["TillView"];
type Transfer = Schemas["CashTransferView"];
type Denomination = Schemas["Denomination"];
const BASE = "/api/v1/savings";

/** The teller's own till for the day: open it, ask the vault for cash or return it, count and close. */
export function MyTill({ onChange }: { onChange?: () => void }) {
  const api = useApi();
  const [mine, setMine] = useState<TillSession | null>(null);
  const [loaded, setLoaded] = useState(false);
  const [loadError, setLoadError] = useState<Problem | null>(null);
  const [tick, setTick] = useState(0);
  const tills = useLoad<Till[]>(mine || !loaded ? null : `${BASE}/tills`);
  const action = useAction();
  const [tillCode, setTillCode] = useState("");
  const [direction, setDirection] = useState<"VAULT_TO_TILL" | "TILL_TO_VAULT">("VAULT_TO_TILL");
  const [amount, setAmount] = useState("");
  const [transferKey, setTransferKey] = useState(newIdempotencyKey);
  const [counted, setCounted] = useState("");
  const [quantities, setQuantities] = useState<Record<string, string>>({});
  const [notice, setNotice] = useState<string | null>(null);
  const denominations = useLoad<Denomination[]>(mine ? `${BASE}/denominations?currency=${mine.currency}` : null);
  const notes = denominations.data ?? [];
  const byNote = notes.length > 0;
  const tally = noteCount(notes, quantities);

  useEffect(() => {
    let active = true;
    api.get<TillSession>(`${BASE}/till-sessions/mine`)
      .then((s) => { if (active) { setMine(s); setLoadError(null); } })
      .catch((e: unknown) => {
        if (!active) return;
        if (e instanceof ApiError && e.problem.status === 404) { setMine(null); setLoadError(null); }
        else setLoadError(toProblem(e));
      })
      .finally(() => active && setLoaded(true));
    return () => { active = false; };
  }, [api, tick]);
  const reload = useCallback(() => { setTick((t) => t + 1); onChange?.(); }, [onChange]);

  async function open(e: FormEvent) {
    e.preventDefault();
    const s = await action.run(() => api.post<TillSession>(`${BASE}/till-sessions`, { tillCode }));
    if (s) { setNotice(`Till ${s.tillCode} is open.`); reload(); }
  }

  async function transfer(e: FormEvent) {
    e.preventDefault();
    if (!mine) return;
    const t = await action.run(() => api.post<Transfer>(`${BASE}/till-sessions/${mine.sessionId}/transfers`, {
      idempotencyKey: transferKey, direction, amount,
    }));
    if (t) {
      setTransferKey(newIdempotencyKey());
      setAmount("");
      setNotice(`Transfer of ${t.amount} ${t.currency} is waiting for a supervisor.`);
      reload();
    }
  }

  async function close(e: FormEvent) {
    e.preventDefault();
    if (!mine) return;
    const body = byNote ? { countedAmount: tally.total, denominations: tally.lines } : { countedAmount: counted };
    const s = await action.run(() => api.post<TillSession>(`${BASE}/till-sessions/${mine.sessionId}/close`, body));
    if (s) {
      setCounted("");
      setQuantities({});
      setNotice(s.status === "CLOSED" ? "Till balanced and closed." : `Count differs by ${s.variance}; a supervisor must approve it.`);
      reload();
    }
  }

  return (
    <Section title="My till">
      <ProblemBox problem={loadError ?? tills.error ?? action.error} />
      {notice && <p className="ok" role="status">{notice}</p>}
      {!loaded ? <Loading /> : !mine ? (
        <form className="search" onSubmit={(e) => void open(e)}>
          <label>Till
            <select aria-label="Till" value={tillCode} onChange={(e) => setTillCode(e.target.value)} required>
              <option value="">Choose a till</option>
              {(tills.data ?? []).filter((t) => t.active && !t.openedBy).map((t) => (
                <option key={t.tillCode} value={t.tillCode}>{t.tillCode} ({t.branchCode})</option>
              ))}
            </select>
          </label>
          <button type="submit" disabled={action.busy || !tillCode}>Open till</button>
        </form>
      ) : (
        <>
          <dl className="facts">
            <dt>Till</dt><dd>{mine.tillCode} - {mine.branchCode}</dd>
            <dt>Business date</dt><dd>{mine.businessDate}</dd>
            <dt>Status</dt><dd><Status value={mine.status} /></dd>
            <dt>Cash expected in till</dt><dd><Money amount={mine.expectedCash} currency={mine.currency} /></dd>
            {mine.maxCash && <><dt>Till limit</dt><dd><Money amount={mine.maxCash} currency={mine.currency} /></dd></>}
            {mine.status === "CLOSING" && (<><dt>Counted</dt><dd><Money amount={mine.countedAmount} currency={mine.currency} /></dd>
              <dt>Difference</dt><dd><Money amount={mine.variance} currency={mine.currency} /> - waiting for a supervisor</dd>
              {(mine.countLines?.length ?? 0) > 0 && <><dt>Notes and coins</dt><dd>{(mine.countLines ?? [])
                .map((l) => `${l.quantity} x ${formatAmount(l.denomination)}`).join(", ")}</dd></>}</>)}
            {(mine.pendingTransactions ?? 0) + (mine.pendingTransfers ?? 0) > 0 && (
              <><dt>Waiting for approval</dt><dd>{mine.pendingTransactions ?? 0} cash transaction(s), {mine.pendingTransfers ?? 0} transfer(s)</dd></>)}
          </dl>
          {mine.overLimitBy && (
            <p className="warning" role="alert">The till holds {formatAmount(mine.overLimitBy)} more than its limit of{" "}
              {formatAmount(mine.maxCash)}: return cash to the vault.</p>
          )}
          {mine.status === "OPEN" && (
            <>
              <form className="search" onSubmit={(e) => void transfer(e)}>
                <label>Vault transfer
                  <select value={direction} onChange={(e) => setDirection(e.target.value as typeof direction)}>
                    <option value="VAULT_TO_TILL">Cash from vault to till</option>
                    <option value="TILL_TO_VAULT">Cash from till to vault</option>
                  </select>
                </label>
                <label>Transfer amount<input value={amount} inputMode="decimal" onChange={(e) => setAmount(e.target.value)} /></label>
                <button type="submit" disabled={action.busy || !isAmount(amount)}>Request transfer</button>
              </form>
              {byNote ? (
                <form onSubmit={(e) => void close(e)}>
                  <NoteCountTable notes={notes} quantities={quantities} onChange={setQuantities} caption="Closing count, note by note" />
                  <button type="submit" disabled={action.busy || !tally.ok || tally.lines.length === 0}>
                    Count and close till</button>
                </form>
              ) : (
                <form className="search" onSubmit={(e) => void close(e)}>
                  <label>Counted cash<input value={counted} inputMode="decimal" onChange={(e) => setCounted(e.target.value)} /></label>
                  <button type="submit" disabled={action.busy || !isAmount(counted)}>Count and close till</button>
                </form>
              )}
            </>
          )}
        </>
      )}
    </Section>
  );
}

/** Supervisor queues: vault transfers to approve and till counts with a difference. */
export function TillApprovals() {
  const api = useApi();
  const { session } = useAuth();
  const transfers = useLoad<Transfer[]>(`${BASE}/cash-transfers`);
  const closing = useLoad<TillSession[]>(`${BASE}/till-sessions/closing`);
  const action = useAction();
  const [notes, setNotes] = useState<Record<string, string>>({});
  const me = session ? actorOf(session) : "";
  const note = (id: string | undefined) => (notes[id ?? ""] ?? "").trim();
  const setNote = (id: string | undefined, v: string) => setNotes({ ...notes, [id ?? ""]: v });

  async function decideTransfer(t: Transfer, kind: "approve" | "reject") {
    if (await action.run(() => api.post(`${BASE}/cash-transfers/${t.transferId}/${kind}`, { reason: note(t.transferId) || undefined }))) {
      transfers.reload();
    }
  }

  async function decideCount(s: TillSession, kind: "approve-variance" | "recount") {
    if (await action.run(() => api.post(`${BASE}/till-sessions/${s.sessionId}/${kind}`, { reason: note(s.sessionId) }))) {
      closing.reload();
    }
  }

  return (
    <>
      <Section title="Vault transfers awaiting approval">
        <ProblemBox problem={transfers.error ?? action.error} />
        {transfers.loading && !transfers.data ? <Loading /> : !transfers.data?.length ? <Empty>Nothing is waiting.</Empty> : (
          <table>
            <thead><tr><th>Till</th><th>Direction</th><th className="num">Amount</th><th>Requested by</th><th /></tr></thead>
            <tbody>
              {transfers.data.map((t) => (
                <tr key={t.transferId}>
                  <td>{t.tillCode}</td>
                  <td>{t.direction === "VAULT_TO_TILL" ? "Vault to till" : "Till to vault"}</td>
                  <td className="num"><Money amount={t.amount} currency={t.currency} /></td>
                  <td>{t.requestedBy} - {when(t.requestedAt)}</td>
                  <td>{t.requestedBy === me ? <OwnItemNote /> : (
                    <span className="row-actions">
                      <input aria-label={`Reason for transfer ${t.tillCode}`} placeholder="reason (to reject)"
                        value={notes[t.transferId ?? ""] ?? ""} onChange={(e) => setNote(t.transferId, e.target.value)} />
                      <button type="button" disabled={action.busy} onClick={() => void decideTransfer(t, "approve")}>Approve</button>
                      <button type="button" className="secondary" disabled={action.busy || note(t.transferId).length < 3}
                        onClick={() => void decideTransfer(t, "reject")}>Reject</button>
                    </span>
                  )}</td>
                </tr>
              ))}
            </tbody>
          </table>
        )}
      </Section>
      <Section title="Till counts to review">
        <ProblemBox problem={closing.error} />
        {closing.loading && !closing.data ? <Loading /> : !closing.data?.length ? <Empty>No till is waiting.</Empty> : (
          <table>
            <thead><tr><th>Till</th><th>Teller</th><th className="num">Expected</th><th className="num">Counted</th><th className="num">Difference</th><th /></tr></thead>
            <tbody>
              {closing.data.map((s) => (
                <tr key={s.sessionId}>
                  <td>{s.tillCode}</td>
                  <td>{s.teller}{forced(s) && <div className="muted small">
                    counted without the teller by {s.countedBy}: {s.forcedReason}</div>}</td>
                  <td className="num"><Money amount={s.expectedCash} currency={s.currency} /></td>
                  <td className="num"><Money amount={s.countedAmount} currency={s.currency} /></td>
                  <td className="num">{Number(s.variance ?? "0") === 0 ? "level" : <Money amount={s.variance} currency={s.currency} />}</td>
                  <td>{s.teller === me || (forced(s) && s.countedBy === me) ? <OwnItemNote /> : (
                    <span className="row-actions">
                      <input aria-label={`Note for till ${s.tillCode}`} placeholder="note (required)"
                        value={notes[s.sessionId ?? ""] ?? ""} onChange={(e) => setNote(s.sessionId, e.target.value)} />
                      <button type="button" disabled={action.busy || note(s.sessionId).length < 3}
                        onClick={() => void decideCount(s, "approve-variance")}>
                        {Number(s.variance ?? "0") === 0 ? "Accept count" : "Accept difference"}</button>
                      <button type="button" className="secondary" disabled={action.busy || note(s.sessionId).length < 3}
                        onClick={() => void decideCount(s, "recount")}>Send back to recount</button>
                    </span>
                  )}</td>
                </tr>
              ))}
            </tbody>
          </table>
        )}
      </Section>
      <OpenTills onCounted={closing.reload} />
    </>
  );
}

const forced = (s: TillSession) => !!s.countedBy && s.countedBy !== s.teller;

/**
 * Tills still open, which stop end of day. A branch manager or supervisor may count one its teller left open, note by
 * note and with a reason; the count then waits for a second person.
 */
function OpenTills({ onCounted }: { onCounted: () => void }) {
  const api = useApi();
  const { session } = useAuth();
  const me = session ? actorOf(session) : "";
  const open = useLoad<TillSession[]>(`${BASE}/till-sessions/open`);
  const [chosen, setChosen] = useState<TillSession | null>(null);
  const denominations = useLoad<Denomination[]>(chosen ? `${BASE}/denominations?currency=${chosen.currency}` : null);
  const [quantities, setQuantities] = useState<Record<string, string>>({});
  const [reason, setReason] = useState("");
  const [notice, setNotice] = useState<string | null>(null);
  const action = useAction();
  const notes = denominations.data ?? [];
  const tally = noteCount(notes, quantities);

  async function record(e: FormEvent) {
    e.preventDefault();
    if (!chosen) return;
    const r = await action.run(() => api.post<TillSession>(`${BASE}/till-sessions/${chosen.sessionId}/forced-count`,
      { reason: reason.trim(), denominations: tally.lines }));
    if (r) {
      const v = Number(r.variance ?? "0");
      setNotice(`Till ${r.tillCode} counted without ${r.teller}: ${formatAmount(r.countedAmount)} against `
        + `${formatAmount(r.expectedCash)}${v === 0 ? ", level" : `, difference ${formatAmount(r.variance)}`}. `
        + "Another branch manager or supervisor must review it.");
      setChosen(null);
      setQuantities({});
      setReason("");
      open.reload();
      onCounted();
    }
  }

  return (
    <Section title="Tills still open">
      <ProblemBox problem={open.error ?? denominations.error ?? action.error} />
      {notice && <p className="ok" role="status">{notice}</p>}
      {open.loading && !open.data ? <Loading /> : !open.data?.length ? <Empty>Every till is closed or being reviewed.</Empty> : (
        <table>
          <caption>End of day waits for these tills</caption>
          <thead><tr><th>Till</th><th>Teller</th><th>Opened</th><th className="num">Cash by the ledger</th><th>Waiting</th><th /></tr></thead>
          <tbody>{open.data.map((s) => (
            <tr key={s.sessionId}>
              <td>{s.tillCode}</td>
              <td>{s.teller}</td>
              <td>{s.businessDate}<div className="muted small">{when(s.openedAt)}</div></td>
              <td className="num"><Money amount={s.expectedCash} currency={s.currency} /></td>
              <td>{(s.pendingTransactions ?? 0) + (s.pendingTransfers ?? 0) > 0
                ? <span className="warning">{s.pendingTransactions} transactions, {s.pendingTransfers} transfers to decide first</span>
                : ""}</td>
              <td>{s.teller === me ? <span className="muted">your till</span> : (
                <button type="button" className="secondary" disabled={action.busy}
                  onClick={() => { setChosen(s); setQuantities({}); setReason(""); setNotice(null); }}>
                  Count {s.tillCode} without the teller</button>
              )}</td>
            </tr>
          ))}</tbody>
        </table>
      )}
      {chosen && (
        <form onSubmit={(e) => void record(e)}>
          {denominations.loading && !denominations.data ? <Loading /> : (
            <NoteCountTable notes={notes} quantities={quantities} onChange={setQuantities} labelPrefix="Till "
              caption={`Count of till ${chosen.tillCode} without ${chosen.teller}, note by note`} />
          )}
          <label>Why the teller is not counting
            <input value={reason} onChange={(e) => setReason(e.target.value)} placeholder="e.g. teller left without closing" />
          </label>
          <span className="row-actions">
            <button type="submit" disabled={action.busy || !tally.ok || tally.lines.length === 0 || reason.trim().length < 3}>
              Record count without the teller</button>
            <button type="button" className="secondary" onClick={() => setChosen(null)}>Cancel</button>
          </span>
        </form>
      )}
    </Section>
  );
}

/** Every till's cash against its limit; a supervisor sets the limits. */
export function TillLimits() {
  const api = useApi();
  const { session } = useAuth();
  const canSet = hasAnyRole(session, "SUPERVISOR");
  const tills = useLoad<Till[]>(`${BASE}/tills`);
  const action = useAction();
  const [limits, setLimits] = useState<Record<string, string>>({});
  const [notice, setNotice] = useState<string | null>(null);

  async function save(t: Till) {
    const value = (limits[t.tillCode ?? ""] ?? "").trim();
    const r = await action.run(() => api.put<Till>(`${BASE}/tills/${t.tillCode}/limit`, { maxCash: value }));
    if (r) {
      setNotice(`Limit of ${r.tillCode} set to ${formatAmount(r.maxCash)}.`);
      setLimits({ ...limits, [t.tillCode ?? ""]: "" });
      tills.reload();
    }
  }

  return (
    <Section title="Till cash and limits">
      <ProblemBox problem={tills.error ?? action.error} />
      {notice && <p className="ok" role="status">{notice}</p>}
      {tills.loading && !tills.data ? <Loading /> : !tills.data?.length ? <Empty>No tills.</Empty> : (
        <table>
          <thead><tr><th>Till</th><th>Teller</th><th className="num">Cash held</th><th className="num">Limit</th><th>Over by</th>
            {canSet && <th />}</tr></thead>
          <tbody>{tills.data.map((t) => {
            const value = (limits[t.tillCode ?? ""] ?? "").trim();
            return (
              <tr key={t.tillCode}>
                <td>{t.tillCode} ({t.branchCode})</td><td>{t.openedBy ?? ""}</td>
                <td className="num"><Money amount={t.cashHeld} currency={t.currency} /></td>
                <td className="num">{t.maxCash ? <Money amount={t.maxCash} currency={t.currency} /> : <span className="muted">none</span>}
                  {t.limitSetBy && <div className="muted small">{t.limitSetBy}, {when(t.limitSetAt)}</div>}</td>
                <td>{t.overLimitBy ? <span className="warning">{formatAmount(t.overLimitBy)}</span> : ""}</td>
                {canSet && (
                  <td><span className="row-actions">
                    <input aria-label={`New limit for ${t.tillCode}`} inputMode="decimal" size={10} value={limits[t.tillCode ?? ""] ?? ""}
                      onChange={(e) => setLimits({ ...limits, [t.tillCode ?? ""]: e.target.value })} />
                    <button type="button" disabled={action.busy || !isAmount(value) || toCents(value) === 0n}
                      onClick={() => void save(t)}>Set limit</button>
                  </span></td>
                )}
              </tr>
            );
          })}</tbody>
        </table>
      )}
    </Section>
  );
}
