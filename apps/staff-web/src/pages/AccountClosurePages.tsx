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
type ClosureSettings = Schemas["ClosureSettingsView"];
type PayoutMethod = "TRANSFER" | "CASH" | "MPESA" | "BANK";

const BASE = "/api/v1/savings";

function payoutText(c: Closure) {
  switch (c.payoutMethod) {
    case "CASH": return `cash from till ${c.tillCode ?? ""}`;
    case "MPESA": return `by M-Pesa to ${c.msisdnMasked ?? ""}`;
    case "BANK": return `by bank transfer to ${c.bankName ?? ""} ${c.bankAccount ?? ""}`;
    default: return `into account ${c.payoutAccountNumber ?? ""}`;
  }
}

const ACCOUNT_NUMBER = /^[A-Za-z0-9-]{4,34}$/;

/**
 * On the account page: what closing this account pays today (balance and interest since the last monthly credit, less
 * tax), what stops it, and the request. A branch manager or supervisor who did not ask approves it.
 */
export function CloseAccountPanel({ accountNumber, onDone }: { accountNumber: string; onDone: () => void }) {
  const api = useApi();
  const quote = useLoad<Quote>(`${BASE}/accounts/${encodeURIComponent(accountNumber)}/closure-quote`);
  const action = useAction();
  const [open, setOpen] = useState(false);
  const [method, setMethod] = useState<PayoutMethod>("TRANSFER");
  const [bankName, setBankName] = useState("");
  const [bankAccount, setBankAccount] = useState("");
  const [bankAccountName, setBankAccountName] = useState("");
  const [target, setTarget] = useState("");
  const [reason, setReason] = useState("");
  const [key, setKey] = useState(newIdempotencyKey);
  const [notice, setNotice] = useState<string | null>(null);
  const q = quote.data;
  const targets = q?.payoutAccounts ?? [];
  const chosenTarget = target || targets[0] || "";
  const offered = (q?.payoutMethods ?? ["TRANSFER", "CASH"]) as PayoutMethod[];
  const bankReady = bankName.trim().length >= 2 && ACCOUNT_NUMBER.test(bankAccount.replace(/ /g, ""))
    && bankAccountName.trim().length >= 3;
  const destinationReady = method === "TRANSFER" ? !!chosenTarget : method === "BANK" ? bankReady : true;

  async function submit(e: FormEvent) {
    e.preventDefault();
    const r = await action.run(() => api.post<Closure>(`${BASE}/account-closures`, {
      idempotencyKey: key, accountNumber, reason: reason.trim(), payoutMethod: method,
      payoutAccountNumber: method === "TRANSFER" ? chosenTarget : undefined,
      ...(method === "BANK" ? { bankName: bankName.trim(), bankAccount: bankAccount.trim(), bankAccountName: bankAccountName.trim() } : {}),
    }));
    if (r) {
      setNotice(`Closure of ${r.accountNumber} asked for: ${formatAmount(r.payout)} ${payoutText(r)} if approved today`
        + (Number(r.fee ?? 0) > 0 ? ` (after a closure fee of ${formatAmount(r.fee)}). ` : ". ")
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
            {Number(q.fee ?? 0) > 0 && <div><dt>Closure fee</dt><dd><Money amount={q.fee} currency={q.currency} /></dd></div>}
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
                {offered.includes("MPESA") && <label><input type="radio" name="payout" checked={method === "MPESA"}
                  onChange={() => setMethod("MPESA")} /> By M-Pesa to {q.msisdnMasked}</label>}
                {offered.includes("BANK") && <label><input type="radio" name="payout" checked={method === "BANK"}
                  onChange={() => setMethod("BANK")} /> By bank transfer</label>}
              </fieldset>
              {method === "MPESA" && <p className="muted">Finance or operations pays it from the M-Pesa portal after approval and
                records the receipt.</p>}
              {method === "BANK" && (
                <>
                  <label>Bank<input value={bankName} onChange={(e) => setBankName(e.target.value)} maxLength={60} /></label>
                  <label>Bank account number<input value={bankAccount} onChange={(e) => setBankAccount(e.target.value)} maxLength={40} /></label>
                  <label>Name on the bank account<input value={bankAccountName} onChange={(e) => setBankAccountName(e.target.value)}
                    maxLength={100} /></label>
                </>
              )}
              {method === "TRANSFER" && (targets.length ? (
                <label>Receiving account
                  <select value={chosenTarget} onChange={(e) => setTarget(e.target.value)}>
                    {targets.map((t) => <option key={t} value={t}>{t}</option>)}
                  </select>
                </label>
              ) : <p className="muted">The member has no other active account at this branch; pay in cash.</p>)}
              <label>Reason<input value={reason} onChange={(e) => setReason(e.target.value)} placeholder="e.g. member consolidating accounts" /></label>
              <span className="row-actions">
                <button type="submit" disabled={action.busy || reason.trim().length < 3 || !destinationReady}>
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

/**
 * Closures waiting for a decision, M-Pesa and bank payouts waiting to be paid (finance or operations record the payment),
 * those closed recently, and the closure settings (set by finance).
 */
export function AccountClosuresPage() {
  const api = useApi();
  const { session } = useAuth();
  const me = session ? actorOf(session) : "";
  const canDecide = hasAnyRole(session, "BRANCH_MANAGER", "SUPERVISOR");
  const canPay = hasAnyRole(session, "FINANCE", "OPERATIONS");
  const isFinance = hasAnyRole(session, "FINANCE");
  const settings = useLoad<ClosureSettings>(`${BASE}/closure-settings`);
  const awaiting = useLoad<Closure[]>(canPay ? `${BASE}/account-closures?awaitingPayment=true` : null);
  const [refs, setRefs] = useState<Record<string, string>>({});
  const [codes, setCodes] = useState<Record<string, string>>({});
  const [payable, setPayable] = useState<string | null>(null);
  const [bank, setBank] = useState<string | null>(null);
  const [fee, setFee] = useState<string | null>(null);
  const [feeIncome, setFeeIncome] = useState<string | null>(null);
  const [maxDays, setMaxDays] = useState<string | null>(null);
  const payableValue = payable ?? settings.data?.payoutsPayableAccount ?? "";
  const bankValue = bank ?? settings.data?.bankAccount ?? "";
  const feeValue = fee ?? settings.data?.fee ?? "0.00";
  const feeIncomeValue = feeIncome ?? settings.data?.feeIncomeAccount ?? "";
  const maxDaysValue = maxDays ?? String(settings.data?.maxPayoutDays ?? 5);
  const maxDaysOk = /^\d{1,2}$/.test(maxDaysValue) && Number(maxDaysValue) >= 1 && Number(maxDaysValue) <= 60;
  const feeOk = /^\d{1,6}(\.\d{1,2})?$/.test(feeValue.trim()) && Number(feeValue) <= 100000;
  const settingsOk = feeOk && maxDaysOk && (Number(feeValue) === 0 || feeIncomeValue.trim() !== "") && (bankValue.trim() === "" || payableValue.trim() !== "");
  const waiting = useLoad<Closure[]>(`${BASE}/account-closures?status=REQUESTED`);
  const recent = useLoad<Closure[]>(`${BASE}/account-closures?status=APPROVED`);
  const action = useAction();
  const [reasons, setReasons] = useState<Record<string, string>>({});
  const [notice, setNotice] = useState<string | null>(null);

  async function saveSettings(e: FormEvent) {
    e.preventDefault();
    const r = await action.run(() => api.put<ClosureSettings>(`${BASE}/closure-settings`, {
      payoutsPayableAccount: payableValue.trim() || undefined, bankAccount: bankValue.trim() || undefined, fee: feeValue.trim(),
      feeIncomeAccount: feeIncomeValue.trim() || undefined, maxPayoutDays: Number(maxDaysValue) }));
    if (r) {
      setPayable(null);
      setBank(null);
      setFee(null);
      setFeeIncome(null);
      setMaxDays(null);
      setNotice("Closure settings saved.");
      settings.reload();
    }
  }

  async function pay(c: Closure) {
    const id = c.closureId ?? "";
    const r = await action.run(() => api.post<Closure>(`${BASE}/account-closures/${id}/payment`, {
      reference: (refs[id] ?? "").trim(), shortCode: c.payoutMethod === "MPESA" ? (codes[id] ?? "").trim() : undefined }));
    if (r) {
      setNotice(`Payment of ${formatAmount(r.payout)} for account ${r.accountNumber} recorded (${r.paidReference ?? ""}).`);
      awaiting.reload();
      recent.reload();
      settings.reload();
    }
  }

  async function act(c: Closure, how: "approve" | "reject" | "cancel") {
    const reason = (reasons[c.closureId ?? ""] ?? "").trim();
    const r = await action.run(() => api.post<Closure>(`${BASE}/account-closures/${c.closureId}/${how}`,
      how === "approve" ? undefined : { reason }));
    if (r) {
      setNotice(how === "approve"
        ? r.payoutStatus === "AWAITING_PAYMENT"
          ? `Account ${r.accountNumber} closed: ${formatAmount(r.payout)} to be paid ${payoutText(r)}; finance or operations records the payment.`
          : `Account ${r.accountNumber} closed: ${formatAmount(r.payout)} paid ${payoutText(r)}.`
        : `Closure of ${r.accountNumber} ${how === "reject" ? "rejected" : "cancelled"}.`);
      waiting.reload();
      recent.reload();
      awaiting.reload();
      settings.reload();
    }
  }

  return (
    <>
      <h1>Account closures</h1>
      <p className="muted">Close an account from its page. The member stays; to leave the Sacco use Members leaving.</p>
      {notice && <p className="ok" role="status">{notice}</p>}
      <ProblemBox problem={waiting.error ?? recent.error ?? awaiting.error ?? settings.error ?? action.error} />
      {Number(settings.data?.payoutsOverdue ?? 0) > 0 && (
        <p className="warning">{settings.data?.payoutsOverdue} closure payout(s) waiting longer than {settings.data?.maxPayoutDays} business
          day(s): pay them and record the payment, or tell the branch manager why they cannot be paid.</p>
      )}
      {Number(settings.data?.payoutsAwaiting ?? 0) > 0 && (
        <p className="warning">{settings.data?.payoutsAwaiting} closure payout(s) of <Money amount={settings.data?.amountAwaiting} /> approved
          and not yet paid.</p>
      )}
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
                    <div className="muted small">interest {formatAmount(c.interestGross)}, tax {formatAmount(c.interestTax)}
                      {Number(c.fee ?? 0) > 0 && `, fee ${formatAmount(c.fee)}`}</div></td>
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
      {canPay && (
        <Section title="Payouts waiting to be paid">
          <p className="muted">Pay from the M-Pesa portal or the bank, then record the receipt or reference here. The person who asked
            for the closure cannot record its payment.</p>
          {awaiting.loading && !awaiting.data ? <Loading /> : !awaiting.data?.length ? <Empty>No payouts waiting.</Empty> : (
            <table>
              <thead><tr><th>Account</th><th>Approved</th><th className="num">Amount</th><th>Pay</th><th /></tr></thead>
              <tbody>{awaiting.data.map((c) => {
                const id = c.closureId ?? "";
                const ref = (refs[id] ?? "").trim();
                const mpesa = c.payoutMethod === "MPESA";
                const ok = mpesa ? /^[A-Za-z0-9]{10}$/.test(ref) && (codes[id] ?? "").trim() !== "" : ref.length >= 4;
                return (
                  <tr key={id}>
                    <td>{c.accountNumber}<div className="muted small">{c.customerNumber}</div></td>
                    <td>{c.businessDate}<div className="muted small">asked by {c.requestedBy}</div>
                      {c.overdue && <div className="warning small">overdue: waiting {c.daysWaiting} business days</div>}</td>
                    <td className="num"><Money amount={c.payout} currency={c.currency} /></td>
                    <td>{payoutText(c)}{c.bankAccountName && <div className="muted small">{c.bankAccountName}</div>}</td>
                    <td>
                      <span className="row-actions">
                        <input aria-label={`${mpesa ? "M-Pesa receipt" : "Bank reference"} for ${c.accountNumber}`}
                          placeholder={mpesa ? "M-Pesa receipt" : "bank reference"} value={refs[id] ?? ""}
                          onChange={(e) => setRefs({ ...refs, [id]: e.target.value })} />
                        {mpesa && <input aria-label={`B2C short code for ${c.accountNumber}`} placeholder="B2C short code"
                          value={codes[id] ?? ""} onChange={(e) => setCodes({ ...codes, [id]: e.target.value })} />}
                        <button type="button" disabled={action.busy || !ok || c.requestedBy === me}
                          onClick={() => void pay(c)}>Record payment</button>
                      </span>
                      {c.requestedBy === me && <OwnItemNote />}
                    </td>
                  </tr>
                );
              })}</tbody>
            </table>
          )}
        </Section>
      )}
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
                <td>{payoutText(c)}{c.payoutStatus && <div className="small"><Status value={c.payoutStatus} />
                  {c.paidReference && ` ${c.paidReference}`}</div>}</td><td>{c.decidedBy}</td><td><Status value={c.status} /></td>
              </tr>
            ))}</tbody>
          </table>
        )}
      </Section>
      <Section title="Closure settings">
        {settings.loading && !settings.data ? <Loading /> : isFinance ? (
          <form className="form" onSubmit={(e) => void saveSettings(e)}>
            <label>Closure payouts payable account<input value={payableValue} onChange={(e) => setPayable(e.target.value)} maxLength={40} /></label>
            <label>Bank account bank payouts are paid from<input value={bankValue} onChange={(e) => setBank(e.target.value)} maxLength={40} /></label>
            <label>Closure fee<input value={feeValue} onChange={(e) => setFee(e.target.value)} inputMode="decimal" /></label>
            <label>Closure fee income account<input value={feeIncomeValue} onChange={(e) => setFeeIncome(e.target.value)} maxLength={40} /></label>
            <label>Most business days a payout may wait<input value={maxDaysValue} onChange={(e) => setMaxDays(e.target.value)} inputMode="numeric" /></label>
            <p className="muted small">M-Pesa payouts need the payable account; bank payouts also need the bank account. The fee is never more
              than what the account pays out.</p>
            <div className="actions"><button type="submit" disabled={action.busy || !settingsOk}>Save closure settings</button></div>
          </form>
        ) : (
          <p>{settings.data?.payoutsPayableAccount
            ? `M-Pesa payouts${settings.data.bankAccount ? " and bank payouts" : ""} are offered.`
            : "Finance has not set up M-Pesa or bank payouts."}
            {" "}Closure fee: {formatAmount(settings.data?.fee ?? "0.00")}. Payouts may wait {settings.data?.maxPayoutDays ?? 5} business day(s).</p>
        )}
      </Section>
    </>
  );
}
