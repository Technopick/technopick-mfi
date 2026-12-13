import { useState, type FormEvent } from "react";
import { useApi } from "../api/ApiContext";
import { newIdempotencyKey, type Schemas } from "../api/client";
import { useAuth } from "../auth/AuthContext";
import { actorOf, hasAnyRole } from "../auth/session";
import { Empty, Loading, Money, OwnItemNote, ProblemBox, Section, Status, when } from "../components/ui";
import { useAction, useLoad } from "../hooks";

type Order = Schemas["CashOrderView"];
type Settings = Schemas["CashOrderSettingsView"];
type BranchBank = Schemas["BranchBankAccountView"];
type BranchBankChange = Schemas["BranchBankChange"];
const BASE = "/api/v1/savings";
const DIRECTION: Record<string, string> = { TO_BANK: "Bank the vault's cash", FROM_BANK: "Cash for the branch vault" };

/** Head-office cash orders (ADR-0072): banking a vault's excess and ordering cash, through cash in transit. */
export function CashOrdersPage() {
  const api = useApi();
  const { session } = useAuth();
  const me = session ? actorOf(session) : "";
  const isFinance = hasAnyRole(session, "FINANCE");
  const canAsk = hasAnyRole(session, "BRANCH_MANAGER", "OPERATIONS");
  const canDecide = hasAnyRole(session, "OPERATIONS", "SUPERVISOR");
  const canCancel = hasAnyRole(session, "BRANCH_MANAGER", "OPERATIONS", "SUPERVISOR");
  const settings = useLoad<Settings>(`${BASE}/cash-order-settings`);
  const orders = useLoad<Order[]>(`${BASE}/cash-orders`);
  const action = useAction();
  const [notice, setNotice] = useState<string | null>(null);
  const [notes, setNotes] = useState<Record<string, string>>({});
  const note = (id?: string) => (notes[id ?? ""] ?? "").trim();
  const setNote = (id: string | undefined, v: string) => setNotes({ ...notes, [id ?? ""]: v });

  const [cit, setCit] = useState<string | null>(null);
  const [bank, setBank] = useState<string | null>(null);
  const [days, setDays] = useState<string | null>(null);
  const citValue = cit ?? settings.data?.cashInTransitAccount ?? "";
  const bankValue = bank ?? settings.data?.bankAccount ?? "";
  const daysValue = days ?? String(settings.data?.maxTransitDays ?? 2);
  const [counted, setCounted] = useState<Record<string, string>>({});
  const [why, setWhy] = useState<Record<string, string>>({});

  const [key, setKey] = useState(newIdempotencyKey);
  const [branch, setBranch] = useState("");
  const [direction, setDirection] = useState("TO_BANK");
  const [amount, setAmount] = useState("");
  const [reason, setReason] = useState("");
  const ready = branch.trim() !== "" && /^\d{1,13}(\.\d{1,2})?$/.test(amount.trim()) && Number(amount) > 0 && reason.trim().length >= 10;

  function done(message: string) {
    setNotice(message);
    orders.reload();
    settings.reload();
  }

  async function saveSettings(e: FormEvent) {
    e.preventDefault();
    const r = await action.run(() => api.put<Settings>(`${BASE}/cash-order-settings`,
      { cashInTransitAccount: citValue.trim(), bankAccount: bankValue.trim(), maxTransitDays: Number(daysValue) }));
    if (r) {
      setCit(null);
      setBank(null);
      setDays(null);
      done("Cash order accounts saved.");
    }
  }

  async function ask(e: FormEvent) {
    e.preventDefault();
    const r = await action.run(() => api.post<Order>(`${BASE}/cash-orders`, {
      idempotencyKey: key, branchCode: branch.trim(), direction, amount: amount.trim(), reason: reason.trim() }));
    if (r) {
      setKey(newIdempotencyKey());
      setAmount("");
      setReason("");
      done(`${DIRECTION[r.direction ?? ""]} at ${r.branchCode}: ${r.amount} asked for; operations or a supervisor must approve it.`);
    }
  }

  async function step(o: Order, kind: "approve" | "reject" | "cancel" | "dispatch" | "receive") {
    const id = o.orderId ?? "";
    const amountCounted = (counted[id] ?? "").trim();
    const differs = kind === "receive" && amountCounted !== "" && Number(amountCounted) !== Number(o.amount);
    const body = kind === "receive"
      ? { reference: note(o.orderId), ...(differs ? { receivedAmount: amountCounted, differenceReason: (why[id] ?? "").trim() } : {}) }
      : kind === "dispatch" ? { reference: note(o.orderId) } : { reason: note(o.orderId) || undefined };
    const r = await action.run(() => api.post<Order>(`${BASE}/cash-orders/${o.orderId}/${kind}`, body));
    if (r) {
      setNote(o.orderId, "");
      done({
        approve: "Cash order approved; it can now be dispatched.",
        reject: "Cash order rejected.",
        cancel: "Cash order cancelled.",
        dispatch: `${r.amount} dispatched into cash in transit (${r.dispatchReference}).`,
        receive: r.differenceReason
          ? `${r.receivedAmount} of ${r.amount} received (${r.receiveReference}); the difference went to the branch's shortage or overage account.`
          : `${r.amount} received (${r.receiveReference}); the order is complete.`,
      }[kind]);
    }
  }

  function actions(o: Order) {
    const field = (label: string, placeholder: string) => (
      <input aria-label={`${label} for ${o.branchCode} ${o.direction}`} placeholder={placeholder} value={notes[o.orderId ?? ""] ?? ""}
        onChange={(e) => setNote(o.orderId, e.target.value)} />
    );
    if (o.status === "REQUESTED") {
      return (
        <span className="row-actions">
          {field("Note", "note (needed to reject or cancel)")}
          {canDecide && (o.requestedBy === me ? <OwnItemNote /> : (
            <>
              <button type="button" disabled={action.busy} onClick={() => void step(o, "approve")}>Approve order</button>
              <button type="button" className="secondary" disabled={action.busy || note(o.orderId).length < 3}
                onClick={() => void step(o, "reject")}>Reject</button>
            </>
          ))}
          {canCancel && <button type="button" className="secondary" disabled={action.busy || note(o.orderId).length < 3}
            onClick={() => void step(o, "cancel")}>Cancel order</button>}
        </span>
      );
    }
    if (o.status === "APPROVED") {
      return (
        <span className="row-actions">
          {field("Reference", o.direction === "TO_BANK" ? "cash-in-transit seal number" : "bank withdrawal reference")}
          <button type="button" disabled={action.busy || note(o.orderId).length < 3} onClick={() => void step(o, "dispatch")}>Dispatch</button>
          {canCancel && <button type="button" className="secondary" disabled={action.busy || note(o.orderId).length < 3}
            onClick={() => void step(o, "cancel")}>Cancel order</button>}
        </span>
      );
    }
    if (o.status === "DISPATCHED") {
      if (o.dispatchedBy === me) return <span className="muted small">You dispatched it; someone else confirms it arrived.</span>;
      const id = o.orderId ?? "";
      const amountCounted = counted[id] ?? o.amount ?? "";
      const differs = amountCounted.trim() !== "" && Number(amountCounted) !== Number(o.amount);
      const countOk = /^\d{1,13}(\.\d{1,2})?$/.test(amountCounted.trim()) && Number(amountCounted) > 0;
      return (
        <span className="row-actions">
          {field("Reference", o.direction === "TO_BANK" ? "bank deposit slip" : "vault receipt")}
          <input aria-label={`Amount counted for ${o.branchCode} ${o.direction}`} inputMode="decimal" value={amountCounted}
            onChange={(e) => setCounted({ ...counted, [id]: e.target.value })} />
          {differs && <input aria-label={`Reason for the difference for ${o.branchCode} ${o.direction}`} placeholder="why the amount differs"
            value={why[id] ?? ""} onChange={(e) => setWhy({ ...why, [id]: e.target.value })} />}
          <button type="button" disabled={action.busy || note(o.orderId).length < 3 || !countOk
            || (differs && (why[id] ?? "").trim().length < 10)} onClick={() => void step(o, "receive")}>Confirm received</button>
        </span>
      );
    }
    return null;
  }

  const open = (orders.data ?? []).filter((o) => ["REQUESTED", "APPROVED", "DISPATCHED"].includes(o.status ?? ""));
  const closed = (orders.data ?? []).filter((o) => !["REQUESTED", "APPROVED", "DISPATCHED"].includes(o.status ?? ""));
  const table = (rows: Order[], withActions: boolean) => (
    <table>
      <thead><tr><th>Branch</th><th>Order</th><th className="num">Amount</th><th>Status</th><th>Asked</th><th>Steps</th>{withActions && <th />}</tr></thead>
      <tbody>{rows.map((o) => (
        <tr key={o.orderId}>
          <td>{o.branchCode}<div className="muted small">vault <Money amount={o.vaultCash} currency={o.currency} /></div></td>
          <td>{DIRECTION[o.direction ?? ""]}<div className="muted small">{o.reason}</div></td>
          <td className="num"><Money amount={o.amount} currency={o.currency} /></td>
          <td><Status value={o.status ?? ""} />
            {o.overdue && <div className="warning small">overdue: {o.daysInTransit} days in transit</div>}</td>
          <td className="small">{o.requestedBy}, {when(o.requestedAt)}</td>
          <td className="small">
            {o.decidedBy && <div>{o.status === "REJECTED" ? "rejected" : "approved"} by {o.decidedBy}{o.decisionReason ? `: ${o.decisionReason}` : ""}</div>}
            {o.dispatchedBy && <div>dispatched by {o.dispatchedBy} on {o.dispatchDate} ({o.dispatchReference})</div>}
            {o.receivedBy && <div>received by {o.receivedBy} on {o.receiveDate} ({o.receiveReference})
              {o.differenceReason && <>: <Money amount={o.receivedAmount} currency={o.currency} /> counted - {o.differenceReason}</>}</div>}
            {o.cancelledBy && <div>cancelled by {o.cancelledBy}: {o.cancelReason}</div>}
          </td>
          {withActions && <td>{actions(o)}</td>}
        </tr>
      ))}</tbody>
    </table>
  );

  return (
    <>
      <h1>Cash orders</h1>
      <p className="muted">A branch banks the cash its vault does not need, or orders cash from head office. Operations or a supervisor
        who did not ask approves. The cash is in transit from dispatch (with the seal or withdrawal reference) until a different person
        confirms it arrived at the bank or in the vault.</p>
      <ProblemBox problem={action.error ?? settings.error ?? orders.error} />
      {notice && <p className="ok" role="status">{notice}</p>}
      <Section title="Accounts">
        {settings.loading && !settings.data ? <Loading /> : isFinance ? (
          <form className="form" onSubmit={(e) => void saveSettings(e)}>
            <label>Cash-in-transit account<input value={citValue} onChange={(e) => setCit(e.target.value)} maxLength={40} /></label>
            <label>Bank account<input value={bankValue} onChange={(e) => setBank(e.target.value)} maxLength={40} /></label>
            <label>Days cash may stay in transit<input type="number" min={1} max={30} value={daysValue}
              onChange={(e) => setDays(e.target.value)} /></label>
            <div className="actions"><button type="submit" disabled={action.busy || !citValue.trim() || !bankValue.trim()
              || !(Number(daysValue) >= 1 && Number(daysValue) <= 30)}>Save accounts</button></div>
          </form>
        ) : settings.data?.configured ? (
          <p>Cash in transit {settings.data.cashInTransitAccount}; bank {settings.data.bankAccount}.</p>
        ) : <p className="warning">Finance has not set the cash-in-transit and bank accounts yet.</p>}
        {settings.data && <p className="small">In transit now: <Money amount={settings.data.inTransit} />
          {settings.data.configured && ` (allowed ${settings.data.maxTransitDays} days)`}</p>}
        {Number(settings.data?.overdue ?? 0) > 0 && (
          <p className="warning">{settings.data?.overdue} cash order(s) in transit longer than allowed: call the branch and the carrier.</p>
        )}
      </Section>
      {canAsk && settings.data?.configured && (
        <Section title="Ask for a cash order">
          <form onSubmit={(e) => void ask(e)}>
            <div className="form">
              <label>Branch<input value={branch} onChange={(e) => setBranch(e.target.value)} maxLength={16} placeholder="NBO01" /></label>
              <label>Order<select value={direction} onChange={(e) => setDirection(e.target.value)}>
                <option value="TO_BANK">Bank the vault&apos;s cash</option>
                <option value="FROM_BANK">Cash for the branch vault</option>
              </select></label>
              <label>Amount<input inputMode="decimal" value={amount} onChange={(e) => setAmount(e.target.value)} /></label>
              <label className="wide">Reason<input value={reason} onChange={(e) => setReason(e.target.value)} maxLength={300} /></label>
            </div>
            <div className="actions"><button type="submit" disabled={action.busy || !ready}>Ask for cash order</button></div>
          </form>
        </Section>
      )}
      <Section title="Open orders">
        {orders.loading && !orders.data ? <Loading /> : !open.length ? <Empty>No open cash orders.</Empty> : table(open, true)}
      </Section>
      <Section title="History">
        {!closed.length ? <Empty>No finished cash orders.</Empty> : table(closed, false)}
      </Section>
      <BranchBankSection isFinance={isFinance} />
    </>
  );
}

