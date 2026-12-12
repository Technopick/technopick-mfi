import { useState, type FormEvent } from "react";
import { useApi } from "../api/ApiContext";
import type { Schemas } from "../api/client";
import { useAuth } from "../auth/AuthContext";
import { hasAnyRole } from "../auth/session";
import { Empty, Loading, ProblemBox, Section, when } from "../components/ui";
import { useAction, useLoad } from "../hooks";

type Calendar = Schemas["Calendar"];
type Holiday = Schemas["Holiday"];

const BASE = "/api/v1/calendar";
const DAY = new Intl.DateTimeFormat("en-KE", { weekday: "long", timeZone: "UTC" });
const weekday = (d?: string) => (d ? DAY.format(new Date(`${d}T00:00:00Z`)) : "");

/**
 * The institution's closed days. An instalment due on a closed day may be paid on the next open day without penalty,
 * arrears or a missed-payment SMS; end of day still runs every day.
 */
export function CalendarPage() {
  const api = useApi();
  const { session } = useAuth();
  const canEdit = hasAnyRole(session, "OPERATIONS", "SUPERVISOR");
  const isSupervisor = hasAnyRole(session, "SUPERVISOR");
  const cal = useLoad<Calendar>(BASE);
  const action = useAction();
  const [date, setDate] = useState("");
  const [name, setName] = useState("");
  const [reasons, setReasons] = useState<Record<string, string>>({});
  const [notice, setNotice] = useState<string | null>(null);
  const c = cal.data;

  async function add(e: FormEvent) {
    e.preventDefault();
    const r = await action.run(() => api.post<Holiday>(`${BASE}/holidays`, { date, name: name.trim() }));
    if (r) {
      setNotice(`${r.name} on ${weekday(r.date)} ${r.date} added.`);
      setDate("");
      setName("");
      cal.reload();
    }
  }

  async function remove(h: Holiday) {
    const r = await action.run(() => api.post<Holiday>(`${BASE}/holidays/${h.holidayId}/remove`,
      { reason: (reasons[h.holidayId ?? ""] ?? "").trim() }));
    if (r) {
      setNotice(`${r.name} on ${r.date} removed.`);
      cal.reload();
    }
  }

  async function weekend(saturdayClosed: boolean, sundayClosed: boolean) {
    const r = await action.run(() => api.put<Calendar>(`${BASE}/settings`, { saturdayClosed, sundayClosed }));
    if (r) {
      setNotice("Weekend days saved; they apply from the next end of day.");
      cal.reload();
    }
  }

  const upcoming = (c?.holidays ?? []).filter((h) => !h.removedAt && (h.date ?? "") > (c?.businessDate ?? ""));
  const past = (c?.holidays ?? []).filter((h) => h.removedAt || (h.date ?? "") <= (c?.businessDate ?? ""));
  return (
    <>
      <h1>Calendar</h1>
      <p className="muted">An instalment due on a closed day may be paid on the next open day without penalty, arrears or a
        missed-payment SMS. Interest and contractual due dates do not change, and end of day still runs every day.</p>
      {notice && <p className="ok" role="status">{notice}</p>}
      <ProblemBox problem={cal.error ?? action.error} />
      {cal.loading && !c ? <Loading /> : c && (
        <>
          <p>Business date {weekday(c.businessDate)} {c.businessDate}; next open day after it: {weekday(c.nextBusinessDay)} {c.nextBusinessDay}.</p>
          <Section title="Weekends">
            <label><input type="checkbox" checked={!!c.saturdayClosed} disabled={!isSupervisor || action.busy}
              onChange={(e) => void weekend(e.target.checked, !!c.sundayClosed)} /> Closed on Saturdays</label>
            <label><input type="checkbox" checked={!!c.sundayClosed} disabled={!isSupervisor || action.busy}
              onChange={(e) => void weekend(!!c.saturdayClosed, e.target.checked)} /> Closed on Sundays</label>
            {!isSupervisor && <p className="muted small">A supervisor changes the weekend days.</p>}
          </Section>
          <Section title="Coming public holidays">
            {!upcoming.length ? <Empty>No holidays entered.</Empty> : (
              <table>
                <thead><tr><th>Date</th><th>Holiday</th><th>Added by</th><th /></tr></thead>
                <tbody>{upcoming.map((h) => (
                  <tr key={h.holidayId}>
                    <td>{weekday(h.date)} {h.date}</td><td>{h.name}</td>
                    <td>{h.addedBy}<div className="muted small">{when(h.addedAt)}</div></td>
                    <td>{canEdit && (
                      <span className="row-actions">
                        <input aria-label={`Reason to remove ${h.name}`} placeholder="reason to remove"
                          value={reasons[h.holidayId ?? ""] ?? ""} onChange={(e) => setReasons({ ...reasons, [h.holidayId ?? ""]: e.target.value })} />
                        <button type="button" className="secondary" disabled={action.busy || (reasons[h.holidayId ?? ""] ?? "").trim().length < 3}
                          onClick={() => void remove(h)}>Remove</button>
                      </span>
                    )}</td>
                  </tr>
                ))}</tbody>
              </table>
            )}
            {canEdit && (
              <form onSubmit={(e) => void add(e)} className="inline">
                <label>Date<input type="date" value={date} min={c.businessDate} onChange={(e) => setDate(e.target.value)} /></label>
                <label>Holiday<input value={name} onChange={(e) => setName(e.target.value)} placeholder="e.g. Jamhuri Day" /></label>
                <button type="submit" disabled={action.busy || !date || name.trim().length < 3}>Add holiday</button>
              </form>
            )}
          </Section>
          {past.length > 0 && (
            <Section title="Recent and removed">
              <table className="compact">
                <thead><tr><th>Date</th><th>Holiday</th><th>Status</th></tr></thead>
                <tbody>{past.map((h) => (
                  <tr key={h.holidayId}>
                    <td>{h.date}</td><td>{h.name}</td>
                    <td>{h.removedAt ? `removed by ${h.removedBy}: ${h.removalReason}` : "kept"}</td>
                  </tr>
                ))}</tbody>
              </table>
            </Section>
          )}
        </>
      )}
    </>
  );
}
