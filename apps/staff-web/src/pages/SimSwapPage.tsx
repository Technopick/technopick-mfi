import { useState, type FormEvent } from "react";
import { useApi } from "../api/ApiContext";
import type { Schemas } from "../api/client";
import { useAuth } from "../auth/AuthContext";
import { actorOf, hasAnyRole } from "../auth/session";
import { Empty, Loading, OwnItemNote, ProblemBox, Section, Status, when } from "../components/ui";
import { useAction, useLoad } from "../hooks";

type Settings = Schemas["SimSwapSettings"];
type Check = Schemas["SimSwapCheckView"];

const BASE = "/api/v1/sim-swap";
const HOLD_TEXT: Record<string, string> = {
  RECENT_SWAP: "SIM changed recently",
  CHECK_FAILED: "the provider did not answer",
};

function subject(c: Check): string {
  return c.purpose === "B2C_PAYOUT" ? `M-Pesa payout for loan ${c.reference}`
    : c.purpose === "USSD_LOGIN" ? `USSD login for member ${c.reference}` : `PIN setup for member ${c.reference}`;
}

/**
 * SIM-swap checks (ADR-0080). With checks on, approving an M-Pesa loan payout or a PIN setup asks the mobile network
 * when the member's SIM last changed. A recent change, or a provider that keeps failing, holds the action until a
 * person who neither asked for nor approved it releases or blocks it. USSD logins can be checked too (ADR-0086).
 */
