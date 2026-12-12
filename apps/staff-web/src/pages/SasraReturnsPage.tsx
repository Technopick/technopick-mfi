import { useState, type FormEvent } from "react";
import { Link } from "react-router";
import { useApi } from "../api/ApiContext";
import { saveFile, type Schemas } from "../api/client";
import { useAuth } from "../auth/AuthContext";
import { actorOf, hasAnyRole } from "../auth/session";
import { downloadCsv, type Cell } from "../csv";
import { Empty, Loading, ProblemBox, Section, Status, when } from "../components/ui";
import { useAction, useLoad } from "../hooks";
import { formatAmount } from "../money";

type DepositReturn = Schemas["DepositReturn"];
type ProductType = Schemas["DepositProductType"];
type Submission = Schemas["ReturnSubmissionView"];

const BASE = "/api/v1/regulatory";
const TYPE_TEXT: Record<string, string> = { NON_WITHDRAWABLE: "Non-withdrawable", SAVINGS: "Savings", TERM: "Term" };
export const RETURN_FORMS: { code: string; label: string; quarterly: boolean }[] = [
  { code: "FORM1_CAPITAL", label: "Form 1 - Capital adequacy (monthly)", quarterly: false },
  { code: "FORM2_LIQUIDITY", label: "Form 2 - Liquidity statement (monthly)", quarterly: false },
  { code: "FORM3_DEPOSITS", label: "Form 3 - Statement of deposits (monthly)", quarterly: false },
  { code: "FORM4_CLASSIFICATION", label: "Form 4 - Risk classification and provisioning (quarterly)", quarterly: true },
  { code: "FORM5_INVESTMENTS", label: "Form 5 - Investments (quarterly)", quarterly: true },
  { code: "FORM6_FINANCIAL_POSITION", label: "Form 6 - Statement of financial position (annual, 31 December)", quarterly: false },
  { code: "FORM7_COMPREHENSIVE_INCOME", label: "Form 7 - Statement of comprehensive income (monthly)", quarterly: false },
  { code: "FORM8_OTHER_DISCLOSURES", label: "Form 8 - Other disclosures (annual, 31 December)", quarterly: false },
];

/** The last day of the month before today, as yyyy-mm-dd. */
function lastMonthEnd(): string {
  const d = new Date();
  const end = new Date(Date.UTC(d.getFullYear(), d.getMonth(), 0));
  return end.toISOString().slice(0, 10);
}

function DepositReturnSection() {
  const [asOf, setAsOf] = useState(lastMonthEnd);
  const [shown, setShown] = useState<string | null>(null);
  const ret = useLoad<DepositReturn>(shown ? `${BASE}/deposit-return?asOf=${shown}` : null);
  const r = ret.data;
  function csv(x: DepositReturn) {
    downloadCsv(`form3-deposits-${x.asOf}.csv`, [
      ["No.", "Range", "Type of deposit", "No. of accounts", "Amount", "Amount (KShs '000)"],
      ...(x.rows ?? []).map((row): Cell[] => [row.band, row.range, TYPE_TEXT[row.depositType ?? ""] ?? row.depositType, row.accounts, row.amount, row.amountThousands]),
      ["", "TOTAL", "", x.totalAccounts, x.totalAmount, x.totalAmountThousands],
    ]);
  }
  return (
    <Section title="Form 3 - Statement of deposit return (Regulation 24)">
      <form className="search" onSubmit={(e) => { e.preventDefault(); setShown(asOf); }}>
        <label>As at (a closed day, usually a month end)<input type="date" value={asOf} onChange={(e) => setAsOf(e.target.value)} /></label>
        <button type="submit">Show deposits</button>
      </form>
      <ProblemBox problem={ret.error} />
      {ret.loading && <Loading />}
      {r && (
        <>
          {(r.notes ?? []).map((n) => <p key={n} className="muted small">{n}</p>)}
          <p><button type="button" className="secondary" onClick={() => csv(r)}>Download Form 3 CSV</button></p>
          <table>
            <caption>Deposits at {r.asOf} (amounts include accrued interest)</caption>
            <thead><tr><th>No.</th><th>Range</th><th>Type of deposit</th><th className="num">No. of accounts</th><th className="num">Amount</th>
              <th className="num">KShs &apos;000</th></tr></thead>
            <tbody>{(r.rows ?? []).map((row) => (
              <tr key={`${row.band}-${row.depositType}`}>
                <td>{row.band}</td><td>{row.range}</td><td>{TYPE_TEXT[row.depositType ?? ""] ?? row.depositType}</td>
                <td className="num">{row.accounts}</td><td className="num">{formatAmount(row.amount ?? "0")}</td><td className="num">{row.amountThousands}</td>
              </tr>
            ))}</tbody>
            <tfoot><tr><th colSpan={3}>Total</th><th className="num">{r.totalAccounts}</th><th className="num">{formatAmount(r.totalAmount ?? "0")}</th>
              <th className="num">{r.totalAmountThousands}</th></tr></tfoot>
          </table>
        </>
      )}
    </Section>
  );
}

