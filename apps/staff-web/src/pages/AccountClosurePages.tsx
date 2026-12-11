import { useState, type FormEvent } from "react";
import { Link } from "react-router";
import { useApi } from "../api/ApiContext";
import { newIdempotencyKey, type Schemas } from "../api/client";
import { useAuth } from "../auth/AuthContext";
import { actorOf, hasAnyRole } from "../auth/session";
import { Empty, Loading, Money, OwnItemNote, ProblemBox, Section, Status, when } from "../components/ui";
import { useAction, useLoad } from "../hooks";
import { formatAmount } from "../money";

type Quote = Schemas["ClosureQuote"];
type Closure = Schemas["ClosureView"];

const BASE = "/api/v1/savings";

function payoutText(c: Closure) {
  return c.payoutMethod === "CASH" ? `cash from till ${c.tillCode ?? ""}` : `into account ${c.payoutAccountNumber ?? ""}`;
}

/**
 * On the account page: what closing this account pays today (balance and interest since the last monthly credit, less
 * tax), what stops it, and the request. A branch manager or supervisor who did not ask approves it.
 */
export function CloseAccountPanel({ accountNumber, onDone }: { accountNumber: string; onDone: () => void }) {
  const api = useApi();
  const quote = useLoad<Quote>(`${BASE}/accounts/${encodeURIComponent(accountNumber)}/closure-quote`);
  const action = useAction();
  const [open, setOpen] = useState(false);
  const [method, setMethod] = useState<"TRANSFER" | "CASH">("TRANSFER");
  const [target, setTarget] = useState("");
  const [reason, setReason] = useState("");
  const [key, setKey] = useState(newIdempotencyKey);
  const [notice, setNotice] = useState<string | null>(null);
  const q = quote.data;
  const targets = q?.payoutAccounts ?? [];
  const chosenTarget = target || targets[0] || "";

  async function submit(e: FormEvent) {
    e.preventDefault();
    const r = await action.run(() => api.post<Closure>(`${BASE}/account-closures`, {
      idempotencyKey: key, accountNumber, reason: reason.trim(), payoutMethod: method,
      payoutAccountNumber: method === "TRANSFER" ? chosenTarget : undefined,
    }));
    if (r) {
      setNotice(`Closure of ${r.accountNumber} asked for: ${formatAmount(r.payout)} ${payoutText(r)} if approved today. `
        + "A branch manager or supervisor who did not ask must approve it.");
      setOpen(false);
      setReason("");
      setKey(newIdempotencyKey());
      onDone();
    }
  }

  return (
    <Section title="Close this account">
      <ProblemBox problem={quote.error ?? action.error} />
      {notice && <p className="ok" role="status">{notice}</p>}
      {quote.loading && !q ? <Loading /> : q && (
        <>
          <dl className="facts">
            <div><dt>Balance</dt><dd><Money amount={q.balance} currency={q.currency} /></dd></div>
            <div><dt>Interest since last credit</dt><dd><Money amount={q.interestGross} currency={q.currency} /></dd></div>
            <div><dt>Withholding tax</dt><dd><Money amount={q.interestTax} currency={q.currency} /></dd></div>
            <div><dt>Paid to the member today</dt><dd><strong><Money amount={q.payout} currency={q.currency} /></strong></dd></div>
          </dl>
          {q.blockers?.length ? (
            <div className="warning" role="alert"><p>Before this account can close:</p>
              <ul>{q.blockers.map((b) => <li key={b}>{b}</li>)}</ul></div>
          ) : !open ? (
            <button type="button" className="secondary" onClick={() => { setOpen(true); setNotice(null); }}>Ask to close account</button>
          ) : (
            <form onSubmit={(e) => void submit(e)}>
              <fieldset>
                <legend>Pay the member</legend>
                <label><input type="radio" name="payout" checked={method === "TRANSFER"} onChange={() => setMethod("TRANSFER")}
                  disabled={!targets.length} /> Into another of the member's accounts</label>
                <label><input type="radio" name="payout" checked={method === "CASH"} onChange={() => setMethod("CASH")} />
                  {" "}In cash from my till</label>
              </fieldset>
              {method === "TRANSFER" && (targets.length ? (
                <label>Receiving account
                  <select value={chosenTarget} onChange={(e) => setTarget(e.target.value)}>
                    {targets.map((t) => <option key={t} value={t}>{t}</option>)}
                  </select>
                </label>
              ) : <p className="muted">The member has no other active account at this branch; pay in cash.</p>)}
              <label>Reason<input value={reason} onChange={(e) => setReason(e.target.value)} placeholder="e.g. member consolidating accounts" /></label>
              <span className="row-actions">
                <button type="submit" disabled={action.busy || reason.trim().length < 3 || (method === "TRANSFER" && !chosenTarget)}>
                  Ask to close</button>
                <button type="button" className="secondary" onClick={() => setOpen(false)}>Cancel</button>
              </span>
            </form>
          )}
        </>
      )}
    </Section>
  );
}