export function SimSwapPage() {
  const api = useApi();
  const { session } = useAuth();
  const me = session ? actorOf(session) : "";
  const isSupervisor = hasAnyRole(session, "SUPERVISOR");
  const [all, setAll] = useState(false);
  const settings = useLoad<Settings>(`${BASE}/settings`);
  const checks = useLoad<Check[]>(`${BASE}/checks${all ? "?all=true" : ""}`);
  const action = useAction();
  const [notice, setNotice] = useState<string | null>(null);
  const [reasons, setReasons] = useState<Record<string, string>>({});
  const [enabled, setEnabled] = useState<boolean | null>(null);
  const [days, setDays] = useState<string | null>(null);
  const [logins, setLogins] = useState<boolean | null>(null);
  const [hours, setHours] = useState<string | null>(null);
  const s = settings.data;
  const shownEnabled = enabled ?? s?.enabled ?? false;
  const shownDays = days ?? String(s?.holdDays ?? "");
  const shownLogins = logins ?? s?.checkLogins ?? false;
  const shownHours = hours ?? String(s?.loginValidHours ?? 24);
  const daysOk = /^\d{1,2}$/.test(shownDays) && Number(shownDays) >= 1 && Number(shownDays) <= 90
    && /^\d{1,3}$/.test(shownHours) && Number(shownHours) >= 1 && Number(shownHours) <= 168;
  const reason = (id: string | undefined) => (reasons[id ?? ""] ?? "").trim();

  async function save(e: FormEvent) {
    e.preventDefault();
    const r = await action.run(() => api.put<Settings>(`${BASE}/settings`, { enabled: shownEnabled, holdDays: Number(shownDays),
      checkLogins: shownLogins, loginValidHours: Number(shownHours) }));
    if (r) {
      setNotice(r.enabled ? `SIM-swap checks are on: a SIM changed within ${r.holdDays} days holds the action.`
        + (r.checkLogins ? ` USSD logins are checked too, each clear check lasting ${r.loginValidHours} hours.` : "")
        : "SIM-swap checks are off. Checks already recorded still need their answer or a decision.");
      setEnabled(null);
      setDays(null);
      setLogins(null);
      setHours(null);
      settings.reload();
    }
  }

  async function decide(c: Check, what: "release" | "block") {
    const r = await action.run(() => api.post<Check>(`${BASE}/checks/${c.checkId}/${what}`, { reason: reason(c.checkId) }));
    if (r) {
      setNotice(what === "release"
        ? `${subject(c)} released${c.purpose === "B2C_PAYOUT" ? ": the payment is sent."
          : c.purpose === "USSD_LOGIN" ? ": the member can log in." : ": the member can choose a PIN."}`
        : `${subject(c)} blocked${c.purpose === "B2C_PAYOUT" ? ": no money is sent and the loan stays approved."
          : ": the PIN is locked."}`);
      setReasons({ ...reasons, [c.checkId ?? ""]: "" });
      checks.reload();
      settings.reload();
    }
  }

  return (
    <>
      <h1>SIM-swap checks</h1>
      <p className="muted">With checks on, approving an M-Pesa loan payout or a member PIN setup asks the mobile network when the
        member's SIM card last changed. A change within the hold period, or a provider that fails three times, holds the payout or
        PIN setup. Call the member on a number from their file or see them with their ID, then release or block it. You cannot
        decide a hold on something you asked for or approved.</p>
      <ProblemBox problem={action.error ?? settings.error ?? checks.error} />
      {notice && <p className="ok" role="status">{notice}</p>}
      {(s?.held ?? 0) > 0 && <p className="warning" role="alert">{s?.held} payout(s) or PIN setup(s) are held and waiting for a decision.</p>}

      <Section title="Settings">
        {!s ? <Loading /> : (
          <p>
            {s.enabled ? `On: a SIM changed within ${s.holdDays} days holds the action.` : "Off: payouts and PIN setups go ahead without a check."}
            {s.enabled && (s.checkLogins ? ` USSD logins are checked; a clear check lets the member log in for ${s.loginValidHours} hours.`
              : " USSD logins are not checked.")}
            {s.defaults ? " (defaults, not yet set)" : ` Set by ${s.setBy}, ${when(s.setAt)}.`}
            {(s.pending ?? 0) > 0 && ` ${s.pending} check(s) waiting for the provider.`}
          </p>
        )}
        {isSupervisor && s && (
          <form onSubmit={(e) => void save(e)}>
            <div className="form">
              <label><input type="checkbox" checked={shownEnabled} onChange={(e) => setEnabled(e.target.checked)} /> Check SIM swaps</label>
              <label>Hold period (days)<input value={shownDays} onChange={(e) => setDays(e.target.value)} inputMode="numeric"
                maxLength={2} /></label>
              <label><input type="checkbox" checked={shownLogins} onChange={(e) => setLogins(e.target.checked)} /> Also check USSD
                logins</label>
              <label>A clear login check lasts (hours)<input value={shownHours} onChange={(e) => setHours(e.target.value)}
                inputMode="numeric" maxLength={3} /></label>
            </div>
            <p className="small muted">Switch checks on only once a SIM-swap provider is connected; until then every check waits and
              raises an alert.</p>
            <div className="actions"><button type="submit" disabled={action.busy || !daysOk}>Save settings</button></div>
          </form>
        )}
      </Section>

      <Section title="Checks">
        <label><input type="checkbox" checked={all} onChange={(e) => setAll(e.target.checked)} /> Show decided and clear checks</label>
        {checks.loading && !checks.data ? <Loading /> : !checks.data?.length ? <Empty>No checks waiting or on hold.</Empty> : (
          <table>
            <thead><tr><th>For</th><th>Phone</th><th>Status</th><th>Last SIM change</th><th>Asked</th><th /></tr></thead>
            <tbody>{checks.data.map((c) => (
              <tr key={c.checkId}>
                <td>{subject(c)}</td>
                <td>{c.phone}</td>
                <td><Status value={c.status} />
                  {c.holdReason && <div className="small muted">{HOLD_TEXT[c.holdReason] ?? c.holdReason}</div>}
                  {c.status === "PENDING" && (c.attempts ?? 0) > 0 && <div className="small muted">{c.attempts} failed attempt(s): {c.lastFailure}</div>}
                  {c.decisionReason && <div className="small muted">{c.decidedBy}: {c.decisionReason}</div>}</td>
                <td>{c.lastSwapAt ? when(c.lastSwapAt) : c.resultAt ? "none known" : ""}
                  {c.provider && <div className="small muted">{c.provider}</div>}</td>
                <td className="small">approved by {c.requestedBy}, {when(c.requestedAt)}</td>
                <td>{c.status !== "HELD" ? null : c.requestedBy === me ? <OwnItemNote /> : (
                  <span className="row-actions">
                    <input aria-label={`How it was verified, ${c.reference}`} placeholder="how the member and the SIM change were verified"
                      value={reasons[c.checkId ?? ""] ?? ""} maxLength={300}
                      onChange={(e) => setReasons({ ...reasons, [c.checkId ?? ""]: e.target.value })} />
                    <button type="button" disabled={action.busy || reason(c.checkId).length < 10}
                      onClick={() => void decide(c, "release")}>Release</button>
                    <button type="button" className="secondary" disabled={action.busy || reason(c.checkId).length < 10}
                      onClick={() => void decide(c, "block")}>Block</button>
                  </span>
                )}</td>
              </tr>
            ))}</tbody>
          </table>
        )}
      </Section>
    </>
  );
}