function ProductTypes() {
  const api = useApi();
  const { session } = useAuth();
  const canEdit = hasAnyRole(session, "FINANCE");
  const products = useLoad<ProductType[]>(`${BASE}/deposit-products`);
  const action = useAction();
  async function set(code: string, depositType: string) {
    if (await action.run(() => api.put<ProductType>(`${BASE}/deposit-products/${encodeURIComponent(code)}`, { depositType }))) products.reload();
  }
  return (
    <Section title="Savings products on Form 3">
      <p className="muted small">BOSA member deposits are non-withdrawable deposits; FOSA savings are savings. Fixed deposits are always term deposits.</p>
      <ProblemBox problem={products.error ?? action.error} />
      {products.loading && !products.data ? <Loading /> : (
        <table>
          <thead><tr><th>Product</th><th>Type of deposit</th><th>Last set</th></tr></thead>
          <tbody>{(products.data ?? []).map((p) => (
            <tr key={p.productCode}>
              <td>{p.productCode} {p.name}</td>
              <td>{canEdit ? (
                <select aria-label={`Type of deposit for ${p.productCode}`} value={p.depositType} disabled={action.busy}
                  onChange={(e) => void set(p.productCode ?? "", e.target.value)}>
                  <option value="SAVINGS">Savings</option>
                  <option value="NON_WITHDRAWABLE">Non-withdrawable</option>
                </select>) : TYPE_TEXT[p.depositType ?? ""]}</td>
              <td>{p.setBy ? <>{p.setBy}<div className="muted small">{when(p.setAt)}</div></> : <span className="muted">default</span>}</td>
            </tr>
          ))}</tbody>
        </table>
      )}
    </Section>
  );
}

function Actions({ s, onDone }: { s: Submission; onDone: () => void }) {
  const api = useApi();
  const { session } = useAuth();
  const action = useAction();
  const [reference, setReference] = useState("");
  const [submittedOn, setSubmittedOn] = useState("");
  const [reason, setReason] = useState("");
  const me = session ? actorOf(session) : "";
  const isFinance = hasAnyRole(session, "FINANCE");
  async function run(path: string, body?: unknown) {
    if (await action.run(() => api.post<Submission>(`${BASE}/submissions/${s.submissionId}/${path}`, body))) onDone();
  }
  const canSign = s.status === "PREPARED" && s.preparedBy !== me && s.signatory1 !== me;
  return (
    <div className="row-actions">
      {canSign && <button type="button" disabled={action.busy} onClick={() => void run("sign")}>Sign as authorising signatory</button>}
      {s.status === "PREPARED" && !canSign && <span className="muted small">{s.preparedBy === me ? "You prepared it: two other people sign." : "Waiting for the second signatory."}</span>}
      {isFinance && s.status === "CERTIFIED" && (
        <>
          <input aria-label={`SASRA reference for ${s.form}`} placeholder="SASRA reference" value={reference} onChange={(e) => setReference(e.target.value)} />
          <input aria-label={`Date submitted for ${s.form}`} type="date" value={submittedOn} onChange={(e) => setSubmittedOn(e.target.value)} />
          <button type="button" disabled={action.busy || reference.trim().length < 3 || !submittedOn}
            onClick={() => void run("submitted", { reference: reference.trim(), submittedOn })}>Record submission</button>
        </>
      )}
      {isFinance && (s.status === "PREPARED" || s.status === "CERTIFIED") && (
        <>
          <input aria-label={`Reason to withdraw ${s.form}`} placeholder="reason (to withdraw)" value={reason} onChange={(e) => setReason(e.target.value)} />
          <button type="button" className="secondary" disabled={action.busy || reason.trim().length < 3}
            onClick={() => void run("withdraw", { reason: reason.trim() })}>Withdraw</button>
        </>
      )}
      <ProblemBox problem={action.error} />
    </div>
  );
}

