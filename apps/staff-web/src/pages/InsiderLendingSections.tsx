import { useState, type FormEvent } from "react";
import { useApi } from "../api/ApiContext";
import type { Schemas } from "../api/client";
import { useAuth } from "../auth/AuthContext";
import { hasAnyRole } from "../auth/session";
import { Empty, Loading, Money, ProblemBox, Section, Status, when } from "../components/ui";
import { downloadCsv } from "../csv";
import { useAction, useLoad } from "../hooks";

type Report = Schemas["InsiderLendingReport"];
type Access = Schemas["LoanProductAccess"];

const BASE = "/api/v1/regulatory";

/**
 * Insider lending report (ADR-0081): every confirmed insider's loans on a closed day, with rate, arrears and
 * classification; non-performing loans first (SASRA circular of 24 November 2026).
 */
export function InsiderLendingSection() {
  const [date, setDate] = useState("");
  const [shown, setShown] = useState("");
  const report = useLoad<Report>(`${BASE}/insider-lending${shown ? `?date=${shown}` : ""}`);
  const r = report.data;
  const loans = r?.lines?.filter((l) => l.loanNumber) ?? [];

  function download() {
    if (!r) return;
    downloadCsv(`insider-lending-${r.asOf}.csv`, [
      ["Member", "Name", "Insider", "Sign-in", "Loan", "Product", "Product open to all", "Rate %", "Principal",
        "Outstanding principal", "Arrears", "Days past due", "Classification", "Non-performing", "Asked by", "Approved by",
        "Own approval"],
      ...(r.lines ?? []).map((l) => [l.customerNumber ?? "", l.memberName ?? "", l.category ?? "", l.staffLogin ?? "", l.loanNumber ?? "",
        l.productCode ?? "", l.productOpenToAllMembers == null ? "" : l.productOpenToAllMembers ? "yes" : "no", l.annualRate ?? "",
        l.principal ?? "", l.outstandingPrincipal ?? "", l.arrearsAmount ?? "", l.daysPastDue ?? "", l.classification ?? "",
        l.nonPerforming ? "yes" : "no", l.submittedBy ?? "", l.approvedBy ?? "", l.ownApproval ? "yes" : "no"]),
    ]);
  }

  return (
    <Section title="Insider lending" actions={r ? <button type="button" className="secondary" onClick={download}>Download CSV</button> : undefined}>
      <p className="muted">Loans to confirmed insiders at a closed day's end of day. Insiders borrow on the same terms as other
        members (Sacco Societies Act s.35): the system refuses an insider's application on a product not open to all members,
        and refuses an insider submitting or approving their own application when their sign-in is recorded.</p>
      <form className="inline" onSubmit={(e) => { e.preventDefault(); setShown(date); }}>
        <label>Closed day<input type="date" value={date} onChange={(e) => setDate(e.target.value)} /></label>
        <button type="submit" className="secondary">Show</button>
      </form>
      <ProblemBox problem={report.error} />
      {report.loading && !r ? <Loading /> : !r ? null : (
        <>
          <p>
            At {r.asOf}: {r.insiders} insider(s), {r.insidersWithLoans} with loans; {r.loans} loan(s), outstanding principal{" "}
            <Money amount={r.outstandingPrincipal} />.
          </p>
          {(r.nonPerformingLoans ?? 0) > 0 && (
            <p className="warning" role="alert">{r.insidersWithNonPerformingLoans} insider(s) have {r.nonPerformingLoans} non-performing
              loan(s). SASRA expects a Sacco not to keep an insider with a non-performing loan; tell the CEO and the board.</p>
          )}
          {(r.restrictedProductLoans ?? 0) > 0 && (
            <p className="warning">{r.restrictedProductLoans} insider loan(s) are on a product not open to all members (made before
              the product was restricted). Check their terms.</p>
          )}
          {!loans.length ? <Empty>No insider has a loan outstanding on this day.</Empty> : (
            <table>
              <thead><tr><th>Member</th><th>Loan</th><th className="num">Rate</th><th className="num">Outstanding</th>
                <th>Arrears</th><th>Approved</th></tr></thead>
              <tbody>{loans.map((l) => (
                <tr key={l.loanNumber}>
                  <td>{l.customerNumber} {l.memberName}<div className="small muted">{l.category === "DIRECTOR" ? "Director" : "Employee"}</div></td>
                  <td>{l.loanNumber}<div className="small muted">{l.productCode}{l.productOpenToAllMembers === false ? " (not open to all members)" : ""}</div></td>
                  <td className="num">{l.annualRate}%</td>
                  <td className="num"><Money amount={l.outstandingPrincipal} currency={l.currency} /></td>
                  <td>{(l.daysPastDue ?? 0) > 0 ? `${l.daysPastDue} days, ` : ""}<Status value={l.classification} />
                    {l.nonPerforming && <div className="small warning">non-performing</div>}</td>
                  <td className="small">{l.approvedBy ?? "not recorded"}{l.ownApproval && <div className="warning">own approval</div>}</td>
                </tr>
              ))}</tbody>
            </table>
          )}
        </>
      )}
    </Section>
  );
}

