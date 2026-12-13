import { NavLink, Outlet } from "react-router";
import { useAuth } from "../auth/AuthContext";
import { hasAnyRole } from "../auth/session";

/** Navigation entries and the roles that see them (the API enforces the same roles). */
export const NAV: { to: string; label: string; roles: string[] }[] = [
  { to: "/", label: "Worklist", roles: [] },
  { to: "/customers", label: "Customers", roles: ["LOAN_OFFICER", "TELLER", "BRANCH_MANAGER", "OPERATIONS", "SUPERVISOR"] },
  { to: "/teller", label: "Teller", roles: ["TELLER", "BRANCH_MANAGER", "SUPERVISOR"] },
  { to: "/applications", label: "Loan applications", roles: ["LOAN_OFFICER", "BRANCH_MANAGER"] },
  { to: "/loan-limits", label: "Loan limits", roles: ["LOAN_OFFICER", "BRANCH_MANAGER", "SUPERVISOR", "FINANCE"] },
  { to: "/guarantor-calls", label: "Guarantor calls", roles: ["LOAN_OFFICER", "BRANCH_MANAGER", "SUPERVISOR", "FINANCE"] },
  { to: "/disbursements", label: "Disbursements", roles: ["LOAN_OFFICER", "OPERATIONS", "BRANCH_MANAGER", "SUPERVISOR"] },
  { to: "/mpesa", label: "M-Pesa close-out", roles: ["OPERATIONS", "SUPERVISOR"] },
  { to: "/suspense", label: "Suspense", roles: ["OPERATIONS", "SUPERVISOR"] },
  { to: "/shares", label: "Member shares", roles: ["TELLER", "LOAN_OFFICER", "BRANCH_MANAGER", "OPERATIONS", "SUPERVISOR", "FINANCE"] },
  { to: "/fixed-deposits", label: "Fixed deposits", roles: ["TELLER", "LOAN_OFFICER", "BRANCH_MANAGER", "OPERATIONS", "SUPERVISOR", "FINANCE"] },
  { to: "/savings-rates", label: "Savings rates", roles: ["FINANCE", "SUPERVISOR", "OPERATIONS"] },
  { to: "/member-exits", label: "Members leaving", roles: ["TELLER", "LOAN_OFFICER", "BRANCH_MANAGER", "OPERATIONS", "SUPERVISOR", "FINANCE"] },
  { to: "/account-closures", label: "Account closures", roles: ["TELLER", "BRANCH_MANAGER", "SUPERVISOR", "FINANCE", "OPERATIONS"] },
  { to: "/statements/check", label: "Check a statement", roles: ["TELLER", "LOAN_OFFICER", "OPERATIONS", "BRANCH_MANAGER", "SUPERVISOR"] },
  { to: "/loans", label: "Loan schedule", roles: ["LOAN_OFFICER", "BRANCH_MANAGER", "TELLER", "OPERATIONS"] },
  { to: "/portfolio", label: "Portfolio at risk", roles: ["BRANCH_MANAGER", "SUPERVISOR", "OPERATIONS", "LOAN_OFFICER"] },
  { to: "/write-offs", label: "Write-offs", roles: ["BRANCH_MANAGER", "OPERATIONS", "SUPERVISOR"] },
  { to: "/credit-refunds", label: "Credit refunds", roles: ["BRANCH_MANAGER", "OPERATIONS", "SUPERVISOR", "FINANCE"] },
  { to: "/pin-requests", label: "PIN requests", roles: ["BRANCH_MANAGER", "SUPERVISOR"] },
  { to: "/sim-swap", label: "SIM-swap checks", roles: ["BRANCH_MANAGER", "SUPERVISOR", "OPERATIONS"] },
  { to: "/reschedules", label: "Reschedules", roles: ["BRANCH_MANAGER", "SUPERVISOR", "FINANCE"] },
  { to: "/sms", label: "SMS", roles: ["OPERATIONS", "SUPERVISOR"] },
  { to: "/ledger", label: "General ledger", roles: ["FINANCE", "SUPERVISOR", "OPERATIONS"] },
  { to: "/regulatory", label: "Prudential returns", roles: ["FINANCE", "SUPERVISOR"] },
  { to: "/regulatory/returns", label: "SASRA returns", roles: ["FINANCE", "SUPERVISOR"] },
  { to: "/regulatory/insiders", label: "Insiders and contingencies", roles: ["FINANCE", "SUPERVISOR"] },
  { to: "/regulatory/forms", label: "Statement forms", roles: ["FINANCE", "SUPERVISOR"] },
  { to: "/mpesa-statements", label: "M-Pesa statements", roles: ["FINANCE", "SUPERVISOR"] },
  { to: "/b2c-float", label: "B2C float", roles: ["OPERATIONS", "FINANCE", "SUPERVISOR"] },
  { to: "/provisioning", label: "Provisioning", roles: ["FINANCE"] },
  { to: "/ledger/year-end", label: "Year-end close", roles: ["FINANCE", "SUPERVISOR"] },
  { to: "/ledger/appropriations", label: "Appropriations", roles: ["FINANCE", "SUPERVISOR"] },
  { to: "/dividends", label: "Dividends", roles: ["FINANCE", "SUPERVISOR"] },
  { to: "/audit", label: "Audit trail", roles: ["SUPERVISOR"] },
  { to: "/end-of-day", label: "End of day", roles: ["OPERATIONS", "BRANCH_MANAGER", "SUPERVISOR"] },
  { to: "/calendar", label: "Calendar", roles: ["OPERATIONS", "BRANCH_MANAGER", "SUPERVISOR"] },
  { to: "/cash-orders", label: "Cash orders", roles: ["BRANCH_MANAGER", "OPERATIONS", "SUPERVISOR", "FINANCE"] },
];

export function Layout() {
  const { session, signOut } = useAuth();
  const items = NAV.filter((n) => n.roles.length === 0 || hasAnyRole(session, ...n.roles));
  return (
    <div className="shell">
      <aside className="nav">
        <div className="brand">Technopick</div>
        <nav aria-label="Main">
          {items.map((n) => (
            <NavLink key={n.to} to={n.to} end={n.to === "/"}>
              {n.label}
            </NavLink>
          ))}
        </nav>
        <div className="who">
          <div>{session?.name}</div>
          <div className="muted small">{session?.roles.join(", ") || "no roles"}</div>
          <button type="button" className="link" onClick={() => void signOut()}>
            Sign out
          </button>
        </div>
      </aside>
      <main className="content">
        <Outlet />
      </main>
    </div>
  );
}
