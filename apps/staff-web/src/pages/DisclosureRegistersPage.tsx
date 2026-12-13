import { useState, type FormEvent } from "react";
import { useApi } from "../api/ApiContext";
import type { Schemas } from "../api/client";
import { useAuth } from "../auth/AuthContext";
import { actorOf, hasAnyRole } from "../auth/session";
import { Empty, Loading, Money, OwnItemNote, ProblemBox, Section, Status, when } from "../components/ui";
import { useAction, useLoad } from "../hooks";
import { formatAmount } from "../money";
import { InsiderLendingSection, ProductAccessSection } from "./InsiderLendingSections";

type Insider = Schemas["InsiderView"];
type Item = Schemas["OffBalanceItemView"];
type Settings = Schemas["InsiderSettingsView"];
type Kind = "insiders" | "off-balance-items";

const BASE = "/api/v1/regulatory";
const MONEY = /^\d{1,15}(\.\d{1,2})?$/;
const CATEGORY_TEXT: Record<string, string> = {
  DIRECTOR: "Director", EMPLOYEE: "Employee", GUARANTEE_COMMITMENT: "Guarantee or commitment", OTHER_CONTINGENT: "Other contingent liability",
};

/**
 * Insiders and contingencies (ADR-0076): the registers behind SASRA Form 8 parts 2 and 3. Finance or a supervisor records
 * an entry, a different person confirms or rejects it, and a confirmed entry is ended with its last day.
 */