/** Which loan products are open to all members (ADR-0081); finance changes it with a reason, every change kept. */
export function ProductAccessSection() {
  const api = useApi();
  const { session } = useAuth();
  const isFinance = hasAnyRole(session, "FINANCE");
  const products = useLoad<Access[]>(`${BASE}/loan-product-access`);
  const action = useAction();
  const [notice, setNotice] = useState<string | null>(null);
  const [reasons, setReasons] = useState<Record<string, string>>({});
  const reason = (code: string | undefined) => (reasons[code ?? ""] ?? "").trim();

  async function change(e: FormEvent, p: Access) {
    e.preventDefault();
    const open = !p.openToAllMembers;
    const r = await action.run(() => api.put<Access>(`${BASE}/loan-product-access/${p.productCode}`,
      { openToAllMembers: open, reason: reason(p.productCode) }));
    if (r) {
      setNotice(open ? `${r.productCode} is open to all members again.`
        : `${r.productCode} is no longer open to all members: insiders cannot borrow on it.`);
      setReasons({ ...reasons, [p.productCode ?? ""]: "" });
      products.reload();
    }
  }

  return (
    <Section title="Loan products open to all members">
      <p className="muted">A product only some members may take (for example a staff or board product) must not be used for
        insiders, whose loans must be on the same terms as other members'.</p>
      <ProblemBox problem={action.error ?? products.error} />
      {notice && <p className="ok" role="status">{notice}</p>}
      {products.loading && !products.data ? <Loading /> : !products.data?.length ? <Empty>No loan products.</Empty> : (
        <table>
          <thead><tr><th>Product</th><th>Open to all members</th><th>Last change</th><th /></tr></thead>
          <tbody>{products.data.map((p) => (
            <tr key={p.productCode}>
              <td>{p.productCode}<div className="small muted">{p.name}</div></td>
              <td>{p.openToAllMembers ? "yes" : "no - insiders cannot borrow on it"}</td>
              <td className="small">{p.changedBy ? `${p.changedBy}, ${when(p.changedAt)}: ${p.reason}` : ""}</td>
              <td>{isFinance && (
                <form className="row-actions" onSubmit={(e) => void change(e, p)}>
                  <input aria-label={`Reason for ${p.productCode}`} placeholder="reason" value={reasons[p.productCode ?? ""] ?? ""}
                    maxLength={300} onChange={(e) => setReasons({ ...reasons, [p.productCode ?? ""]: e.target.value })} />
                  <button type="submit" className="secondary" disabled={action.busy || reason(p.productCode).length < 5}>
                    {p.openToAllMembers ? "Restrict" : "Open to all"}</button>
                </form>
              )}</td>
            </tr>
          ))}</tbody>
        </table>
      )}
    </Section>
  );
}
