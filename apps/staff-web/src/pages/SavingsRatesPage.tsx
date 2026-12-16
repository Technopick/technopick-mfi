import { useState, type FormEvent } from "react";
import { useApi } from "../api/ApiContext";
import type { Schemas } from "../api/client";
import { useAuth } from "../auth/AuthContext";
import { actorOf, hasAnyRole } from "../auth/session";
import { Empty, Loading, OwnItemNote, ProblemBox, Section, Status, when } from "../components/ui";
import { useAction, useLoad } from "../hooks";

type Product = Schemas["SavingsProductRatesView"];
type Schedule = Schemas["SavingsRateScheduleView"];
type Exemption = Schemas["TaxExemptionView"];
type TierDraft = { minBalance: string; rate: string };

const BASE = "/api/v1/savings";
const MAX_TIERS = 10;
const MONEY = /^\d{1,15}(\.\d{1,2})?$/;
const RATE = /^\d{1,3}(\.\d{1,6})?$/;

function tiersText(s: Schedule) {
  const t = s.tiers ?? [];
  const only = t.length === 1 ? t[0] : undefined;
  if (only && only.minBalance === "0") return `${only.rate}% on every balance`;
  return t.map((x) => `${x.rate}% from ${x.minBalance}`).join("; ") + (s.tierMethod === "BANDED"
    ? " (banded: each slice of the balance earns its own tier's rate)"
    : " (the whole balance earns the rate of the tier it reaches)");
}

function tiersReady(tiers: TierDraft[]) {
  if (tiers.length < 1 || tiers.length > MAX_TIERS) return false;
  let previous = -1;
  for (const t of tiers) {
    if (!MONEY.test(t.minBalance) || !RATE.test(t.rate) || Number(t.rate) > 100) return false;
    if (Number(t.minBalance) <= previous) return false;
    previous = Number(t.minBalance);
  }
  return true;
}