export function DisclosureRegistersPage() {
  const api = useApi();
  const { session } = useAuth();
  const me = session ? actorOf(session) : "";
  const isFinance = hasAnyRole(session, "FINANCE");
  const [all, setAll] = useState(false);
  const insiders = useLoad<Insider[]>(`${BASE}/insiders${all ? "?all=true" : ""}`);
  const items = useLoad<Item[]>(`${BASE}/off-balance-items${all ? "?all=true" : ""}`);
  const settings = useLoad<Settings>(`${BASE}/insider-settings`);
  const action = useAction();
  const [notice, setNotice] = useState<string | null>(null);
  const [notes, setNotes] = useState<Record<string, string>>({});
  const [lastDays, setLastDays] = useState<Record<string, string>>({});
  const note = (id: string | undefined) => (notes[id ?? ""] ?? "").trim();

  // insider form
  const [member, setMember] = useState("");
  const [category, setCategory] = useState("DIRECTOR");
  const [position, setPosition] = useState("");
  const [insiderFrom, setInsiderFrom] = useState("");
  const [insiderWhy, setInsiderWhy] = useState("");
  const [staffLogin, setStaffLogin] = useState("");
  const insiderReady = member.trim() !== "" && position.trim().length >= 2 && insiderFrom !== "" && insiderWhy.trim().length >= 5;

  // item form
  const [itemCategory, setItemCategory] = useState("GUARANTEE_COMMITMENT");
  const [description, setDescription] = useState("");
  const [counterparty, setCounterparty] = useState("");
  const [reference, setReference] = useState("");
  const [amount, setAmount] = useState("");
  const [itemFrom, setItemFrom] = useState("");
  const itemReady = description.trim().length >= 5 && counterparty.trim().length >= 2 && reference.trim().length >= 2
    && MONEY.test(amount.trim()) && Number(amount) > 0 && itemFrom !== "";

  async function recordInsider(e: FormEvent) {
    e.preventDefault();
    const r = await action.run(() => api.post<Insider>(`${BASE}/insiders`, {
      customerNumber: member.trim(), category, position: position.trim(), reason: insiderWhy.trim(), fromDate: insiderFrom,
      staffLogin: staffLogin.trim() || undefined }));
    if (r) {
      setNotice(`${r.customerNumber} recorded as ${CATEGORY_TEXT[r.category ?? ""]?.toLowerCase()} from ${r.fromDate}. Another person must confirm it.`);
      setMember("");
      setPosition("");
      setInsiderFrom("");
      setInsiderWhy("");
      setStaffLogin("");
      insiders.reload();
    }
  }

  async function recordItem(e: FormEvent) {
    e.preventDefault();
    const r = await action.run(() => api.post<Item>(`${BASE}/off-balance-items`, {
      category: itemCategory, description: description.trim(), counterparty: counterparty.trim(), reference: reference.trim(),
      amount: amount.trim(), fromDate: itemFrom }));
    if (r) {
      setNotice(`Item ${r.reference} of ${formatAmount(r.amount)} recorded. Another person must confirm it.`);
      setDescription("");
      setCounterparty("");
      setReference("");
      setAmount("");
      setItemFrom("");
      items.reload();
    }
  }

  async function act(kind: Kind, id: string | undefined, what: "confirm" | "reject" | "end", label: string) {
    const key = id ?? "";
    const body = what === "end" ? { lastDay: lastDays[key], reason: note(id) } : { reason: note(id) || undefined };
    const r = await action.run(() => api.post<Insider | Item>(`${BASE}/${kind}/${key}/${what}`, body));
    if (r) {
      setNotice(`${label} ${what === "confirm" ? "confirmed" : what === "reject" ? "rejected" : `ended (last day ${lastDays[key]})`}.`);
      setNotes({ ...notes, [key]: "" });
      (kind === "insiders" ? insiders : items).reload();
    }
  }

  async function saveSetting(allowed: boolean) {
    const r = await action.run(() => api.put<Settings>(`${BASE}/insider-settings`, { insidersMayGuarantee: allowed }));
    if (r) {
      setNotice(allowed ? "Insiders may now guarantee loans." : "Insiders may no longer guarantee loans.");
      settings.reload();
    }
  }

  function actions(kind: Kind, id: string | undefined, status: string | undefined, recordedBy: string | undefined, label: string) {
    const key = id ?? "";
    if (status === "PENDING") {
      return recordedBy === me ? <OwnItemNote /> : (
        <span className="row-actions">
          <input aria-label={`Note for ${label}`} placeholder="note (needed to reject)" value={notes[key] ?? ""}
            onChange={(e) => setNotes({ ...notes, [key]: e.target.value })} />
          <button type="button" disabled={action.busy} onClick={() => void act(kind, id, "confirm", label)}>Confirm</button>
          <button type="button" className="secondary" disabled={action.busy || note(id).length < 3}
            onClick={() => void act(kind, id, "reject", label)}>Reject</button>
        </span>
      );
    }
    if (status === "ACTIVE") {
      return (
        <span className="row-actions">
          <input type="date" aria-label={`Last day for ${label}`} value={lastDays[key] ?? ""}
            onChange={(e) => setLastDays({ ...lastDays, [key]: e.target.value })} />
          <input aria-label={`Reason to end ${label}`} placeholder="reason to end" value={notes[key] ?? ""}
            onChange={(e) => setNotes({ ...notes, [key]: e.target.value })} />
          <button type="button" className="secondary" disabled={action.busy || !lastDays[key] || note(id).length < 3}
            onClick={() => void act(kind, id, "end", label)}>End</button>
        </span>
      );
    }
    return null;
  }

  return (
    <>
      <h1>Insiders and contingencies</h1>
      <p className="muted">The registers behind SASRA Form 8: part 2 is the outstanding principal of loans to members confirmed as
        directors or employees on the form's date (from that day's end of day); part 3 is the confirmed off-balance-sheet items open
        on that date. Each entry is confirmed or rejected by a second person, and ended with its last day; nothing is changed or
        deleted.</p>
      <ProblemBox problem={action.error ?? insiders.error ?? items.error ?? settings.error} />
      {notice && <p className="ok" role="status">{notice}</p>}
      <label><input type="checkbox" checked={all} onChange={(e) => setAll(e.target.checked)} /> Show ended and rejected entries</label>

      <Section title="Insiders">
        <form onSubmit={(e) => void recordInsider(e)}>
          <div className="form">
            <label>Member number<input value={member} onChange={(e) => setMember(e.target.value)} maxLength={12} /></label>
            <label>Insider type<select value={category} onChange={(e) => setCategory(e.target.value)}>
              <option value="DIRECTOR">Director (board or supervisory committee)</option>
              <option value="EMPLOYEE">Employee</option>
            </select></label>
            <label>Position<input value={position} onChange={(e) => setPosition(e.target.value)} maxLength={80} /></label>
            <label>Insider from<input type="date" value={insiderFrom} onChange={(e) => setInsiderFrom(e.target.value)} /></label>
            <label>Their sign-in here, if any<input value={staffLogin} onChange={(e) => setStaffLogin(e.target.value)} maxLength={95}
              placeholder="e.g. jane.wanjiru" /></label>
            <label className="wide">Reason or source<input value={insiderWhy} onChange={(e) => setInsiderWhy(e.target.value)} maxLength={300} /></label>
          </div>
          <div className="actions"><button type="submit" disabled={action.busy || !insiderReady}>Record insider</button></div>
        </form>
        {insiders.loading && !insiders.data ? <Loading /> : !insiders.data?.length ? <Empty>No insiders registered.</Empty> : (
          <table>
            <thead><tr><th>Member</th><th>Type</th><th>Dates</th><th className="num">Loans</th><th>Status</th><th>Recorded</th><th /></tr></thead>
            <tbody>{insiders.data.map((x) => (
              <tr key={x.insiderId}>
                <td>{x.customerNumber} {x.memberName}<div className="small muted">{x.position}{x.staffLogin ? `; signs in as ${x.staffLogin}` : ""}</div></td>
                <td>{CATEGORY_TEXT[x.category ?? ""]}</td>
                <td>{x.fromDate} to {x.lastDay ?? "now"}</td>
                <td className="num">{x.loans ? <Money amount={x.outstandingPrincipal} /> : "none"}
                  {x.loansAsOf && <div className="small muted">at {x.loansAsOf}</div>}
                  {(x.guaranteesPledged ?? 0) > 0 && <div className="small warning">guarantees {x.guaranteesPledged} loan(s)</div>}</td>
                <td><Status value={x.status} />
                  {(x.decisionReason || x.endReason) && <div className="small muted">{x.endReason ?? x.decisionReason}</div>}</td>
                <td className="small">{x.recordedBy}, {when(x.recordedAt)}{x.decidedBy ? `; decided by ${x.decidedBy}` : ""}
                  {x.endedBy ? `; ended by ${x.endedBy}` : ""}</td>
                <td>{actions("insiders", x.insiderId, x.status, x.recordedBy, `insider ${x.customerNumber}`)}</td>
              </tr>
            ))}</tbody>
          </table>
        )}
        <p>
          {settings.data?.insidersMayGuarantee
            ? "Insiders may guarantee loans (set by finance)."
            : "Insiders may not guarantee loans: a pledge by a registered insider is refused (Sacco Societies Act)."}
          {isFinance && (
            <button type="button" className="secondary" disabled={action.busy || !settings.data}
              onClick={() => void saveSetting(!settings.data?.insidersMayGuarantee)}>
              {settings.data?.insidersMayGuarantee ? "Stop insiders guaranteeing" : "Allow insiders to guarantee"}
            </button>
          )}
        </p>
      </Section>

      <Section title="Off-balance-sheet items">
        {isFinance && (
          <form onSubmit={(e) => void recordItem(e)}>
            <div className="form">
              <label>Item type<select value={itemCategory} onChange={(e) => setItemCategory(e.target.value)}>
                <option value="GUARANTEE_COMMITMENT">Guarantee or commitment</option>
                <option value="OTHER_CONTINGENT">Other contingent liability</option>
              </select></label>
              <label>Reference<input value={reference} onChange={(e) => setReference(e.target.value)} maxLength={60} /></label>
              <label>Counterparty<input value={counterparty} onChange={(e) => setCounterparty(e.target.value)} maxLength={120} /></label>
              <label>Amount<input value={amount} onChange={(e) => setAmount(e.target.value)} inputMode="decimal" /></label>
              <label>Open from<input type="date" value={itemFrom} onChange={(e) => setItemFrom(e.target.value)} /></label>
              <label className="wide">Description<input value={description} onChange={(e) => setDescription(e.target.value)} maxLength={200} /></label>
            </div>
            <div className="actions"><button type="submit" disabled={action.busy || !itemReady}>Record item</button></div>
          </form>
        )}
        {items.loading && !items.data ? <Loading /> : !items.data?.length ? <Empty>No off-balance-sheet items.</Empty> : (
          <table>
            <thead><tr><th>Reference</th><th>Type</th><th>Dates</th><th className="num">Amount</th><th>Status</th><th>Recorded</th><th /></tr></thead>
            <tbody>{items.data.map((x) => (
              <tr key={x.itemId}>
                <td>{x.reference}<div className="small muted">{x.description}; {x.counterparty}</div></td>
                <td>{CATEGORY_TEXT[x.category ?? ""]}</td>
                <td>{x.fromDate} to {x.lastDay ?? "now"}</td>
                <td className="num"><Money amount={x.amount} currency={x.currency} /></td>
                <td><Status value={x.status} />
                  {(x.decisionReason || x.endReason) && <div className="small muted">{x.endReason ?? x.decisionReason}</div>}</td>
                <td className="small">{x.recordedBy}, {when(x.recordedAt)}{x.decidedBy ? `; decided by ${x.decidedBy}` : ""}
                  {x.endedBy ? `; ended by ${x.endedBy}` : ""}</td>
                <td>{actions("off-balance-items", x.itemId, x.status, x.recordedBy, `item ${x.reference}`)}</td>
              </tr>
            ))}</tbody>
          </table>
        )}
      </Section>
      <InsiderLendingSection />
      <ProductAccessSection />
    </>
  );
}