/** Closures waiting for a decision, and those decided recently. */
export function AccountClosuresPage() {
  const api = useApi();
  const { session } = useAuth();
  const me = session ? actorOf(session) : "";
  const canDecide = hasAnyRole(session, "BRANCH_MANAGER", "SUPERVISOR");
  const waiting = useLoad<Closure[]>(`${BASE}/account-closures?status=REQUESTED`);
  const recent = useLoad<Closure[]>(`${BASE}/account-closures?status=APPROVED`);
  const action = useAction();
  const [reasons, setReasons] = useState<Record<string, string>>({});
  const [notice, setNotice] = useState<string | null>(null);

  async function act(c: Closure, how: "approve" | "reject" | "cancel") {
    const reason = (reasons[c.closureId ?? ""] ?? "").trim();
    const r = await action.run(() => api.post<Closure>(`${BASE}/account-closures/${c.closureId}/${how}`,
      how === "approve" ? undefined : { reason }));
    if (r) {
      setNotice(how === "approve"
        ? `Account ${r.accountNumber} closed: ${formatAmount(r.payout)} paid ${payoutText(r)}.`
        : `Closure of ${r.accountNumber} ${how === "reject" ? "rejected" : "cancelled"}.`);
      waiting.reload();
      recent.reload();
    }
  }

  return (
    <>
      <h1>Account closures</h1>
      <p className="muted">Close an account from its page. The member stays; to leave the Sacco use Members leaving.</p>
      {notice && <p className="ok" role="status">{notice}</p>}
      <ProblemBox problem={waiting.error ?? recent.error ?? action.error} />
      <Section title="Waiting for a decision">
        {waiting.loading && !waiting.data ? <Loading /> : !waiting.data?.length ? <Empty>No closures waiting.</Empty> : (
          <table>
            <thead><tr><th>Account</th><th>Asked by</th><th>Reason</th><th className="num">Paid today</th><th>Paid</th><th /></tr></thead>
            <tbody>{waiting.data.map((c) => {
              const reason = (reasons[c.closureId ?? ""] ?? "").trim();
              const mine = c.requestedBy === me;
              return (
                <tr key={c.closureId}>
                  <td><Link to={`/accounts/${c.accountNumber}`}>{c.accountNumber}</Link><div className="muted small">{c.customerNumber}</div></td>
                  <td>{c.requestedBy}<div className="muted small">{when(c.requestedAt)}</div></td>
                  <td>{c.reason}</td>
                  <td className="num"><Money amount={c.payout} currency={c.currency} />
                    <div className="muted small">interest {formatAmount(c.interestGross)}, tax {formatAmount(c.interestTax)}</div></td>
                  <td>{payoutText(c)}{c.blockers?.length ? <div className="warning">{c.blockers.join("; ")}</div> : null}</td>
                  <td>
                    <span className="row-actions">
                      <input aria-label={`Reason for ${c.accountNumber}`} placeholder="reason (reject or cancel)"
                        value={reasons[c.closureId ?? ""] ?? ""} onChange={(e) => setReasons({ ...reasons, [c.closureId ?? ""]: e.target.value })} />
                      {canDecide && !mine && <button type="button" disabled={action.busy || !!c.blockers?.length}
                        onClick={() => void act(c, "approve")}>Approve closure</button>}
                      {canDecide && !mine && <button type="button" className="secondary" disabled={action.busy || reason.length < 3}
                        onClick={() => void act(c, "reject")}>Reject</button>}
                      <button type="button" className="secondary" disabled={action.busy || reason.length < 3}
                        onClick={() => void act(c, "cancel")}>Cancel request</button>
                    </span>
                    {canDecide && mine && <OwnItemNote />}
                  </td>
                </tr>
              );
            })}</tbody>
          </table>
        )}
      </Section>
      <Section title="Closed recently">
        {!recent.data?.length ? <Empty>No accounts closed.</Empty> : (
          <table className="compact">
            <thead><tr><th>Account</th><th>Date</th><th className="num">Balance</th><th className="num">Interest</th><th className="num">Tax</th>
              <th className="num">Paid</th><th>How</th><th>Approved by</th><th>Status</th></tr></thead>
            <tbody>{recent.data.map((c) => (
              <tr key={c.closureId}>
                <td>{c.accountNumber}</td><td>{c.businessDate}</td>
                <td className="num"><Money amount={c.balance} /></td><td className="num"><Money amount={c.interestGross} /></td>
                <td className="num"><Money amount={c.interestTax} /></td><td className="num"><Money amount={c.payout} /></td>
                <td>{payoutText(c)}</td><td>{c.decidedBy}</td><td><Status value={c.status} /></td>
              </tr>
            ))}</tbody>
          </table>
        )}
      </Section>
    </>
  );
}