/** SASRA returns in the official layout and their register: prepare, two signatures, submission (ADR-0063). */
export function SasraReturnsPage() {
  const api = useApi();
  const { session } = useAuth();
  const isFinance = hasAnyRole(session, "FINANCE");
  const list = useLoad<Submission[]>(`${BASE}/submissions`);
  const prepare = useAction();
  const download = useAction();
  const [code, setCode] = useState("FORM3_DEPOSITS");
  const [periodEnd, setPeriodEnd] = useState(lastMonthEnd);
  const [notice, setNotice] = useState<string | null>(null);

  async function ask(e: FormEvent) {
    e.preventDefault();
    const r = await prepare.run(() => api.post<Submission>(`${BASE}/submissions`, { returnCode: code, periodEnd }));
    if (r) {
      setNotice(`${r.form} for ${r.periodEnd} prepared (due ${r.dueDate}). Two authorising signatories must sign it.`);
      list.reload();
    }
  }

  async function content(s: Submission) {
    // the exact bytes that were prepared and signed (their SHA-256 is shown beside them)
    const d = await download.run(() => api.download(`${BASE}/submissions/${s.submissionId}/content`));
    if (d) saveFile({ ...d, filename: `${s.returnCode?.toLowerCase()}-${s.periodEnd}.json` });
  }

  return (
    <>
      <p><Link to="/regulatory">Prudential returns</Link> · <Link to="/regulatory/forms">Financial statements (Forms 6 to 8)</Link></p>
      <h1>SASRA returns</h1>
      <p className="muted">Forms 1 to 8 of the Sacco Societies (Deposit-taking Sacco Business) Regulations 2010, due by the 15th of the
        following month (Forms 6 and 8 within three months of the year end). Each return is prepared for a closed month end (quarter end for Forms 4 and 5), keeps the exact figures and
        their fingerprint, and is signed by two authorising signatories who did not prepare it.</p>
      {notice && <p className="ok" role="status">{notice}</p>}
      <DepositReturnSection />
      <ProductTypes />
      <Section title="Register">
        {isFinance && (
          <form className="search" onSubmit={(e) => void ask(e)}>
            <label>Return<select value={code} onChange={(e) => setCode(e.target.value)}>
              {RETURN_FORMS.map((f) => <option key={f.code} value={f.code}>{f.label}</option>)}
            </select></label>
            <label>Period end<input type="date" value={periodEnd} onChange={(e) => setPeriodEnd(e.target.value)} /></label>
            <button type="submit" disabled={prepare.busy}>Prepare return</button>
          </form>
        )}
        <ProblemBox problem={prepare.error ?? list.error ?? download.error} />
        {list.loading && !list.data ? <Loading /> : !list.data?.length ? <Empty>No returns prepared yet.</Empty> : (
          <table>
            <thead><tr><th>Return</th><th>Period end</th><th>Due</th><th>Status</th><th>Prepared</th><th>Signatories</th><th>Submission</th><th /></tr></thead>
            <tbody>{list.data.map((s) => (
              <tr key={s.submissionId}>
                <td>{s.form}<div className="muted small">{s.title}</div></td>
                <td>{s.periodEnd}</td>
                <td>{s.dueDate}{s.late && <div className="problem small">late</div>}</td>
                <td><Status value={s.status ?? ""} />{s.withdrawnReason && <div className="muted small">{s.withdrawnReason}</div>}</td>
                <td>{s.preparedBy}<div className="muted small">{when(s.preparedAt)}</div></td>
                <td>{s.signatory1 ?? <span className="muted">none yet</span>}{s.signatory2 && <div>{s.signatory2}</div>}</td>
                <td>{s.submittedReference ? <>{s.submittedReference}<div className="muted small">{s.submittedOn} by {s.submittedBy}</div></> : ""}</td>
                <td>
                  <button type="button" className="secondary" onClick={() => void content(s)}>Download figures</button>
                  <div className="muted small" title={s.sha256}>SHA-256 {s.sha256?.slice(0, 12)}...</div>
                  <Actions s={s} onDone={list.reload} />
                </td>
              </tr>
            ))}</tbody>
          </table>
        )}
      </Section>
    </>
  );
}