/** Savings interest rates (ADR-0069): rate changes from a date, tiered by balance, and withholding tax exemptions. */
export function SavingsRatesPage() {
  const api = useApi();
  const { session } = useAuth();
  const me = session ? actorOf(session) : "";
  const isFinance = hasAnyRole(session, "FINANCE");
  const canDecide = hasAnyRole(session, "FINANCE", "SUPERVISOR");
  const products = useLoad<Product[]>(`${BASE}/rates`);
  const exemptions = useLoad<Exemption[]>(`${BASE}/tax-exemptions`);
  const action = useAction();
  const [notice, setNotice] = useState<string | null>(null);
  const [notes, setNotes] = useState<Record<string, string>>({});
  const note = (id: string | undefined) => (notes[id ?? ""] ?? "").trim();
  const setNote = (id: string | undefined, v: string) => setNotes({ ...notes, [id ?? ""]: v });

  // proposal form
  const [product, setProduct] = useState("");
  const [from, setFrom] = useState("");
  const [reason, setReason] = useState("");
  const [tiers, setTiers] = useState<TierDraft[]>([{ minBalance: "0", rate: "" }]);
  const [method, setMethod] = useState<"WHOLE_BALANCE" | "BANDED">("WHOLE_BALANCE");
  const ready = product !== "" && from !== "" && reason.trim().length >= 10 && tiersReady(tiers);

  // exemption form
  const [member, setMember] = useState("");
  const [cert, setCert] = useState("");
  const [why, setWhy] = useState("");
  const [validFrom, setValidFrom] = useState("");
  const [validTo, setValidTo] = useState("");
  const [exemptAccount, setExemptAccount] = useState("");
  const exemptionReady = member.trim() !== "" && cert.trim().length >= 3 && why.trim().length >= 10 && validFrom !== ""
    && (validTo === "" || validTo >= validFrom);

  async function propose(e: FormEvent) {
    e.preventDefault();
    const r = await action.run(() => api.post<Schedule>(`${BASE}/rates`, {
      productCode: product, effectiveFrom: from, reason: reason.trim(), tiers, tierMethod: method,
    }));
    if (r) {
      setNotice(`Rate change for ${r.productCode} from ${r.effectiveFrom} proposed. Another person must approve it before that date.`);
      setReason("");
      setTiers([{ minBalance: "0", rate: "" }]);
      setMethod("WHOLE_BALANCE");
      products.reload();
    }
  }

  async function act(s: Schedule, kind: "approve" | "reject" | "cancel") {
    const done = await action.run(() => api.post<Schedule>(`${BASE}/rates/${s.rateId}/${kind}`, { reason: note(s.rateId) || undefined }));
    if (done) {
      setNotice(kind === "approve" ? `Rate change approved: it applies from ${s.effectiveFrom}.`
        : kind === "reject" ? "Rate change rejected." : "Rate change cancelled: it will not take effect.");
      setNote(s.rateId, "");
      products.reload();
    }
  }

  async function requestExemption(e: FormEvent) {
    e.preventDefault();
    const r = await action.run(() => api.post<Exemption>(`${BASE}/tax-exemptions`, {
      customerNumber: member.trim(), certificateRef: cert.trim(), reason: why.trim(), validFrom, validTo: validTo || undefined,
      accountNumber: exemptAccount.trim() || undefined,
    }));
    if (r) {
      setNotice(`Exemption for ${r.customerNumber} requested. Another person must approve it.`);
      setMember("");
      setCert("");
      setWhy("");
      setExemptAccount("");
      exemptions.reload();
    }
  }

  async function actExemption(x: Exemption, kind: "approve" | "reject" | "revoke") {
    const done = await action.run(() => api.post<Exemption>(`${BASE}/tax-exemptions/${x.exemptionId}/${kind}`,
      { reason: note(x.exemptionId) || undefined }));
    if (done) {
      setNotice(kind === "approve" ? `${x.customerNumber} is exempt from withholding tax on savings interest.`
        : kind === "reject" ? "Exemption rejected." : `Exemption revoked: tax applies to ${x.customerNumber} from today.`);
      setNote(x.exemptionId, "");
      exemptions.reload();
    }
  }

  return (
    <>
      <h1>Savings rates</h1>
      <p className="muted">A rate change applies from a date after today, once a second person approves it. Each tier is a minimum
        balance and a yearly rate; the whole balance earns the rate of the highest tier it reaches, and a balance below the first tier
        earns nothing. Until a product has a rate change in force, its flat rate and minimum balance apply. An approved change can be
        cancelled until its date.</p>
      <ProblemBox problem={action.error ?? products.error ?? exemptions.error} />
      {notice && <p className="ok" role="status">{notice}</p>}
      {isFinance && (
        <Section title="Propose a rate change">
          <form onSubmit={(e) => void propose(e)}>
            <div className="form">
              <label>Product<select value={product} onChange={(e) => setProduct(e.target.value)}>
                <option value="">Choose...</option>
                {(products.data ?? []).map((p) => <option key={p.productCode} value={p.productCode}>{p.productCode} {p.productName}</option>)}
              </select></label>
              <label>Effective from<input type="date" value={from} onChange={(e) => setFrom(e.target.value)} /></label>
              <label className="wide">Reason<input value={reason} onChange={(e) => setReason(e.target.value)} maxLength={300}
                placeholder="for example the board resolution" /></label>
              <label>How the tiers apply<select value={method} onChange={(e) => setMethod(e.target.value as "WHOLE_BALANCE" | "BANDED")}>
                <option value="WHOLE_BALANCE">Whole balance at the tier it reaches</option>
                <option value="BANDED">Banded: each slice at its own tier</option>
              </select></label>
            </div>
            <table className="compact">
              <thead><tr><th>Tier</th><th>Minimum balance</th><th>Rate % a year</th><th /></tr></thead>
              <tbody>{tiers.map((t, i) => (
                <tr key={i}><td>{i + 1}</td>
                  <td><input aria-label={`Minimum balance ${i + 1}`} inputMode="decimal" value={t.minBalance}
                    onChange={(e) => setTiers(tiers.map((x, j) => j === i ? { ...x, minBalance: e.target.value } : x))} /></td>
                  <td><input aria-label={`Rate ${i + 1}`} inputMode="decimal" value={t.rate}
                    onChange={(e) => setTiers(tiers.map((x, j) => j === i ? { ...x, rate: e.target.value } : x))} /></td>
                  <td>{tiers.length > 1 && <button type="button" className="secondary"
                    onClick={() => setTiers(tiers.filter((_, j) => j !== i))}>Remove</button>}</td></tr>
              ))}</tbody>
            </table>
            <div className="actions">
              <button type="button" className="secondary" disabled={tiers.length >= MAX_TIERS}
                onClick={() => setTiers([...tiers, { minBalance: "", rate: "" }])}>Add tier</button>
              <button type="submit" disabled={action.busy || !ready}>Propose rate change</button>
            </div>
            {!tiersReady(tiers) && <p className="small muted">Minimum balances must increase; rates are 0 to 100.</p>}
          </form>
        </Section>
      )}
      <Section title="Products">
        {products.loading && !products.data ? <Loading /> : !products.data?.length ? <Empty>No savings products.</Empty> : products.data.map((p) => (
          <div key={p.productCode} className="card">
            <p><strong>{p.productCode}</strong> {p.productName}: flat rate {p.flatRate}% from {p.flatMinBalance}; withholding tax {p.withholdingTaxRate}%
              {!p.interestGlsSet && <span className="muted"> (no interest accounts set: it cannot pay interest)</span>}</p>
            {!(p.schedules ?? []).length ? <p className="small muted">No rate changes.</p> : (p.schedules ?? []).map((s) => (
              <div key={s.rateId} className="card">
                <p>From <strong>{s.effectiveFrom}</strong>: {tiersText(s)} <Status value={s.status} />
                  {s.inForce && <span className="ok"> in force</span>}</p>
                <p className="small muted">{s.reason}. Proposed by {s.requestedBy}, {when(s.requestedAt)}.
                  {s.decidedBy && ` ${s.status === "REJECTED" ? "Rejected" : "Approved"} by ${s.decidedBy}${s.decisionReason ? `: ${s.decisionReason}` : ""}.`}
                  {s.cancelledBy && ` Cancelled by ${s.cancelledBy}: ${s.cancelReason}.`}</p>
                {canDecide && s.status === "PENDING" && (s.requestedBy === me ? <OwnItemNote /> : (
                  <span className="row-actions">
                    <input aria-label={`Note for ${s.productCode} from ${s.effectiveFrom}`} placeholder="note (needed to reject)"
                      value={notes[s.rateId ?? ""] ?? ""} onChange={(e) => setNote(s.rateId, e.target.value)} />
                    <button type="button" disabled={action.busy} onClick={() => void act(s, "approve")}>Approve</button>
                    <button type="button" className="secondary" disabled={action.busy || note(s.rateId).length < 3}
                      onClick={() => void act(s, "reject")}>Reject</button>
                  </span>
                ))}
                {canDecide && s.status === "APPROVED" && !s.inForce && (
                  <span className="row-actions">
                    <input aria-label={`Reason to cancel ${s.productCode} from ${s.effectiveFrom}`} placeholder="reason to cancel"
                      value={notes[s.rateId ?? ""] ?? ""} onChange={(e) => setNote(s.rateId, e.target.value)} />
                    <button type="button" className="secondary" disabled={action.busy || note(s.rateId).length < 3}
                      onClick={() => void act(s, "cancel")}>Cancel</button>
                  </span>
                )}
              </div>
            ))}
          </div>
        ))}
      </Section>
      <Section title="Withholding tax exemptions">
        <p className="muted">A member with a valid exemption certificate pays no withholding tax on savings interest between its dates,
          on all their savings accounts or on the one account named.
          Interest credits, account closures and member exits use it. Revoking takes effect from today.</p>
        {isFinance && (
          <form onSubmit={(e) => void requestExemption(e)}>
            <div className="form">
              <label>Member number<input value={member} onChange={(e) => setMember(e.target.value)} maxLength={12} /></label>
              <label>Account number (empty for all the member's accounts)<input value={exemptAccount}
                onChange={(e) => setExemptAccount(e.target.value)} maxLength={34} /></label>
              <label>Certificate reference<input value={cert} onChange={(e) => setCert(e.target.value)} maxLength={60} /></label>
              <label>Valid from<input type="date" value={validFrom} onChange={(e) => setValidFrom(e.target.value)} /></label>
              <label>Valid to (optional)<input type="date" value={validTo} onChange={(e) => setValidTo(e.target.value)} /></label>
              <label className="wide">Exemption reason<input value={why} onChange={(e) => setWhy(e.target.value)} maxLength={300} /></label>
            </div>
            <div className="actions"><button type="submit" disabled={action.busy || !exemptionReady}>Request exemption</button></div>
          </form>
        )}
        {exemptions.loading && !exemptions.data ? <Loading /> : !exemptions.data?.length ? <Empty>No exemptions.</Empty> : (
          <table>
            <thead><tr><th>Member</th><th>Covers</th><th>Certificate</th><th>Valid</th><th>Status</th><th>Requested</th><th /></tr></thead>
            <tbody>{exemptions.data.map((x) => (
              <tr key={x.exemptionId}>
                <td>{x.customerNumber} {x.memberName}</td>
                <td>{x.accountNumber ? `Account ${x.accountNumber}` : "All accounts"}</td>
                <td>{x.certificateRef}<div className="small muted">{x.reason}</div></td>
                <td>{x.validFrom} to {x.validTo ?? "no end"}</td>
                <td><Status value={x.status} />{x.exemptToday && <span className="ok"> exempt today</span>}
                  {x.revokedOn && <div className="small muted">from {x.revokedOn}: {x.revokeReason}</div>}
                  {x.decisionReason && <div className="small muted">{x.decisionReason}</div>}</td>
                <td className="small">{x.requestedBy}, {when(x.requestedAt)}{x.decidedBy ? `; decided by ${x.decidedBy}` : ""}</td>
                <td>
                  {canDecide && x.status === "PENDING" && (x.requestedBy === me ? <OwnItemNote /> : (
                    <span className="row-actions">
                      <input aria-label={`Note for exemption ${x.customerNumber}`} placeholder="note (needed to reject)"
                        value={notes[x.exemptionId ?? ""] ?? ""} onChange={(e) => setNote(x.exemptionId, e.target.value)} />
                      <button type="button" disabled={action.busy} onClick={() => void actExemption(x, "approve")}>Approve exemption</button>
                      <button type="button" className="secondary" disabled={action.busy || note(x.exemptionId).length < 3}
                        onClick={() => void actExemption(x, "reject")}>Reject exemption</button>
                    </span>
                  ))}
                  {canDecide && x.status === "ACTIVE" && (
                    <span className="row-actions">
                      <input aria-label={`Reason to revoke ${x.customerNumber}`} placeholder="reason to revoke"
                        value={notes[x.exemptionId ?? ""] ?? ""} onChange={(e) => setNote(x.exemptionId, e.target.value)} />
                      <button type="button" className="secondary" disabled={action.busy || note(x.exemptionId).length < 3}
                        onClick={() => void actExemption(x, "revoke")}>Revoke</button>
                    </span>
                  )}
                </td>
              </tr>
            ))}</tbody>
          </table>
        )}
      </Section>
    </>
  );
}
