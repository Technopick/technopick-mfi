import { useState, type FormEvent } from "react";
import { Link } from "react-router";
import { useApi } from "../api/ApiContext";
import { saveFile, type Schemas } from "../api/client";
import { Empty, Loading, Money, ProblemBox, Section, when } from "../components/ui";
import { useAction, useLoad } from "../hooks";

type Issue = Schemas["StatementIssue"];

const BASE = "/api/v1/savings";

/**
 * On the account page: download the statement for the period shown as a PDF. Every PDF is entered in the statement
 * register with its fingerprint, so a lender or embassy can have it checked later (ADR-0060).
 */
export function StatementPdfButton({ accountNumber, from, to }: { accountNumber: string; from: string; to: string }) {
  const api = useApi();
  const action = useAction();
  const [issued, setIssued] = useState<string | null>(null);
  const issues = useLoad<Issue[]>(`${BASE}/accounts/${encodeURIComponent(accountNumber)}/statements`);

  async function download() {
    const q = new URLSearchParams();
    if (from) q.set("from", from);
    if (to) q.set("to", to);
    const d = await action.run(() =>
      api.download(`${BASE}/accounts/${encodeURIComponent(accountNumber)}/statement.pdf${q.size ? `?${q}` : ""}`));
    if (d) {
      saveFile(d);
      setIssued(d.reference);
      issues.reload();
    }
  }

  return (
    <div className="statement-pdf">
      <button type="button" className="secondary" disabled={action.busy} onClick={() => void download()}>
        {action.busy ? "Preparing PDF..." : "Download PDF statement"}
      </button>
      {issued && <p role="status">Statement {issued} issued and entered in the register.</p>}
      <ProblemBox problem={action.error} />
      {!!issues.data?.length && (
        <details>
          <summary>PDF statements issued for this account ({issues.data.length})</summary>
          <IssueTable issues={issues.data} />
        </details>
      )}
    </div>
  );
}

function IssueTable({ issues }: { issues: Issue[] }) {
  return (
    <table className="compact">
      <thead><tr><th>Reference</th><th>Period</th><th className="num">Closing</th><th>Pages</th><th>Issued</th></tr></thead>
      <tbody>
        {issues.map((i) => (
          <tr key={i.reference}>
            <td>{i.reference}</td><td>{i.from} to {i.to}</td>
            <td className="num"><Money amount={i.closingBalance} /></td>
            <td>{i.pages}</td>
            <td>{i.channel === "MEMBER" ? "Member app" : i.issuedBy} - {when(i.issuedAt)}</td>
          </tr>
        ))}
      </tbody>
    </table>
  );
}

function IssueFacts({ issue }: { issue: Issue }) {
  return (
    <dl className="facts">
      <div><dt>Reference</dt><dd>{issue.reference}</dd></div>
      <div><dt>Account</dt><dd><Link to={`/accounts/${issue.accountNumber}`}>{issue.accountNumber}</Link></dd></div>
      <div><dt>Member</dt><dd>{issue.customerName}</dd></div>
      <div><dt>Period</dt><dd>{issue.from} to {issue.to}</dd></div>
      <div><dt>Opening</dt><dd><Money amount={issue.openingBalance} /></dd></div>
      <div><dt>Money in</dt><dd><Money amount={issue.totalCredits} /></dd></div>
      <div><dt>Money out</dt><dd><Money amount={issue.totalDebits} /></dd></div>
      <div><dt>Closing</dt><dd><strong><Money amount={issue.closingBalance} /></strong></dd></div>
      <div><dt>Lines and pages</dt><dd>{issue.lines} lines, {issue.pages} pages</dd></div>
      <div><dt>Issued</dt><dd>{issue.issuedBy} - {when(issue.issuedAt)}</dd></div>
    </dl>
  );
}

/**
 * Check a statement someone brings in: upload the PDF (it must match a register entry byte for byte) or look up the
 * reference printed on it and compare the figures.
 */
export function StatementCheckPage() {
  const api = useApi();
  const action = useAction();
  const [file, setFile] = useState<File | null>(null);
  const [reference, setReference] = useState("");
  const [result, setResult] = useState<{ how: "file" | "reference"; issue: Issue } | null>(null);

  async function checkFile(e: FormEvent) {
    e.preventDefault();
    if (!file) return;
    setResult(null);
    const issue = await action.run(() => api.upload<Issue>(`${BASE}/statements/verify`, file, "application/pdf"));
    if (issue) setResult({ how: "file", issue });
  }

  async function lookUp(e: FormEvent) {
    e.preventDefault();
    setResult(null);
    const issue = await action.run(() => api.get<Issue>(`${BASE}/statements/${encodeURIComponent(reference.trim())}`));
    if (issue) setResult({ how: "reference", issue });
  }

  return (
    <>
      <h1>Check a statement</h1>
      <Section title="Upload the PDF">
        <p className="muted">The file must be exactly the one issued. Any change to it, even one character, means it will not match.</p>
        <form className="search" onSubmit={(e) => void checkFile(e)}>
          <label>Statement PDF<input type="file" accept="application/pdf,.pdf"
            onChange={(e) => setFile(e.target.files?.[0] ?? null)} /></label>
          <button type="submit" disabled={!file || action.busy}>Check file</button>
        </form>
      </Section>
      <Section title="Or look up the reference">
        <p className="muted">For a printed copy: compare the figures below with the paper.</p>
        <form className="search" onSubmit={(e) => void lookUp(e)}>
          <label>Reference<input value={reference} placeholder="ST-..." onChange={(e) => setReference(e.target.value)} /></label>
          <button type="submit" disabled={reference.trim().length < 5 || action.busy}>Look up</button>
        </form>
      </Section>
      <ProblemBox problem={action.error} />
      {action.busy && <Loading />}
      {result && (
        <Section title={result.how === "file" ? "Genuine: this file matches the register" : "Register entry"}>
          <IssueFacts issue={result.issue} />
        </Section>
      )}
      {!result && !action.error && !action.busy && <Empty>Nothing checked yet.</Empty>}
    </>
  );
}