/**
 * A bank account per branch (ADR-0078): cash orders and closure bank payouts asked for at a branch with its own account
 * use it; other branches use the institution's accounts. Finance sets it; every change is kept.
 */
function BranchBankSection({ isFinance }: { isFinance: boolean }) {
  const api = useApi();
  const branches = useLoad<BranchBank[]>(`${BASE}/branch-bank-accounts`);
  const history = useLoad<BranchBankChange[]>(`${BASE}/branch-bank-accounts/history`);
  const action = useAction();
  const [drafts, setDrafts] = useState<Record<string, string>>({});
  const [notice, setNotice] = useState<string | null>(null);

  async function save(branch: string, account: string | null) {
    const r = await action.run(() => api.put<BranchBank>(`${BASE}/branch-bank-accounts/${branch}`, { bankAccount: account }));
    if (r) {
      setNotice(account ? `Branch ${branch} now uses ${account} for cash orders and closure bank payouts.`
        : `Branch ${branch} now uses the institution's bank accounts.`);
      setDrafts({ ...drafts, [branch]: "" });
      branches.reload();
      history.reload();
    }
  }

  return (
    <Section title="Bank account per branch">
      <p className="muted">A branch with its own bank account uses it for cash orders and closure bank payouts asked for from now
        on; orders and closures already asked for keep their account. Other branches use the institution&apos;s accounts.</p>
      <ProblemBox problem={action.error ?? branches.error ?? history.error} />
      {notice && <p className="ok" role="status">{notice}</p>}
      {branches.loading && !branches.data ? <Loading /> : !branches.data?.length ? <Empty>No branches.</Empty> : (
        <table>
          <thead><tr><th>Branch</th><th>Own bank account</th><th>Cash orders use</th><th>Closure bank payouts use</th><th /></tr></thead>
          <tbody>{branches.data.map((b) => {
            const code = b.branchCode ?? "";
            const draft = (drafts[code] ?? "").trim();
            return (
              <tr key={code}>
                <td>{code} {b.branchName}</td>
                <td>{b.bankAccount ?? "none"}{b.updatedBy && <div className="small muted">{b.updatedBy}, {when(b.updatedAt)}</div>}</td>
                <td>{b.cashOrderBank ?? "not set"}</td>
                <td>{b.closureBank ?? "not set"}</td>
                <td>{isFinance && (
                  <span className="row-actions">
                    <input aria-label={`Bank account for ${code}`} placeholder="ledger account" value={drafts[code] ?? ""}
                      onChange={(e) => setDrafts({ ...drafts, [code]: e.target.value })} maxLength={40} />
                    <button type="button" disabled={action.busy || !draft} onClick={() => void save(code, draft)}>Use this account</button>
                    {b.bankAccount && <button type="button" className="secondary" disabled={action.busy}
                      onClick={() => void save(code, null)}>Use the institution&apos;s</button>}
                  </span>
                )}</td>
              </tr>
            );
          })}</tbody>
        </table>
      )}
      {!!history.data?.length && (
        <>
          <h3>Changes</h3>
          <ul className="plain">{history.data.map((h) => (
            <li key={h.changeNo} className="small">{when(h.changedAt)}: {h.branchCode} from {h.from ?? "the institution's"} to{" "}
              {h.to ?? "the institution's"} by {h.changedBy}</li>
          ))}</ul>
        </>
      )}
    </Section>
  );
}
