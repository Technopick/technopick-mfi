import { cleanup, fireEvent, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { ApiError, createApi } from "./api/client";
import { sessionFromToken } from "./auth/session";
import { loadConfig } from "./config";
import { formatAmount, formatMoney, fromCents, isAmount, toCents } from "./money";
import { fakeApi, renderAt, session } from "./test-utils";

function jwt(payload: object): string {
  const b64 = (o: object) => btoa(JSON.stringify(o)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  return `${b64({ alg: "none" })}.${b64(payload)}.sig`;
}

const application = {
  applicationId: "a-1", customerRef: "CUST-500", productCode: "BIASHARA", branchCode: "NBO01",
  principal: "100000.00", currency: "KES", termMonths: 12, firstDueDate: "2026-12-18", purpose: "Restock",
  status: "SUBMITTED", submittedBy: "user:officer-1", submittedAt: "2026-11-18T10:00:00Z",
  quote: {
    productCode: "BIASHARA", productVersion: 1, interestMethod: "REDUCING_BALANCE", annualRate: "0.24",
    principal: "100000.00", termMonths: 12, upfrontFee: "2000.00", netDisbursement: "98000.00",
    totalInterest: "13471.52", totalRepayable: "113471.52",
    installments: [{ number: 1, dueDate: "2026-12-18", principal: "7455.96", interest: "2000.00", total: "9455.96", closingBalance: "92544.04" }],
  },
};

const noTill = {
  "GET /api/v1/savings/till-sessions/mine": () => {
    throw new ApiError({ status: 404, title: "Not Found", detail: "no till open" });
  },
  "GET /api/v1/savings/tills": () => [],
};

const SCHEDULE_OFF = { enabled: false, runAt: "21:00", timeZone: "Africa/Nairobi", overrunMinutes: 60, maxAttempts: 3,
  retryMinutes: 15, maxCatchUpDays: 3, nextCutOff: "2026-11-28T21:00:00+03:00" };
const SCHEDULE_ON = { ...SCHEDULE_OFF, enabled: true, updatedBy: "user:sup-1", updatedAt: "2026-11-20T09:00:00Z" };

const noGuarantees = (loanNumber: string) => ({ loanNumber, borrowerNumber: "CU26-0000001", loanStatus: "ACTIVE", daysPastDue: 0,
  minDaysPastDue: 0, owed: "0.00", locked: "0.00", callable: "0.00", callAllowed: false, guarantees: [] });

describe("money", () => {
  it("formats decimal strings without floating point", () => {
    expect(formatAmount("1234567.5")).toBe("1,234,567.50");
    expect(formatAmount("0.1")).toBe("0.10");
    expect(formatAmount("9007199254740993.99")).toBe("9,007,199,254,740,993.99"); // beyond float precision
    expect(formatMoney("98000.00")).toBe("KES 98,000.00");
    expect(formatAmount("-12345.5")).toBe("-12,345.50"); // a deficit
    expect(formatAmount("--1")).toBe("--1");
    expect(toCents("1000")).toBe(100000n);
    expect(toCents("0.5")).toBe(50n);
    expect(toCents("1.005")).toBeNull();
    expect(fromCents(5490000n)).toBe("54900.00");
    expect(fromCents(-5n)).toBe("-0.05");
  });
  it("accepts only plain amounts with at most two decimals", () => {
    expect(isAmount("50000")).toBe(true);
    expect(isAmount("50000.50")).toBe(true);
    for (const bad of ["1.005", "1e3", "-1", "1,000", "", "abc"]) expect(isAmount(bad)).toBe(false);
  });
});

describe("session", () => {
  it("reads roles from a nested claim and the tenant", () => {
    const s = sessionFromToken(jwt({ sub: "u-1", tenant_id: "t-9", realm_access: { roles: ["TELLER"] } }), "realm_access.roles");
    expect(s.roles).toEqual(["TELLER"]);
    expect(s.tenantId).toBe("t-9");
  });
});

describe("api client", () => {
  it("sends the bearer token and surfaces problem details", async () => {
    const fetchFn = vi.fn(async (_url: RequestInfo | URL, init?: RequestInit) => {
      expect((init?.headers as Record<string, string>).Authorization).toBe("Bearer tok");
      return new Response(JSON.stringify({ title: "Conflict", detail: "application is already APPROVED", code: "X" }), { status: 409 });
    });
    const api = createApi("", () => "tok", fetchFn as unknown as typeof fetch);
    const err = await api.post("/x", {}).catch((e: unknown) => e);
    expect(err).toBeInstanceOf(ApiError);
    expect((err as ApiError).problem).toMatchObject({ status: 409, title: "Conflict", detail: "application is already APPROVED" });
  });
});

describe("config", () => {
  const respond = (body: object) => (async () => new Response(JSON.stringify(body))) as unknown as typeof fetch;
  it("requires an identity provider over https", async () => {
    await expect(loadConfig(respond({ oidcClientId: "x" }))).rejects.toThrow(/oidcAuthority/);
    await expect(loadConfig(respond({ oidcAuthority: "http://idp.example", oidcClientId: "x" }))).rejects.toThrow(/https/);
    await expect(loadConfig(respond({ oidcAuthority: "https://idp.example", oidcClientId: "x" }))).resolves.toMatchObject({ rolesClaim: "roles" });
  });
});

describe("screens", () => {
  it("lets a different manager approve, and posts to the approve endpoint", async () => {
    const { api, calls } = fakeApi({
      "GET /api/v1/lending/applications/a-1": () => application,
      "POST /api/v1/lending/applications/a-1/approve": () => ({ ...application, status: "APPROVED", loanNumber: "LN26-0000001" }),
    });
    renderAt("/applications/a-1", session("manager-1", "BRANCH_MANAGER"), api);
    expect(await screen.findByText("KES 98,000.00")).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: /approve and create loan/i }));
    await waitFor(() => expect(calls.some((c) => c.method === "POST" && c.path.endsWith("/approve"))).toBe(true));
  });

  it("hides approval from the submitter (four eyes) and requires a decline reason", async () => {
    const { api } = fakeApi({ "GET /api/v1/lending/applications/a-1": () => application });
    renderAt("/applications/a-1", session("officer-1", "LOAN_OFFICER", "BRANCH_MANAGER"), api);
    expect(await screen.findByText(/a colleague must decide/i)).toBeTruthy();
    expect(screen.queryByRole("button", { name: /approve/i })).toBeNull();
  });

  it("disables decline until a reason is given", async () => {
    const { api } = fakeApi({ "GET /api/v1/lending/applications/a-1": () => application });
    renderAt("/applications/a-1", session("manager-1", "BRANCH_MANAGER"), api);
    const decline = await screen.findByRole("button", { name: /decline/i });
    expect((decline as HTMLButtonElement).disabled).toBe(true);
    await userEvent.type(screen.getByLabelText(/reason/i), "Existing arrears");
    expect((decline as HTMLButtonElement).disabled).toBe(false);
  });

  it("shows only the navigation a teller may use", async () => {
    const { api } = fakeApi({});
    renderAt("/", session("teller-1", "TELLER"), api);
    const nav = await screen.findByRole("navigation", { name: "Main" });
    expect(within(nav).getAllByRole("link").map((a) => a.textContent)).toEqual(["Worklist", "Customers", "Teller", "Member shares", "Fixed deposits", "Members leaving", "Account closures", "Check a statement", "Loan schedule"]);
  });

  it("validates the amount locally and sends it as a string with an idempotency key", async () => {
    const { api, calls } = fakeApi({
      "POST /api/v1/lending/applications": () => ({ applicationId: "a-2", status: "SUBMITTED", replayed: false }),
      "GET /api/v1/lending/applications/a-2": () => ({ ...application, applicationId: "a-2" }),
    });
    renderAt("/applications/new", session("officer-1", "LOAN_OFFICER"), api);
    await userEvent.type(await screen.findByLabelText(/customer number/i), "CU26-0000001");
    await userEvent.type(screen.getByLabelText(/product code/i), "BIASHARA");
    await userEvent.type(screen.getByLabelText(/branch code/i), "NBO01");
    await userEvent.type(screen.getByLabelText(/amount/i), "1000.005");
    await userEvent.type(screen.getByLabelText(/purpose/i), "Stock");
    await userEvent.click(screen.getByRole("button", { name: /submit for approval/i }));
    expect(await screen.findByText(/at most 2 decimal places/i)).toBeTruthy();
    expect(calls).toHaveLength(0);
    await userEvent.clear(screen.getByLabelText(/amount/i));
    await userEvent.type(screen.getByLabelText(/amount/i), "50000");
    await userEvent.click(screen.getByRole("button", { name: /submit for approval/i }));
    await waitFor(() => expect(calls[0]?.method).toBe("POST"));
    const body = calls[0]?.body as Record<string, unknown>;
    expect(body.principal).toBe("50000");
    expect(typeof body.idempotencyKey).toBe("string");
  });

  it("shows the API's reason when an action is refused", async () => {
    const { api } = fakeApi({
      "GET /api/v1/payments/mpesa/b2c/disbursements": () => { throw new ApiError({ status: 403, title: "Not allowed" }); },
    });
    renderAt("/disbursements", session("manager-1", "BRANCH_MANAGER"), api);
    expect((await screen.findByRole("alert")).textContent).toContain("Not allowed");
  });

  it("cannot register a customer without recorded consent, and hides verification from the registrar", async () => {
    const { api, calls } = fakeApi({
      "GET /api/v1/customers/CU26-0000001": () => ({
        customerNumber: "CU26-0000001", firstName: "Achieng", lastName: "Otieno", status: "PENDING_VERIFICATION",
        createdBy: "user:officer-1", idType: "NATIONAL_ID", idNumber: "12345678", phoneNumber: "254712345678",
      }),
    });
    renderAt("/customers/new", session("officer-1", "LOAN_OFFICER"), api);
    const register = await screen.findByRole("button", { name: /register/i });
    expect((register as HTMLButtonElement).disabled).toBe(true);
    await userEvent.click(screen.getByRole("checkbox"));
    expect((register as HTMLButtonElement).disabled).toBe(false);
    expect(calls).toHaveLength(0);
  });

  it("lets a different manager verify a customer's identity with a note", async () => {
    const customer = {
      customerNumber: "CU26-0000001", firstName: "Achieng", lastName: "Otieno", status: "PENDING_VERIFICATION",
      createdBy: "user:officer-1", idType: "NATIONAL_ID", idNumber: "12345678", phoneNumber: "254712345678",
    };
    const { api, calls } = fakeApi({
      "GET /api/v1/customers/CU26-0000001": () => customer,
      "POST /api/v1/customers/CU26-0000001/verify": () => ({ ...customer, status: "ACTIVE" }),
      "GET /api/v1/savings/accounts?customerNumber=CU26-0000001": () => [],
      "GET /api/v1/customers/CU26-0000001/member-pin": () => ({ customerNumber: "CU26-0000001", status: "NONE", failedAttempts: 0,
        maxAttempts: 3, setups: [], recentEvents: [] }),
    });
    renderAt("/customers/CU26-0000001", session("manager-1", "BRANCH_MANAGER"), api);
    const verify = await screen.findByRole("button", { name: /verify identity/i });
    expect((verify as HTMLButtonElement).disabled).toBe(true);
    await userEvent.type(screen.getByLabelText(/what was checked/i), "National ID sighted at branch");
    await userEvent.click(verify);
    await waitFor(() => expect(calls.some((c) => c.path.endsWith("/verify"))).toBe(true));
  });

  it("tells the teller not to hand over cash while a large withdrawal waits for approval", async () => {
    const account = { accountNumber: "2000000014", customerNumber: "CU26-0000001", customerName: "Achieng Otieno",
      productName: "Savings", currency: "KES", status: "ACTIVE", ledgerBalance: "100000.00", heldAmount: "0.00",
      availableBalance: "100000.00" };
    const { api, calls } = fakeApi({
      "GET /api/v1/savings/accounts/2000000014": () => account,
      "GET /api/v1/savings/accounts/2000000014/statement": () => ({ from: "2026-10-20", to: "2026-11-19", currency: "KES",
        openingBalance: "0.00", closingBalance: "100000.00", totalDebits: "0.00", totalCredits: "100000.00", lines: [] }),
      "POST /api/v1/savings/teller/transactions": (body) => ({ ...(body as object), status: "PENDING_APPROVAL", currency: "KES" }),
      "GET /api/v1/savings/accounts/2000000014/statements": () => [],
      "GET /api/v1/savings/accounts/2000000014/closure-quote": () => ({ accountNumber: "2000000014", currency: "KES",
        balance: "100000.00", interestGross: "0.00", interestTax: "0.00", payout: "100000.00", blockers: [], payoutAccounts: [] }),
    }, 30); // real latency, so a refresh is visible to the UI
    renderAt("/accounts/2000000014", session("teller-1", "TELLER"), api);
    await userEvent.selectOptions(await screen.findByLabelText("Transaction"), "WITHDRAWAL");
    await userEvent.type(screen.getByLabelText(/amount \(KES\)/i), "60000");
    await userEvent.click(screen.getByRole("button", { name: "Post" }));
    expect((await screen.findByRole("status")).textContent).toMatch(/do not pay out/i);
    // The confirmation survives the balance refresh that follows a posting.
    await waitFor(() => expect(calls.filter((c) => c.path === "/api/v1/savings/accounts/2000000014").length).toBe(2));
    await new Promise((r) => setTimeout(r, 100)); // let the refresh complete
    expect(screen.getByRole("status").textContent).toMatch(/do not pay out/i);
    const post = calls.find((c) => c.method === "POST");
    expect((post?.body as Record<string, unknown>).amount).toBe("60000");
  });

  it("lets a teller ask to close one account and a branch manager approve it", async () => {
    const account = { accountNumber: "2000000022", customerNumber: "CU26-0000001", customerName: "Achieng Otieno",
      productName: "Savings", currency: "KES", status: "ACTIVE", ledgerBalance: "20000.00", heldAmount: "0.00",
      availableBalance: "20000.00" };
    const closure = { closureId: "cl-1", accountNumber: "2000000022", customerNumber: "CU26-0000001", currency: "KES",
      reason: "Member consolidating accounts", payoutMethod: "TRANSFER", payoutAccountNumber: "2000000014", status: "REQUESTED",
      requestedBy: "user:teller-1", requestedAt: "2026-11-30T08:00:00Z", balance: "20000.00", interestGross: "6.58",
      interestTax: "0.99", payout: "20005.59", blockers: [] };
    const teller = fakeApi({
      "GET /api/v1/savings/accounts/2000000022": () => account,
      "GET /api/v1/savings/accounts/2000000022/statement": () => ({ from: "2026-11-01", to: "2026-11-30", currency: "KES",
        openingBalance: "0.00", closingBalance: "20000.00", totalDebits: "0.00", totalCredits: "20000.00", lines: [] }),
      "GET /api/v1/savings/accounts/2000000022/statements": () => [],
      "GET /api/v1/savings/accounts/2000000022/closure-quote": () => ({ accountNumber: "2000000022", currency: "KES",
        balance: "20000.00", interestGross: "6.58", interestTax: "0.99", payout: "20005.59", blockers: [],
        payoutAccounts: ["2000000014"] }),
      "POST /api/v1/savings/account-closures": () => closure,
    });
    renderAt("/accounts/2000000022", session("teller-1", "TELLER"), teller.api);
    expect(await screen.findByText(/20,005\.59/)).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Ask to close account" }));
    const ask = screen.getByRole("button", { name: "Ask to close" });
    expect((ask as HTMLButtonElement).disabled).toBe(true);
    await userEvent.type(screen.getByLabelText("Reason"), "Member consolidating accounts");
    await userEvent.click(ask);
    expect(await screen.findByText(/20,005.59 into account 2000000014 if approved today/)).toBeTruthy();
    expect(teller.calls.find((c) => c.path.endsWith("/account-closures"))?.body).toMatchObject({
      accountNumber: "2000000022", payoutMethod: "TRANSFER", payoutAccountNumber: "2000000014", reason: "Member consolidating accounts" });

    cleanup();
    let approved = false;
    const bm = fakeApi({
      "GET /api/v1/savings/account-closures?status=REQUESTED": () => (approved ? [] : [closure]),
      "GET /api/v1/savings/account-closures?status=APPROVED": () => (approved ? [{ ...closure, status: "APPROVED",
        decidedBy: "user:bm-1", businessDate: "2026-11-30" }] : []),
      "POST /api/v1/savings/account-closures/cl-1/approve": () => { approved = true; return { ...closure, status: "APPROVED" }; },
      "GET /api/v1/savings/closure-settings": () => ({ fee: "0.00", payoutsAwaiting: 0, amountAwaiting: "0.00" }),
    });
    renderAt("/account-closures", session("bm-1", "BRANCH_MANAGER"), bm.api);
    await userEvent.click(await screen.findByRole("button", { name: "Approve closure" }));
    expect(await screen.findByText("Account 2000000022 closed: 20,005.59 paid into account 2000000014.")).toBeTruthy();
    expect(await screen.findByText("No closures waiting.")).toBeTruthy();
    expect(screen.getByText("user:bm-1")).toBeTruthy();
  });

  it("lets a teller ask for a bank payout with the closure fee and finance record the payment", async () => {
    const account = { accountNumber: "2000000030", customerNumber: "CU26-0000002", customerName: "Wanjiku Kamau",
      productName: "Savings", currency: "KES", status: "ACTIVE", ledgerBalance: "20000.00", heldAmount: "0.00",
      availableBalance: "20000.00" };
    const closure = { closureId: "cl-9", accountNumber: "2000000031", customerNumber: "CU26-0000002", currency: "KES",
      reason: "Member moving savings", payoutMethod: "BANK", bankName: "Test Bank", bankAccount: "0123456789",
      bankAccountName: "Wanjiku Kamau", status: "REQUESTED", requestedBy: "user:teller-1", requestedAt: "2026-12-13T08:00:00Z",
      balance: "20000.00", interestGross: "0.00", interestTax: "0.00", fee: "150.00", payout: "19850.00", blockers: [] };
    const teller = fakeApi({
      "GET /api/v1/savings/accounts/2000000031": () => ({ ...account, accountNumber: "2000000031" }),
      "GET /api/v1/savings/accounts/2000000031/statement": () => ({ from: "2026-12-01", to: "2026-12-13", currency: "KES",
        openingBalance: "0.00", closingBalance: "20000.00", totalDebits: "0.00", totalCredits: "20000.00", lines: [] }),
      "GET /api/v1/savings/accounts/2000000031/statements": () => [],
      "GET /api/v1/savings/accounts/2000000031/closure-quote": () => ({ accountNumber: "2000000031", currency: "KES",
        balance: "20000.00", interestGross: "0.00", interestTax: "0.00", fee: "150.00", payout: "19850.00", blockers: [],
        payoutAccounts: [], payoutMethods: ["TRANSFER", "CASH", "MPESA", "BANK"], msisdnMasked: "2547*****002" }),
      "POST /api/v1/savings/account-closures": () => closure,
    });
    renderAt("/accounts/2000000031", session("teller-1", "TELLER"), teller.api);
    expect(await screen.findByText("Closure fee")).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Ask to close account" }));
    expect(screen.getByLabelText(/By M-Pesa to 2547\*\*\*\*\*002/)).toBeTruthy();
    await userEvent.click(screen.getByLabelText("By bank transfer"));
    await userEvent.type(screen.getByLabelText("Reason"), "Member moving savings");
    const ask = screen.getByRole("button", { name: "Ask to close" });
    expect((ask as HTMLButtonElement).disabled).toBe(true);
    await userEvent.type(screen.getByLabelText("Bank"), "Test Bank");
    await userEvent.type(screen.getByLabelText("Bank account number"), "0123456789");
    await userEvent.type(screen.getByLabelText("Name on the bank account"), "Wanjiku Kamau");
    await userEvent.click(ask);
    expect(await screen.findByText(/19,850\.00 by bank transfer to Test Bank 0123456789 if approved today \(after a closure fee of 150\.00\)/))
      .toBeTruthy();
    expect(teller.calls.find((c) => c.path.endsWith("/account-closures"))?.body).toMatchObject({
      payoutMethod: "BANK", bankName: "Test Bank", bankAccount: "0123456789", bankAccountName: "Wanjiku Kamau" });

    cleanup();
    let paid = false;
    const approved = { ...closure, status: "APPROVED", decidedBy: "user:bm-1", businessDate: "2026-12-13",
      payoutStatus: "AWAITING_PAYMENT", daysWaiting: 6, overdue: true };
    const settings = { payoutsPayableAccount: "2980-CLOSURE-PAYOUTS", bankAccount: "1020-BANK", fee: "150.00",
      feeIncomeAccount: "4700-CLOSURE-FEES", payoutsAwaiting: 1, amountAwaiting: "19850.00", maxPayoutDays: 5, payoutsOverdue: 1 };
    const fin = fakeApi({
      "GET /api/v1/savings/account-closures?status=REQUESTED": () => [],
      "GET /api/v1/savings/account-closures?status=APPROVED": () => [paid ? { ...approved, payoutStatus: "PAID", paidReference: "FT26001" }
        : approved],
      "GET /api/v1/savings/account-closures?awaitingPayment=true": () => (paid ? [] : [approved]),
      "GET /api/v1/savings/closure-settings": () => ({ ...settings, payoutsAwaiting: paid ? 0 : 1, payoutsOverdue: paid ? 0 : 1 }),
      "POST /api/v1/savings/account-closures/cl-9/payment": () => { paid = true;
        return { ...approved, payoutStatus: "PAID", paidReference: "FT26001" }; },
      "PUT /api/v1/savings/closure-settings": (body) => ({ ...settings, ...(body as object) }),
    });
    renderAt("/account-closures", session("fin-1", "FINANCE"), fin.api);
    expect(await screen.findByText(/1 closure payout\(s\) of/)).toBeTruthy();
    expect(screen.getByText(/1 closure payout\(s\) waiting longer than 5 business/)).toBeTruthy();
    expect(screen.getByText("overdue: waiting 6 business days")).toBeTruthy();
    const record = await screen.findByRole("button", { name: "Record payment" });
    expect((record as HTMLButtonElement).disabled).toBe(true);
    await userEvent.type(screen.getByLabelText("Bank reference for 2000000031"), "FT26001");
    await userEvent.click(record);
    expect(await screen.findByText("Payment of 19,850.00 for account 2000000031 recorded (FT26001).")).toBeTruthy();
    expect(fin.calls.find((c) => c.path.endsWith("/payment"))?.body).toMatchObject({ reference: "FT26001" });
    expect(await screen.findByText("No payouts waiting.")).toBeTruthy();
    const feeBox = screen.getByLabelText("Closure fee");
    await userEvent.clear(feeBox);
    await userEvent.type(feeBox, "200");
    await userEvent.click(screen.getByRole("button", { name: "Save closure settings" }));
    expect(await screen.findByText("Closure settings saved.")).toBeTruthy();
    expect(fin.calls.find((c) => c.method === "PUT")?.body).toMatchObject({ fee: "200", payoutsPayableAccount: "2980-CLOSURE-PAYOUTS",
      bankAccount: "1020-BANK", feeIncomeAccount: "4700-CLOSURE-FEES", maxPayoutDays: 5 });
    expect(screen.queryByText(/waiting longer than/)).toBeNull();
  });

  it("lets finance confirm an insider, record an off-balance-sheet item and keep insiders from guaranteeing", async () => {
    let confirmed = false;
    let allowed = false;
    const pending = { insiderId: "in-2", customerNumber: "CU26-0000005", memberName: "Achieng Otieno", category: "EMPLOYEE",
      position: "Teller", reason: "Employed as teller", fromDate: "2026-11-01", status: "PENDING", recordedBy: "user:sup-1",
      recordedAt: "2026-12-13T07:00:00Z", loans: 0, outstandingPrincipal: "0.00", guaranteesPledged: 0 };
    const director = { insiderId: "in-1", customerNumber: "CU26-0000002", memberName: "Wanjiku Kamau", category: "DIRECTOR",
      position: "Chair", reason: "Elected at the AGM", fromDate: "2026-06-30", status: "ACTIVE", recordedBy: "user:fin-2",
      recordedAt: "2026-07-01T07:00:00Z", decidedBy: "user:sup-1", loans: 1, outstandingPrincipal: "12000.00",
      loansAsOf: "2026-12-12", guaranteesPledged: 1 };
    const fake = fakeApi({
      "GET /api/v1/regulatory/insiders": () => [director, confirmed ? { ...pending, status: "ACTIVE", decidedBy: "user:fin-1" } : pending],
      "GET /api/v1/regulatory/off-balance-items": () => [],
      "GET /api/v1/regulatory/insider-settings": () => ({ insidersMayGuarantee: allowed }),
      "GET /api/v1/regulatory/insider-lending": () => ({ asOf: "2026-12-12", insiders: 1, insidersWithLoans: 0, loans: 0,
        outstandingPrincipal: "0.00", nonPerformingLoans: 0, insidersWithNonPerformingLoans: 0, restrictedProductLoans: 0, lines: [] }),
      "GET /api/v1/regulatory/loan-product-access": () => [],
      "POST /api/v1/regulatory/insiders/in-2/confirm": () => { confirmed = true; return { ...pending, status: "ACTIVE" }; },
      "POST /api/v1/regulatory/off-balance-items": (body) => ({ itemId: "ob-1", status: "PENDING", currency: "KES",
        ...(body as object) }),
      "PUT /api/v1/regulatory/insider-settings": (body) => { allowed = (body as { insidersMayGuarantee: boolean }).insidersMayGuarantee;
        return { insidersMayGuarantee: allowed }; },
    });
    renderAt("/regulatory/insiders", session("fin-1", "FINANCE"), fake.api);
    expect(await screen.findByText("guarantees 1 loan(s)")).toBeTruthy();
    expect(screen.getByText(/Insiders may not guarantee loans/)).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Confirm" }));
    expect(await screen.findByText("insider CU26-0000005 confirmed.", { exact: false })).toBeTruthy();
    expect(fake.calls.some((c) => c.path.endsWith("/insiders/in-2/confirm"))).toBe(true);

    await userEvent.type(screen.getByLabelText("Reference"), "BG-001");
    await userEvent.type(screen.getByLabelText("Counterparty"), "Test Landlord Ltd");
    await userEvent.type(screen.getByLabelText("Amount"), "250000");
    fireEvent.change(screen.getByLabelText("Open from"), { target: { value: "2026-11-01" } });
    await userEvent.type(screen.getByLabelText("Description"), "Bank guarantee for the office lease");
    await userEvent.click(screen.getByRole("button", { name: "Record item" }));
    expect(await screen.findByText("Item BG-001 of 250,000.00 recorded. Another person must confirm it.")).toBeTruthy();
    expect(fake.calls.find((c) => c.path.endsWith("/off-balance-items") && c.method === "POST")?.body).toMatchObject({
      category: "GUARANTEE_COMMITMENT", reference: "BG-001", amount: "250000", fromDate: "2026-11-01" });

    await userEvent.click(screen.getByRole("button", { name: "Allow insiders to guarantee" }));
    expect(await screen.findByText("Insiders may now guarantee loans.")).toBeTruthy();
    expect(fake.calls.find((c) => c.method === "PUT")?.body).toEqual({ insidersMayGuarantee: true });
  });

  it("lets finance give a branch its own bank account and return it to the institution's", async () => {
    let own: string | null = null;
    let changes: unknown[] = [];
    const row = () => ({ branchCode: "NBO01", branchName: "Nairobi", bankAccount: own, cashOrderBank: own ?? "1020-BANK",
      closureBank: own ?? "1020-BANK", updatedBy: own ? "user:fin-1" : undefined });
    const fake = fakeApi({
      "GET /api/v1/savings/cash-order-settings": () => ({ configured: true, cashInTransitAccount: "1190-CIT", bankAccount: "1020-BANK",
        maxTransitDays: 2, overdue: 0, inTransit: "0.00" }),
      "GET /api/v1/savings/cash-orders": () => [],
      "GET /api/v1/savings/branch-bank-accounts": () => [row()],
      "GET /api/v1/savings/branch-bank-accounts/history": () => changes,
      "PUT /api/v1/savings/branch-bank-accounts/NBO01": (body) => {
        const before = own;
        own = (body as { bankAccount: string | null }).bankAccount;
        changes = [{ changeNo: changes.length + 1, branchCode: "NBO01", from: before, to: own, changedBy: "user:fin-1",
          changedAt: "2026-12-13T08:00:00Z" }, ...changes];
        return row();
      },
    });
    renderAt("/cash-orders", session("fin-1", "FINANCE"), fake.api);
    const box = await screen.findByLabelText("Bank account for NBO01");
    expect(screen.queryByRole("button", { name: "Use the institution's" })).toBeNull();
    await userEvent.type(box, "1021-BANK-NBO01");
    await userEvent.click(screen.getByRole("button", { name: "Use this account" }));
    expect(await screen.findByText("Branch NBO01 now uses 1021-BANK-NBO01 for cash orders and closure bank payouts.")).toBeTruthy();
    expect(fake.calls.find((c) => c.method === "PUT")?.body).toEqual({ bankAccount: "1021-BANK-NBO01" });
    expect(await screen.findByText(/NBO01 from the institution's to 1021-BANK-NBO01 by user:fin-1/)).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Use the institution's" }));
    expect(await screen.findByText("Branch NBO01 now uses the institution's bank accounts.")).toBeTruthy();
    expect(fake.calls.filter((c) => c.method === "PUT")[1]?.body).toEqual({ bankAccount: null });
  });

  it("lets a supervisor add a public holiday and close Sundays", async () => {
    let holidays: Record<string, unknown>[] = [];
    let sunday = false;
    const cal = () => ({ businessDate: "2026-11-28", saturdayClosed: false, sundayClosed: sunday,
      nextBusinessDay: sunday ? "2026-11-30" : "2026-11-29", holidays });
    const { api, calls } = fakeApi({
      "GET /api/v1/calendar": cal,
      "POST /api/v1/calendar/holidays": (body) => {
        const h = { holidayId: "h-1", ...(body as object), addedBy: "user:sup-1", addedAt: "2026-11-28T08:00:00Z" };
        holidays = [h];
        return h;
      },
      "PUT /api/v1/calendar/settings": (body) => { sunday = (body as { sundayClosed: boolean }).sundayClosed; return cal(); },
    });
    renderAt("/calendar", session("sup-1", "SUPERVISOR"), api);
    expect(await screen.findByText("No holidays entered.")).toBeTruthy();
    await userEvent.type(screen.getByLabelText("Date"), "2026-12-12");
    await userEvent.type(screen.getByLabelText("Holiday"), "Jamhuri Day");
    await userEvent.click(screen.getByRole("button", { name: "Add holiday" }));
    expect(await screen.findByText("Jamhuri Day on Saturday 2026-12-12 added.")).toBeTruthy();
    expect(calls.find((c) => c.method === "POST")?.body).toEqual({ date: "2026-12-12", name: "Jamhuri Day" });
    await userEvent.click(screen.getByLabelText("Closed on Sundays"));
    expect(await screen.findByText(/next open day after it: Monday 2026-11-30/)).toBeTruthy();
    expect(calls.find((c) => c.method === "PUT")?.body).toEqual({ saturdayClosed: false, sundayClosed: true });
  });

  it("hides approval of a cash transaction from the teller who captured it", async () => {
    const { api } = fakeApi({
      "GET /api/v1/savings/vaults": () => [],
      "GET /api/v1/savings/vault-counts": () => [],
      "GET /api/v1/savings/teller/transactions": () => [{ txnId: "t-1", accountNumber: "2000000014", kind: "WITHDRAWAL",
        amount: "60000.00", currency: "KES", narrative: "Cash withdrawal", status: "PENDING_APPROVAL",
        requestedBy: "user:sup-teller" }],
      ...noTill,
      "GET /api/v1/savings/cash-transfers": () => [],
      "GET /api/v1/savings/till-sessions/open": () => [],
      "GET /api/v1/savings/till-sessions/closing": () => [],
    });
    renderAt("/teller", session("sup-teller", "TELLER", "SUPERVISOR"), api);
    expect(await screen.findByText(/a colleague must decide/i)).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Approve" })).toBeNull();
  });

  it("lets a teller open a till, ask the vault for cash and count out with a difference", async () => {
    let state: "none" | "open" | "closing" = "none";
    const open = { sessionId: "s-1", tillCode: "NBO01-T1", branchCode: "NBO01", currency: "KES", teller: "user:teller-1",
      businessDate: "2026-11-19", status: "OPEN", expectedCash: "50000.00", pendingTransactions: 0, pendingTransfers: 0,
      maxCash: "40000.00", overLimitBy: "10000.00" };
    const { api, calls } = fakeApi({
      "GET /api/v1/savings/vaults": () => [],
      "GET /api/v1/savings/vault-counts": () => [],
      "GET /api/v1/savings/teller/transactions": () => [],
      "GET /api/v1/savings/till-sessions/mine": () => {
        if (state === "none") throw new ApiError({ status: 404, title: "Not Found", detail: "no till open" });
        return state === "open" ? open : { ...open, status: "CLOSING", countedAmount: "49900.00", variance: "-100.00" };
      },
      "GET /api/v1/savings/tills": () => [{ tillCode: "NBO01-T1", branchCode: "NBO01", currency: "KES", active: true },
        { tillCode: "NBO01-T2", branchCode: "NBO01", currency: "KES", active: true, openedBy: "user:other", sessionStatus: "OPEN" }],
      "POST /api/v1/savings/till-sessions": () => { state = "open"; return open; },
      "POST /api/v1/savings/till-sessions/s-1/transfers": (body) => ({ ...(body as object), transferId: "x-1", currency: "KES",
        status: "PENDING", amount: "50000.00" }),
      "POST /api/v1/savings/till-sessions/s-1/close": () => { state = "closing"; return { ...open, status: "CLOSING", variance: "-100.00" }; },
      "GET /api/v1/savings/denominations?currency=KES": () => ["1000", "500", "200", "100", "50"].map((v) => ({ currency: "KES", value: v, kind: "NOTE" }))
        .concat(["20", "10", "5", "1"].map((v) => ({ currency: "KES", value: v, kind: "COIN" }))),
    });
    renderAt("/teller", session("teller-1", "TELLER"), api);
    const till = await screen.findByLabelText("Till");
    await waitFor(() => expect(within(till).getAllByRole("option").map((o) => o.textContent)).toEqual(["Choose a till", "NBO01-T1 (NBO01)"]));
    await userEvent.selectOptions(till, "NBO01-T1");
    await userEvent.click(screen.getByRole("button", { name: "Open till" }));
    expect(await screen.findByText(/Till NBO01-T1 is open/)).toBeTruthy();
    await userEvent.type(await screen.findByLabelText("Transfer amount"), "50000");
    await userEvent.click(screen.getByRole("button", { name: "Request transfer" }));
    expect(await screen.findByText(/waiting for a supervisor/)).toBeTruthy();
    const transfer = calls.find((c) => c.path.endsWith("/transfers"));
    expect(transfer?.body).toMatchObject({ direction: "VAULT_TO_TILL", amount: "50000" });
    expect(screen.getByRole("alert").textContent).toContain("10,000.00 more than its limit of 40,000.00");
    await userEvent.type(await screen.findByLabelText("1,000 notes"), "49");
    await userEvent.type(screen.getByLabelText("500 notes"), "1");
    await userEvent.type(screen.getByLabelText("100 notes"), "4");
    await userEvent.type(screen.getByLabelText("20 coins"), "x");
    expect((screen.getByRole("button", { name: "Count and close till" }) as HTMLButtonElement).disabled).toBe(true);
    await userEvent.clear(screen.getByLabelText("20 coins"));
    expect(screen.getByLabelText("Counted cash total").textContent).toBe("49,900.00");
    await userEvent.click(screen.getByRole("button", { name: "Count and close till" }));
    expect(await screen.findByText(/Count differs by -100.00/)).toBeTruthy();
    expect(calls.find((c) => c.path.endsWith("/close"))?.body).toEqual({ countedAmount: "49900.00", denominations: [
      { denomination: "1000", quantity: 49 }, { denomination: "500", quantity: 1 }, { denomination: "100", quantity: 4 }] });
    // While a supervisor decides, the teller can neither transfer nor count again.
    await waitFor(() => expect(screen.queryByRole("button", { name: "Count and close till" })).toBeNull());
  });

  it("lets a supervisor see every till against its limit and set one", async () => {
    const till = (max?: string) => ({ tillCode: "NBO01-T1", branchCode: "NBO01", currency: "KES", active: true, openedBy: "user:teller-1",
      cashHeld: "55000.00", maxCash: max, overLimitBy: max === "50000.00" ? "5000.00" : undefined, limitSetBy: max ? "user:sup-1" : undefined });
    let limit: string | undefined = "50000.00";
    const { api, calls } = fakeApi({
      "GET /api/v1/savings/vaults": () => [],
      "GET /api/v1/savings/vault-counts": () => [],
      "GET /api/v1/savings/teller/transactions": () => [],
      "GET /api/v1/savings/cash-transfers": () => [],
      "GET /api/v1/savings/till-sessions/open": () => [],
      "GET /api/v1/savings/till-sessions/closing": () => [],
      "GET /api/v1/savings/tills": () => [till(limit)],
      "PUT /api/v1/savings/tills/NBO01-T1/limit": () => { limit = "60000.00"; return till(limit); },
    });
    renderAt("/teller", session("sup-1", "SUPERVISOR"), api);
    expect(await screen.findByText("5,000.00")).toBeTruthy();
    const input = screen.getByLabelText("New limit for NBO01-T1");
    await userEvent.type(input, "0");
    expect((screen.getByRole("button", { name: "Set limit" }) as HTMLButtonElement).disabled).toBe(true);
    await userEvent.clear(input);
    await userEvent.type(input, "60000");
    await userEvent.click(screen.getByRole("button", { name: "Set limit" }));
    expect(await screen.findByText("Limit of NBO01-T1 set to 60,000.00.")).toBeTruthy();
    expect(calls.find((c) => c.method === "PUT")?.body).toEqual({ maxCash: "60000" });

    cleanup();
    const bm = fakeApi({
      "GET /api/v1/savings/vaults": () => [],
      "GET /api/v1/savings/vault-counts": () => [],
      "GET /api/v1/savings/teller/transactions": () => [],
      "GET /api/v1/savings/cash-transfers": () => [],
      "GET /api/v1/savings/till-sessions/open": () => [],
      "GET /api/v1/savings/till-sessions/closing": () => [],
      "GET /api/v1/savings/tills": () => [till()],
    });
    renderAt("/teller", session("bm-1", "BRANCH_MANAGER"), bm.api);
    expect(await screen.findByText("none")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Set limit" })).toBeNull();
  });

  it("lets a teller count a vault note by note and a branch manager confirm the shortage", async () => {
    const notes = () => ["1000", "500", "200", "100", "50"].map((v) => ({ currency: "KES", value: v, kind: "NOTE" }))
      .concat(["20", "10", "5", "1"].map((v) => ({ currency: "KES", value: v, kind: "COIN" })));
    const vault = (pending?: string) => ({ branchCode: "NBO01", currency: "KES", cashHeld: "250000.00", pendingCountId: pending });
    const count = { countId: "vc-1", branchCode: "NBO01", currency: "KES", businessDate: "2026-11-28", countedAmount: "249500.00",
      expectedAmount: "250000.00", variance: "-500.00", status: "PENDING", countedBy: "user:teller-1", countedAt: "2026-11-28T09:00:00Z" };
    let recorded = false;
    const teller = fakeApi({
      "GET /api/v1/savings/vaults": () => [vault(recorded ? "vc-1" : undefined)],
      "GET /api/v1/savings/vault-counts": () => (recorded ? [count] : []),
      "GET /api/v1/savings/denominations?currency=KES": notes,
      "POST /api/v1/savings/vault-counts": () => { recorded = true; return count; },
      "GET /api/v1/savings/teller/transactions": () => [],
      "GET /api/v1/savings/till-sessions/mine": () => null,
      "GET /api/v1/savings/tills": () => [],
    });
    renderAt("/teller", session("teller-1", "TELLER"), teller.api);
    expect(await screen.findByText("never counted")).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Count NBO01 vault" }));
    await userEvent.type(await screen.findByLabelText("Vault 1,000 notes"), "249");
    await userEvent.type(screen.getByLabelText("Vault 500 notes"), "1");
    expect(screen.getByLabelText("Vault Counted cash total").textContent).toBe("249,500.00");
    await userEvent.click(screen.getByRole("button", { name: "Record vault count" }));
    expect(await screen.findByText(/249,500.00 against 250,000.00, 500.00 short. A colleague must confirm it./)).toBeTruthy();
    expect(teller.calls.find((c) => c.path.endsWith("/vault-counts") && c.method === "POST")?.body).toMatchObject({
      branchCode: "NBO01", currency: "KES", denominations: [{ denomination: "1000", quantity: 249 }, { denomination: "500", quantity: 1 }] });
    expect(await screen.findByText("waiting for a branch manager")).toBeTruthy();

    cleanup();
    let decided = false;
    const bm = fakeApi({
      "GET /api/v1/savings/vaults": () => [decided ? { ...vault(), lastConfirmedDate: "2026-11-28", lastConfirmedBy: "user:bm-1", lastVariance: "-500.00" }
        : vault("vc-1")],
      "GET /api/v1/savings/vault-counts": () => [decided ? { ...count, status: "CONFIRMED", decidedBy: "user:bm-1", entryId: "e-1",
        decisionReason: "Shortage reported" } : count],
      "POST /api/v1/savings/vault-counts/vc-1/confirm": () => { decided = true; return { ...count, status: "CONFIRMED", entryId: "e-1" }; },
      "GET /api/v1/savings/teller/transactions": () => [],
      "GET /api/v1/savings/cash-transfers": () => [],
      "GET /api/v1/savings/till-sessions/open": () => [],
      "GET /api/v1/savings/till-sessions/closing": () => [],
      "GET /api/v1/savings/tills": () => [],
    });
    renderAt("/teller", session("bm-1", "BRANCH_MANAGER"), bm.api);
    const confirm = await screen.findByRole("button", { name: "Confirm count" });
    expect((confirm as HTMLButtonElement).disabled).toBe(true);
    await userEvent.type(screen.getByLabelText("Reason for the NBO01 count"), "Shortage reported");
    await userEvent.click(confirm);
    expect(await screen.findByText("Count of the NBO01 vault confirmed; the difference is posted.")).toBeTruthy();
    expect(bm.calls.find((c) => c.path.endsWith("/confirm"))?.body).toEqual({ reason: "Shortage reported" });
    expect(await screen.findByText("difference -500.00")).toBeTruthy();
  });

  it("asks a supervisor for a note before accepting a till difference", async () => {
    const { api, calls } = fakeApi({
      "GET /api/v1/savings/tills": () => [],
      "GET /api/v1/savings/vaults": () => [],
      "GET /api/v1/savings/vault-counts": () => [],
      "GET /api/v1/savings/teller/transactions": () => [],
      "GET /api/v1/savings/cash-transfers": () => [],
      "GET /api/v1/savings/till-sessions/open": () => [],
      "GET /api/v1/savings/till-sessions/closing": () => [{ sessionId: "s-9", tillCode: "NBO01-T2", teller: "user:teller-2",
        currency: "KES", status: "CLOSING", expectedCash: "79900.00", countedAmount: "79850.00", variance: "-50.00" }],
      "POST /api/v1/savings/till-sessions/s-9/approve-variance": () => ({ sessionId: "s-9", status: "CLOSED" }),
    });
    renderAt("/teller", session("sup-1", "SUPERVISOR"), api);
    const accept = await screen.findByRole("button", { name: "Accept difference" });
    expect((accept as HTMLButtonElement).disabled).toBe(true);
    await userEvent.type(screen.getByLabelText("Note for till NBO01-T2"), "Shortage accepted");
    await userEvent.click(accept);
    await waitFor(() => expect(calls.find((c) => c.method === "POST")?.body).toEqual({ reason: "Shortage accepted" }));
  });

  it("lets a supervisor count a till its teller left open and another person accept the count", async () => {
    const notes = () => ["1000", "500", "200", "100", "50"].map((v) => ({ currency: "KES", value: v, kind: "NOTE" }))
      .concat(["20", "10", "5", "1"].map((v) => ({ currency: "KES", value: v, kind: "COIN" })));
    const open = { sessionId: "s-7", tillCode: "NBO01-T3", teller: "user:teller-3", currency: "KES", status: "OPEN",
      businessDate: "2026-11-28", openedAt: "2026-11-28T06:00:00Z", expectedCash: "12000.00", pendingTransactions: 0, pendingTransfers: 0 };
    const counted = { ...open, status: "CLOSING", countedAmount: "12000.00", variance: "0.00", countedBy: "user:sup-1",
      forcedReason: "Teller left without closing" };
    let done = false;
    const sup = fakeApi({
      "GET /api/v1/savings/tills": () => [],
      "GET /api/v1/savings/vaults": () => [],
      "GET /api/v1/savings/vault-counts": () => [],
      "GET /api/v1/savings/teller/transactions": () => [],
      "GET /api/v1/savings/cash-transfers": () => [],
      "GET /api/v1/savings/till-sessions/open": () => (done ? [] : [open]),
      "GET /api/v1/savings/till-sessions/closing": () => (done ? [counted] : []),
      "GET /api/v1/savings/denominations?currency=KES": notes,
      "POST /api/v1/savings/till-sessions/s-7/forced-count": () => { done = true; return counted; },
    });
    renderAt("/teller", session("sup-1", "SUPERVISOR"), sup.api);
    await userEvent.click(await screen.findByRole("button", { name: "Count NBO01-T3 without the teller" }));
    await userEvent.type(await screen.findByLabelText("Till 1,000 notes"), "12");
    const record = screen.getByRole("button", { name: "Record count without the teller" });
    expect((record as HTMLButtonElement).disabled).toBe(true);
    await userEvent.type(screen.getByLabelText("Why the teller is not counting"), "Teller left without closing");
    await userEvent.click(record);
    expect(await screen.findByText(/Till NBO01-T3 counted without user:teller-3: 12,000.00 against 12,000.00, level./)).toBeTruthy();
    expect(sup.calls.find((c) => c.path.endsWith("/forced-count"))?.body).toEqual({
      reason: "Teller left without closing", denominations: [{ denomination: "1000", quantity: 12 }] });
    expect(await screen.findByText("Every till is closed or being reviewed.")).toBeTruthy();
    expect(await screen.findByText(/counted without the teller by user:sup-1/)).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Accept count" })).toBeNull();

    cleanup();
    const bm = fakeApi({
      "GET /api/v1/savings/tills": () => [],
      "GET /api/v1/savings/vaults": () => [],
      "GET /api/v1/savings/vault-counts": () => [],
      "GET /api/v1/savings/teller/transactions": () => [],
      "GET /api/v1/savings/cash-transfers": () => [],
      "GET /api/v1/savings/till-sessions/open": () => [],
      "GET /api/v1/savings/till-sessions/closing": () => [counted],
      "POST /api/v1/savings/till-sessions/s-7/approve-variance": () => ({ ...counted, status: "CLOSED" }),
    });
    renderAt("/teller", session("bm-1", "BRANCH_MANAGER"), bm.api);
    const accept = await screen.findByRole("button", { name: "Accept count" });
    await userEvent.type(screen.getByLabelText("Note for till NBO01-T3"), "Counted with the accountant, agrees");
    await userEvent.click(accept);
    await waitFor(() => expect(bm.calls.find((c) => c.path.endsWith("/approve-variance"))?.body)
      .toEqual({ reason: "Counted with the accountant, agrees" }));
  });

  it("keeps the day open while a till is open and closes it for operations once balanced", async () => {
    let tillOpen = true;
    const { api, calls } = fakeApi({
      "GET /api/v1/end-of-day": () => ({ businessDate: "2026-11-30", activeLoans: 0, interestPostingDay: true,
        lastClosedDate: "2026-11-29", openTills: tillOpen ? [{ tillCode: "NBO01-T1", teller: "user:teller-1", status: "OPEN" }] : [] }),
      "GET /api/v1/end-of-day/alerts": () => [],
      "GET /api/v1/end-of-day/attempts?limit=10": () => [],
      "GET /api/v1/end-of-day/schedule": () => SCHEDULE_OFF,
      "POST /api/v1/end-of-day/run": () => ({ closedDate: "2026-11-30", newBusinessDate: "2026-12-01", loansProcessed: 1,
        loanInterestAccrued: "5.00", penaltiesCharged: "0.00", loansInArrears: 1, loansClosed: 1, creditApplied: "2060.00", reconciliationDifferences: 0,
        accountsAccrued: 2,
        interestAccrued: "8.25", accountsCredited: 2, interestCredited: "21.03", taxWithheld: "3.71" }),
    });
    const view = renderAt("/end-of-day", session("ops-1", "OPERATIONS"), api);
    const close = await screen.findByRole("button", { name: "Close business day 2026-11-30" });
    expect(screen.getByText("NBO01-T1")).toBeTruthy();
    expect((close as HTMLButtonElement).disabled).toBe(true);
    view.unmount();
    tillOpen = false;
    renderAt("/end-of-day", session("ops-1", "OPERATIONS"), api);
    const ready = await screen.findByRole("button", { name: "Close business day 2026-11-30" });
    await waitFor(() => expect((ready as HTMLButtonElement).disabled).toBe(false));
    await userEvent.click(ready);
    expect((await screen.findByRole("status")).textContent).toMatch(/now 2026-12-01.*Loans: 1 processed, interest accrued 5.00.*credited: 21.03 to 2 account\(s\), tax withheld 3.71/);
    expect(calls.filter((c) => c.method === "POST")).toHaveLength(1);
  });

  it("shows the end-of-day state to a branch manager without the close button", async () => {
    const { api } = fakeApi({
      "GET /api/v1/end-of-day": () => ({ businessDate: "2026-11-20", activeLoans: 3, interestPostingDay: false, openTills: [] }),
      "GET /api/v1/end-of-day/alerts": () => [],
      "GET /api/v1/end-of-day/attempts?limit=10": () => [],
      "GET /api/v1/end-of-day/schedule": () => SCHEDULE_OFF,
    });
    renderAt("/end-of-day", session("manager-1", "BRANCH_MANAGER"), api);
    expect(await screen.findByText(/3 active: interest accrual, penalties and arrears/)).toBeTruthy();
    expect(screen.queryByRole("button", { name: /close business day/i })).toBeNull();
  });

  it("shows end-of-day alerts, the attempts and an interrupted run that operations can resume", async () => {
    const { api, calls } = fakeApi({
      "GET /api/v1/end-of-day": () => ({ businessDate: "2026-12-02", activeLoans: 0, interestPostingDay: false, openTills: [],
        runStatus: "RUNNING", runInProgress: false }),
      "GET /api/v1/end-of-day/alerts": () => [
        { code: "EOD_INTERRUPTED", severity: "CRITICAL", message: "End of day for 2026-12-02 stopped part-way because the process running it ended." },
        { code: "EOD_LATE", severity: "WARNING", message: "2026-12-02 was due to close at 2 Dec 2026 21:00 (Africa/Nairobi) and is still open." }],
      "GET /api/v1/end-of-day/attempts?limit=10": () => [
        { attemptId: 7, businessDate: "2026-12-02", trigger: "SCHEDULED", actor: "system:eod-scheduler", startedAt: "2026-12-02T18:00:00Z", outcome: "RUNNING" },
        { attemptId: 6, businessDate: "2026-12-01", trigger: "MANUAL", actor: "user:ops-1", startedAt: "2026-12-01T20:50:00Z",
          finishedAt: "2026-12-01T20:51:00Z", outcome: "COMPLETED" },
        { attemptId: 5, businessDate: "2026-12-01", trigger: "SCHEDULED", actor: "system:eod-scheduler", startedAt: "2026-12-01T18:30:00Z",
          finishedAt: "2026-12-01T18:31:00Z", outcome: "FAILED", reason: "SCHED_TEST_INJECTED: reconciliation store unavailable" }],
      "GET /api/v1/end-of-day/schedule": () => SCHEDULE_ON,
      "POST /api/v1/end-of-day/run": () => ({ closedDate: "2026-12-02", newBusinessDate: "2026-12-03", loansProcessed: 0,
        loanInterestAccrued: "0.00", penaltiesCharged: "0.00", loansInArrears: 0, loansClosed: 0, creditApplied: "0.00",
        reconciliationDifferences: 0, accountsAccrued: 0, interestAccrued: "0.00", accountsCredited: 0, interestCredited: "0.00", taxWithheld: "0.00" }),
    });
    renderAt("/end-of-day", session("ops-1", "OPERATIONS"), api);
    const alerts = await screen.findAllByRole("alert");
    expect(alerts.map((a) => a.textContent)).toEqual([
      expect.stringMatching(/^Needs action now: End of day for 2026-12-02 stopped part-way/),
      expect.stringMatching(/^Attention: 2026-12-02 was due to close/)]);
    expect(await screen.findByText(/reconciliation store unavailable/)).toBeTruthy();
    expect(screen.getByText(/yes, daily at 21:00 \(Africa\/Nairobi\)/)).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Change schedule" })).toBeNull();
    const resume = await screen.findByRole("button", { name: "Resume closing business day 2026-12-02" });
    expect((resume as HTMLButtonElement).disabled).toBe(false);
    await userEvent.click(resume);
    await waitFor(() => expect(calls.filter((c) => c.method === "POST")).toHaveLength(1));
  });

  it("lets a supervisor switch on the end-of-day schedule", async () => {
    let current: Record<string, unknown> = SCHEDULE_OFF;
    const { api, calls } = fakeApi({
      "GET /api/v1/end-of-day": () => ({ businessDate: "2026-11-28", activeLoans: 0, interestPostingDay: false, openTills: [] }),
      "GET /api/v1/end-of-day/alerts": () => [],
      "GET /api/v1/end-of-day/attempts?limit=10": () => [],
      "GET /api/v1/end-of-day/schedule": () => current,
      "PUT /api/v1/end-of-day/schedule": (body) => {
        current = { ...SCHEDULE_ON, ...(body as object), updatedBy: "user:sup-1", updatedAt: "2026-11-28T09:00:00Z" };
        return current;
      },
    });
    renderAt("/end-of-day", session("sup-1", "SUPERVISOR"), api);
    expect(await screen.findByText(/no - a person closes each day/)).toBeTruthy();
    expect(screen.queryByRole("button", { name: /close business day/i })).toBeNull();
    await userEvent.click(screen.getByRole("button", { name: "Change schedule" }));
    await userEvent.click(screen.getByLabelText("Close the day automatically"));
    const time = screen.getByLabelText("Time of day (24h, tenant time zone)");
    await userEvent.clear(time);
    await userEvent.type(time, "22:30");
    await userEvent.click(screen.getByRole("button", { name: "Save schedule" }));
    await waitFor(() => expect(calls.find((c) => c.method === "PUT")?.body).toEqual({ enabled: true, runAt: "22:30",
      overrunMinutes: 60, maxAttempts: 3, retryMinutes: 15, maxCatchUpDays: 3 }));
    expect(await screen.findByText(/yes, daily at 22:30/)).toBeTruthy();
    expect(screen.getByRole("status").textContent).toBe("Schedule saved.");
  });

  it("shows the prudential returns with each requirement met or not, and the loans behind a class", async () => {
    const line = (l: string, label: string, amount: string, accounts: { accountCode: string; name: string; amount: string }[] = []) =>
      ({ line: l, label, amount, accounts });
    const { api } = fakeApi({
      "GET /api/v1/regulatory/prudential": () => ({
        asOf: "2026-11-28", currency: "KES", periodClosed: false,
        settings: { regulationDefaults: false, includeCurrentYearSurplus: false },
        capital: {
          lines: [line("SHARE_CAPITAL", "Fully paid-up members' shares", "1500000.00", [{ accountCode: "3000-MEMBER-SHARES", name: "Shares", amount: "1500000.00" }])],
          coreCapital: "1900000.00", institutionalCapital: "400000.00", totalAssets: "2620855.00", totalDeposits: "365855.00",
          checks: [
            { code: "CORE_CAPITAL_MINIMUM", label: "Core capital of at least 10000000.00 (Reg 9(a))", numerator: "1900000.00", minimum: "10000000.00", met: false },
            { code: "CORE_TO_DEPOSITS", label: "Core capital to total deposits (Reg 9(d))", numerator: "1900000.00", denominator: "365855.00",
              valuePct: "519.33", minimum: "8.00", met: true }] },
        liquidity: { lines: [], liquidAssets: "2365855.00", depositsAndShortTermLiabilities: "365855.00",
          checks: [{ code: "LIQUIDITY", label: "Liquid assets to savings deposits and short-term liabilities (Reg 13)", numerator: "2365855.00",
            denominator: "365855.00", valuePct: "646.66", minimum: "15.00", met: true }] },
        classification: {
          rows: [
            { loanClass: "PERFORMING", daysPastDue: "0", loans: 6, outstandingPrincipal: "72000.00", allowancePct: "1.00", requiredAllowance: "720.00" },
            { loanClass: "WATCH", daysPastDue: "1-30", loans: 0, outstandingPrincipal: "0.00", allowancePct: "5.00", requiredAllowance: "0.00" },
            { loanClass: "SUBSTANDARD", daysPastDue: "31-180", loans: 4, outstandingPrincipal: "48000.00", allowancePct: "25.00", requiredAllowance: "12000.00" }],
          totalLoans: 10, grossLoans: "120000.00", requiredAllowance: "12720.00",
          allowanceHeld: line("LOAN_LOSS_ALLOWANCE", "Allowance held", "5000.00"), allowanceShortfall: "7720.00",
          nonPerformingLoans: "48000.00", nonPerformingRatioPct: "40.00", interestInSuspense: "0.00", interestAccruedOnNonPerforming: "1080.00",
          ledgerLoanPrincipal: "120000.00", unexplainedPrincipalDifference: "0.00" },
        unmappedBalanceSheetAccounts: [{ accountCode: "1200-LOANS-PRINCIPAL", name: "Loans", amount: "120000.00" }],
        notes: ["The accounting period containing 2026-11-28 is still open: figures can change until finance closes it.",
          "Interest of 1080.00 accrued on non-performing loans is still in income and receivables; Reg 42 requires it to be suspended. Interest suspension is not built yet."],
      }),
      "GET /api/v1/regulatory/prudential/loans?asOf=2026-11-28&loanClass=SUBSTANDARD": () => [
        { loanNumber: "LN-P0000003", branchCode: "NBO01", daysPastDue: 58, loanClass: "SUBSTANDARD", outstandingPrincipal: "12000.00", requiredAllowance: "3000.00" }],
    });
    renderAt("/regulatory", session("sup-1", "SUPERVISOR"), api);
    expect(await screen.findByText(/Provisional: the period is still open/)).toBeTruthy();
    expect(screen.getByText(/Reg 42 requires it to be suspended/)).toBeTruthy();
    const capital = screen.getByRole("heading", { name: "Capital adequacy (Regulation 9)" }).closest("section")!;
    const rows = within(capital).getAllByRole("row").map((r) => r.textContent);
    expect(rows).toContain("Core capital of at least 10000000.00 (Reg 9(a))1,900,000.0010,000,000.00Not met");
    expect(rows).toContain("Core capital to total deposits (Reg 9(d))1,900,000.00 / 365,855.00519.33%8.00%Met");
    expect(screen.getByText("7,720.00")).toBeTruthy();
    expect(screen.getByText("Interest on non-performing loans still in income").nextSibling?.textContent).toBe("1,080.00");
    expect(screen.queryByRole("link", { name: "Settings and account mapping" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Watch" })).toBeNull(); // no loans to list
    await userEvent.click(screen.getByRole("button", { name: "Substandard" }));
    expect(await screen.findByRole("link", { name: "LN-P0000003" })).toBeTruthy();
    expect(screen.getByText("3,000.00")).toBeTruthy();
  });

  it("lets finance switch on interest suspension, offering only unused asset accounts", async () => {
    let current: Record<string, unknown> = { minCoreCapital: "10000000.00", minCoreToAssetsPct: "10.00", minInstitutionalToAssetsPct: "8.00",
      minCoreToDepositsPct: "8.00", minLiquidityPct: "15.00", watchMaxDpd: 30, substandardMaxDpd: 180, doubtfulMaxDpd: 360,
      provisionPerformingPct: "1.00", provisionWatchPct: "5.00", provisionSubstandardPct: "25.00", provisionDoubtfulPct: "50.00",
      provisionLossPct: "100.00", includeCurrentYearSurplus: true, interestSuspensionEnabled: false, regulationDefaults: false,
      updatedBy: "user:fin-1" };
    const { api, calls } = fakeApi({
      "GET /api/v1/regulatory/settings": () => current,
      "GET /api/v1/regulatory/settings/history": () => [],
      "GET /api/v1/regulatory/mapping": () => ({ lines: [{ line: "CASH", accountClass: "ASSET", description: "Notes and coins" }],
        accounts: [{ accountCode: "1000-VAULT", name: "Vault", accountClass: "ASSET", line: "CASH" },
          { accountCode: "1650-SUSPENSE", name: "Interest in suspense", accountClass: "ASSET" },
          { accountCode: "3000-SHARES", name: "Shares", accountClass: "EQUITY" }] }),
      "PUT /api/v1/regulatory/settings": (body) => {
        current = { ...current, ...(body as object) };
        return current;
      },
    });
    renderAt("/regulatory/setup", session("fin-1", "FINANCE"), api);
    await userEvent.click(await screen.findByRole("button", { name: "Change settings" }));
    await userEvent.click(screen.getByLabelText("Suspend interest on non-performing loans (Reg 42)"));
    const account = screen.getByLabelText(/Interest in suspense account/);
    expect(within(account).getAllByRole("option").map((o) => o.textContent)).toEqual(["(none)", "1650-SUSPENSE Interest in suspense"]);
    await userEvent.selectOptions(account, "1650-SUSPENSE");
    await userEvent.click(screen.getByRole("button", { name: "Save settings" }));
    await waitFor(() => expect(calls.find((c) => c.method === "PUT")?.body).toMatchObject({
      interestSuspensionEnabled: true, interestSuspenseAccount: "1650-SUSPENSE", watchMaxDpd: 30 }));
    expect(await screen.findByText("yes, into 1650-SUSPENSE")).toBeTruthy();
  });

  it("lets finance change a Reg 48 investment limit and shows the change kept in the history", async () => {
    let current: Record<string, unknown> = { minCoreCapital: "10000000.00", minCoreToAssetsPct: "10.00", minInstitutionalToAssetsPct: "8.00",
      minCoreToDepositsPct: "8.00", minLiquidityPct: "15.00", watchMaxDpd: 30, substandardMaxDpd: 180, doubtfulMaxDpd: 360,
      provisionPerformingPct: "1.00", provisionWatchPct: "5.00", provisionSubstandardPct: "25.00", provisionDoubtfulPct: "50.00",
      provisionLossPct: "100.00", includeCurrentYearSurplus: true, interestSuspensionEnabled: false, regulationDefaults: false,
      updatedBy: "user:fin-1", maxLandBuildingsPct: "5.00", maxNonEarningPct: "10.00", maxInvestmentsCorePct: "40.00",
      maxInvestmentsDepositPct: "5.00" };
    let changes: unknown[] = [];
    const { api, calls } = fakeApi({
      "GET /api/v1/regulatory/settings": () => current,
      "GET /api/v1/regulatory/settings/history": () => changes,
      "GET /api/v1/regulatory/mapping": () => ({ lines: [], accounts: [] }),
      "PUT /api/v1/regulatory/settings": (body) => {
        current = { ...current, ...(body as object), maxInvestmentsDepositPct: "20.00" };
        changes = [{ changeNo: 2, changedAt: "2026-12-13T07:00:00Z", changedBy: "user:fin-1",
          changes: [{ setting: "max_investments_deposit_pct", from: "5.00", to: "20.00" }] }];
        return current;
      },
    });
    renderAt("/regulatory/setup", session("fin-1", "FINANCE"), api);
    expect(await screen.findByText("No changes yet: the regulation defaults apply.")).toBeTruthy();
    expect(screen.getByText("Financial investments to total deposits, maximum % (Reg 48(4))")).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Change settings" }));
    const limit = screen.getByLabelText("Financial investments to total deposits, maximum % (Reg 48(4))");
    await userEvent.clear(limit);
    await userEvent.type(limit, "20");
    await userEvent.click(screen.getByRole("button", { name: "Save settings" }));
    await waitFor(() => expect(calls.find((c) => c.method === "PUT")?.body).toMatchObject({
      maxInvestmentsDepositPct: "20", maxLandBuildingsPct: "5.00", maxInvestmentsCorePct: "40.00" }));
    expect(await screen.findByText("Investments to deposits limit %: 5.00 to 20.00")).toBeTruthy();
  });

  it("lets finance map ledger accounts to return lines, offering only lines of the account's class", async () => {
    const { api, calls } = fakeApi({
      "GET /api/v1/regulatory/settings": () => ({ minCoreCapital: "10000000.00", minCoreToAssetsPct: "10.00", minInstitutionalToAssetsPct: "8.00",
        minCoreToDepositsPct: "8.00", minLiquidityPct: "15.00", watchMaxDpd: 30, substandardMaxDpd: 180, doubtfulMaxDpd: 360,
        provisionPerformingPct: "1.00", provisionWatchPct: "5.00", provisionSubstandardPct: "25.00", provisionDoubtfulPct: "50.00",
        provisionLossPct: "100.00", includeCurrentYearSurplus: true, regulationDefaults: true }),
      "GET /api/v1/regulatory/settings/history": () => [],
      "GET /api/v1/regulatory/mapping": () => ({
        lines: [{ line: "SHARE_CAPITAL", accountClass: "EQUITY", description: "Members' shares" },
          { line: "CASH", accountClass: "ASSET", description: "Notes and coins" },
          { line: "BANK_BALANCES", accountClass: "ASSET", description: "Bank balances" }],
        accounts: [{ accountCode: "1000-VAULT", name: "Vault", accountClass: "ASSET", line: "BANK_BALANCES" },
          { accountCode: "3000-SHARES", name: "Shares", accountClass: "EQUITY" }] }),
      "PUT /api/v1/regulatory/mapping": () => ({ lines: [], accounts: [] }),
    });
    renderAt("/regulatory/setup", session("fin-1", "FINANCE"), api);
    expect(await screen.findByText(/defaults from the Deposit-taking Sacco Business Regulations, 2010/)).toBeTruthy();
    const vault = await screen.findByLabelText("Return line for 1000-VAULT");
    expect(within(vault).getAllByRole("option").map((o) => o.textContent)).toEqual(["(not used)", "Notes and coins", "Bank balances"]);
    await userEvent.selectOptions(vault, "CASH");
    await userEvent.selectOptions(screen.getByLabelText("Return line for 3000-SHARES"), "SHARE_CAPITAL");
    await userEvent.click(screen.getByRole("button", { name: "Save mapping (2 change(s))" }));
    await waitFor(() => expect(calls.find((c) => c.method === "PUT")?.body).toEqual({ changes: [
      { accountCode: "1000-VAULT", line: "CASH" }, { accountCode: "3000-SHARES", line: "SHARE_CAPITAL" }] }));
    expect(await screen.findByText("Account mapping saved.")).toBeTruthy();
  });

  it("quotes an early settlement and settles the loan once the member has paid enough", async () => {
    let settled = false;
    const { api, calls } = fakeApi({
      "GET /api/v1/lending/loans/LN26-0000007/guarantees": () => noGuarantees("LN26-0000007"),
      "GET /api/v1/lending/loans/LN26-0000007/schedule": () => ({ loanNumber: "LN26-0000007", status: settled ? "CLOSED" : "ACTIVE",
        installments: [{ number: 1, dueDate: "2026-12-01", principal: "1000.00", interest: "360.00", total: "1360.00", closingBalance: "11000.00" }] }),
      "GET /api/v1/lending/loans/LN26-0000007/settlement": () => settled
        ? { loanNumber: "LN26-0000007", status: "CLOSED", currency: "KES", creditHeld: "500.00", canSettle: false,
          settlement: { businessDate: "2026-11-29", payoff: "12324.00", interestWaived: "2016.00", creditLeft: "500.00", settledBy: "user:ops-1" } }
        : { loanNumber: "LN26-0000007", status: "ACTIVE", businessDate: "2026-11-29", currency: "KES", principal: "12000.00", interest: "324.00",
          penalty: "0.00", payoff: "12324.00", interestWaived: "2016.00", creditHeld: "12824.00", stillToPay: "0.00", canSettle: true },
      "GET /api/v1/lending/credit-refunds?loanNumber=LN26-0000007": () => [],
      "POST /api/v1/lending/loans/LN26-0000007/settlement": () => {
        settled = true;
        return { payoff: "12324.00", interestWaived: "2016.00", creditLeft: "500.00" };
      },
    });
    renderAt("/loans/LN26-0000007", session("ops-1", "OPERATIONS"), api);
    expect(await screen.findByRole("heading", { name: "Early settlement" })).toBeTruthy();
    expect(screen.getByText("Payoff on 2026-11-29").nextSibling?.textContent).toContain("12,324.00");
    await userEvent.click(screen.getByRole("button", { name: "Settle loan now" }));
    expect(await screen.findByText("Loan settled: 12324.00 paid off; 2016.00 of scheduled interest not charged; 500.00 of credit left.")).toBeTruthy();
    expect(calls.find((c) => c.method === "POST")?.body).toMatchObject({ idempotencyKey: expect.any(String) });
    expect(await screen.findByRole("heading", { name: "Credit on this loan" })).toBeTruthy();
    await userEvent.type(screen.getByLabelText("Member's savings account"), "SA26-0000001");
    await userEvent.type(screen.getByLabelText("Amount"), "500.00");
    await userEvent.type(screen.getByLabelText("Reason"), "Member settled early and asked for the balance");
    expect(screen.getByRole("button", { name: "Request refund to savings" })).toBeTruthy();
  });

  it("lets a branch manager bank vault cash, operations approve it, and a different person confirm it arrived", async () => {
    const settingsSet = { cashInTransitAccount: "1190-CASH-IN-TRANSIT", bankAccount: "1050-BANK", configured: true, inTransit: "0.00" };
    const order = { orderId: "o-1", branchCode: "NBO01", currency: "KES", direction: "TO_BANK", amount: "10000.00",
      reason: "Vault above its insured limit", status: "REQUESTED", requestedBy: "user:bm-1", requestedAt: "2026-11-29T08:00:00Z",
      vaultCash: "80000.00" };
    const bm = fakeApi({
      "GET /api/v1/savings/cash-order-settings": () => settingsSet,
      "GET /api/v1/savings/branch-bank-accounts": () => [],
      "GET /api/v1/savings/branch-bank-accounts/history": () => [],
      "GET /api/v1/savings/cash-orders": () => [],
      "POST /api/v1/savings/cash-orders": () => order,
    });
    renderAt("/cash-orders", session("bm-1", "BRANCH_MANAGER"), bm.api);
    await userEvent.type(await screen.findByLabelText("Branch"), "NBO01");
    await userEvent.type(screen.getByLabelText("Amount"), "10000");
    await userEvent.type(screen.getByLabelText("Reason"), "Vault above its insured limit");
    await userEvent.click(screen.getByRole("button", { name: "Ask for cash order" }));
    expect((await screen.findByRole("status")).textContent).toContain("operations or a supervisor must approve it");
    expect(bm.calls.find((c) => c.method === "POST")?.body).toEqual({ idempotencyKey: expect.any(String), branchCode: "NBO01",
      direction: "TO_BANK", amount: "10000", reason: "Vault above its insured limit" });

    cleanup();
    const ops = fakeApi({
      "GET /api/v1/savings/cash-order-settings": () => settingsSet,
      "GET /api/v1/savings/branch-bank-accounts": () => [],
      "GET /api/v1/savings/branch-bank-accounts/history": () => [],
      "GET /api/v1/savings/cash-orders": () => [order, { ...order, orderId: "o-2", direction: "FROM_BANK", status: "DISPATCHED",
        dispatchedBy: "user:ops-1", dispatchDate: "2026-11-29", dispatchReference: "WDL-777" }],
      "POST /api/v1/savings/cash-orders/o-1/approve": () => ({ ...order, status: "APPROVED", decidedBy: "user:ops-1" }),
    });
    renderAt("/cash-orders", session("ops-1", "OPERATIONS"), ops.api);
    await userEvent.click(await screen.findByRole("button", { name: "Approve order" }));
    expect((await screen.findByRole("status")).textContent).toContain("it can now be dispatched");
    expect(screen.getByText("You dispatched it; someone else confirms it arrived.")).toBeTruthy();

    cleanup();
    const fin = fakeApi({
      "GET /api/v1/savings/cash-order-settings": () => ({ configured: false, inTransit: "0.00" }),
      "GET /api/v1/savings/branch-bank-accounts": () => [],
      "GET /api/v1/savings/branch-bank-accounts/history": () => [],
      "GET /api/v1/savings/cash-orders": () => [],
      "PUT /api/v1/savings/cash-order-settings": () => settingsSet,
    });
    renderAt("/cash-orders", session("fin-1", "FINANCE"), fin.api);
    await userEvent.type(await screen.findByLabelText("Cash-in-transit account"), "1190-CASH-IN-TRANSIT");
    await userEvent.type(screen.getByLabelText("Bank account"), "1050-BANK");
    await userEvent.click(screen.getByRole("button", { name: "Save accounts" }));
    expect((await screen.findByRole("status")).textContent).toContain("Cash order accounts saved.");
    expect(fin.calls.find((c) => c.method === "PUT")?.body).toEqual({ cashInTransitAccount: "1190-CASH-IN-TRANSIT", bankAccount: "1050-BANK",
      maxTransitDays: 2 });
    expect(screen.queryByRole("button", { name: "Ask for cash order" })).toBeNull();
  });

  it("flags cash in transit too long and records a shortage counted on arrival", async () => {
    const inTransit = { orderId: "o-9", branchCode: "NBO01", currency: "KES", direction: "TO_BANK", amount: "2000.00",
      reason: "Vault above its insured limit", status: "DISPATCHED", requestedBy: "user:bm-1", requestedAt: "2026-11-27T08:00:00Z",
      dispatchedBy: "user:bm-1", dispatchDate: "2026-11-27", dispatchReference: "SEAL-0002", vaultCash: "80000.00", overdue: true,
      daysInTransit: 2 };
    const { api, calls } = fakeApi({
      "GET /api/v1/savings/cash-order-settings": () => ({ cashInTransitAccount: "1190-CASH-IN-TRANSIT", bankAccount: "1050-BANK",
        configured: true, inTransit: "2000.00", maxTransitDays: 1, overdue: 1 }),
      "GET /api/v1/savings/branch-bank-accounts": () => [],
      "GET /api/v1/savings/branch-bank-accounts/history": () => [],
      "GET /api/v1/savings/cash-orders": () => [inTransit],
      "POST /api/v1/savings/cash-orders/o-9/receive": () => ({ ...inTransit, status: "RECEIVED", receivedBy: "user:fin-1",
        receiveReference: "SLIP-5678", receivedAmount: "1950.00", differenceReason: "Bank counted one KES 50 note short" }),
    });
    renderAt("/cash-orders", session("fin-1", "FINANCE"), api);
    expect(await screen.findByText(/1 cash order\(s\) in transit longer than allowed/)).toBeTruthy();
    expect(screen.getByText("overdue: 2 days in transit")).toBeTruthy();
    await userEvent.type(screen.getByLabelText("Reference for NBO01 TO_BANK"), "SLIP-5678");
    await userEvent.clear(screen.getByLabelText("Amount counted for NBO01 TO_BANK"));
    await userEvent.type(screen.getByLabelText("Amount counted for NBO01 TO_BANK"), "1950");
    const confirm = screen.getByRole("button", { name: "Confirm received" }) as HTMLButtonElement;
    expect(confirm.disabled).toBe(true);
    await userEvent.type(screen.getByLabelText("Reason for the difference for NBO01 TO_BANK"), "Bank counted one KES 50 note short");
    await userEvent.click(confirm);
    expect((await screen.findByRole("status")).textContent).toContain("1950.00 of 2000.00 received");
    expect(calls.find((c) => c.method === "POST")?.body).toEqual({ reference: "SLIP-5678", receivedAmount: "1950",
      differenceReason: "Bank counted one KES 50 note short" });
  });

  it("lets operations ask for an M-Pesa refund of loan credit, and finance record its payment", async () => {
    const closed = { loanNumber: "LN26-0000008", status: "CLOSED", currency: "KES", creditHeld: "600.00", canSettle: false };
    const mpesa = { refundId: "r-9", loanNumber: "LN26-0000008", amount: "600.00", currency: "KES", method: "MPESA",
      msisdnMasked: "2547*****001", reason: "Member settled early and asked for the balance", status: "REQUESTED",
      requestedBy: "user:ops-1", requestedAt: "2026-11-29T09:00:00Z", awaitingPayment: false };
    const ops = fakeApi({
      "GET /api/v1/lending/loans/LN26-0000008/guarantees": () => noGuarantees("LN26-0000008"),
      "GET /api/v1/lending/loans/LN26-0000008/schedule": () => ({ loanNumber: "LN26-0000008", status: "CLOSED", installments: [] }),
      "GET /api/v1/lending/loans/LN26-0000008/settlement": () => closed,
      "GET /api/v1/lending/credit-refunds?loanNumber=LN26-0000008": () => [],
      "POST /api/v1/lending/loans/LN26-0000008/credit-refunds": () => mpesa,
    });
    renderAt("/loans/LN26-0000008", session("ops-1", "OPERATIONS"), ops.api);
    await userEvent.selectOptions(await screen.findByLabelText("Pay it"), "MPESA");
    expect(screen.queryByLabelText("Member's savings account")).toBeNull();
    await userEvent.type(screen.getByLabelText("Amount"), "600.00");
    await userEvent.type(screen.getByLabelText("Reason"), "Member settled early and asked for the balance");
    await userEvent.click(screen.getByRole("button", { name: "Request M-Pesa refund" }));
    expect((await screen.findByRole("status")).textContent).toContain("M-Pesa to 2547*****001");
    expect(ops.calls.find((c) => c.method === "POST")?.body).toEqual({ idempotencyKey: expect.any(String), method: "MPESA",
      amount: "600.00", reason: "Member settled early and asked for the balance" });

    cleanup();
    const approved = { ...mpesa, status: "APPROVED", decidedBy: "user:sup-1", awaitingPayment: true };
    const fin = fakeApi({
      "GET /api/v1/lending/credit-refunds?status=REQUESTED": () => [],
      "GET /api/v1/lending/credit-refunds?status=APPROVED": () => [approved],
      "GET /api/v1/lending/credit-refunds?status=PAID": () => [],
      "POST /api/v1/lending/credit-refunds/r-9/payment": () => ({ ...approved, status: "PAID", awaitingPayment: false,
        mpesaReceipt: "SKL1A2B3C4", shortCode: "600888", paidBy: "user:fin-1", paidOn: "2026-11-29" }),
    });
    renderAt("/credit-refunds", session("fin-1", "FINANCE"), fin.api);
    expect(await screen.findByText("awaiting M-Pesa payment")).toBeTruthy();
    const record = screen.getByRole("button", { name: "Record payment" }) as HTMLButtonElement;
    await userEvent.type(screen.getByLabelText("M-Pesa receipt for LN26-0000008"), "skl1a2b3c4");
    expect(record.disabled).toBe(true);
    await userEvent.type(screen.getByLabelText("B2C short code for LN26-0000008"), "600888");
    await userEvent.click(record);
    expect((await screen.findByRole("status")).textContent).toContain("receipt SKL1A2B3C4");
    expect(fin.calls.find((c) => c.method === "POST")?.body).toEqual({ mpesaReceipt: "SKL1A2B3C4", shortCode: "600888" });
    expect((screen.getByRole("button", { name: "Cancel refund" }) as HTMLButtonElement).disabled).toBe(true);
  });

  it("shows the settlement quote without a settle button to a loan officer", async () => {
    const { api } = fakeApi({
      "GET /api/v1/lending/loans/LN26-0000008/guarantees": () => noGuarantees("LN26-0000008"),
      "GET /api/v1/lending/loans/LN26-0000008/schedule": () => ({ loanNumber: "LN26-0000008", status: "ACTIVE", installments: [] }),
      "GET /api/v1/lending/loans/LN26-0000008/settlement": () => ({ loanNumber: "LN26-0000008", status: "ACTIVE", businessDate: "2026-11-29",
        currency: "KES", principal: "12000.00", interest: "324.00", penalty: "0.00", payoff: "12324.00", interestWaived: "2016.00",
        creditHeld: "0.00", stillToPay: "12324.00", canSettle: false }),
    });
    renderAt("/loans/LN26-0000008", session("officer-1", "LOAN_OFFICER"), api);
    expect(await screen.findByText(/pays the amount still to pay to the loan number/)).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Settle loan now" })).toBeNull();
  });

  it("lets a loan officer preview and request a restructure", async () => {
    const preview = { loanNumber: "LN26-0000009", kind: "RESTRUCTURE", businessDate: "2026-11-28", outstandingPrincipal: "12000.00",
      stillDueNow: "690.00", credit: "0.00", instalments: 13, instalmentAmount: "1205.55", firstDue: "2026-12-01",
      interestBefore: "2340.00", interestAfter: "2766.60", firstChanged: 3, current: [],
      proposed: [{ no: 3, dueDate: "2026-12-01", principal: "0.00", interest: "300.00", total: "300.00" },
        { no: 4, dueDate: "2027-01-01", principal: "845.55", interest: "360.00", total: "1205.55" }] };
    const { api, calls } = fakeApi({
      "GET /api/v1/lending/loans/LN26-0000009/guarantees": () => noGuarantees("LN26-0000009"),
      "GET /api/v1/lending/loans/LN26-0000009/schedule": () => ({ loanNumber: "LN26-0000009", status: "ACTIVE", scheduleVersion: 1,
        restructured: false, installments: [] }),
      "GET /api/v1/lending/loans/LN26-0000009/settlement": () => ({ loanNumber: "LN26-0000009", status: "ACTIVE", canSettle: false,
        businessDate: "2026-11-28", currency: "KES", principal: "12000.00", interest: "0.00", penalty: "0.00", payoff: "12000.00",
        interestWaived: "0.00", creditHeld: "0.00", stillToPay: "12000.00" }),
      "GET /api/v1/lending/loans/LN26-0000009/reschedules": () => [],
      "POST /api/v1/lending/loans/LN26-0000009/reschedules/preview": () => preview,
      "POST /api/v1/lending/loans/LN26-0000009/reschedules": () => ({ rescheduleId: "rs-1", loanNumber: "LN26-0000009", kind: "RESTRUCTURE",
        status: "REQUESTED", businessDate: "2026-11-28", instalments: 12, graceMonths: 1, requestedBy: "user:officer-1" }),
    });
    renderAt("/loans/LN26-0000009", session("officer-1", "LOAN_OFFICER"), api);
    expect(await screen.findByRole("heading", { name: "Restructure or prepay" })).toBeTruthy();
    await userEvent.clear(screen.getByLabelText("Instalments"));
    await userEvent.type(screen.getByLabelText("Instalments"), "12");
    await userEvent.clear(screen.getByLabelText("Interest-only months first"));
    await userEvent.type(screen.getByLabelText("Interest-only months first"), "1");
    await userEvent.click(screen.getByRole("button", { name: "Preview new schedule" }));
    expect(await screen.findByText("Still due now (overdue interest and penalties)")).toBeTruthy();
    expect(screen.getByText("690.00", { exact: false })).toBeTruthy();
    expect(calls.find((c) => c.path.endsWith("/preview"))?.body).toEqual({ kind: "RESTRUCTURE", instalments: 12, graceMonths: 1 });
    const ask = screen.getByRole("button", { name: "Request restructure" });
    expect((ask as HTMLButtonElement).disabled).toBe(true);
    await userEvent.type(screen.getByLabelText(/Why, and what the member agreed/), "Member's income fell; plan agreed");
    await userEvent.click(ask);
    expect(await screen.findByText(/must approve it today/)).toBeTruthy();
    expect(calls.find((c) => c.method === "POST" && c.path.endsWith("/reschedules"))?.body).toMatchObject({
      kind: "RESTRUCTURE", instalments: 12, graceMonths: 1, reason: "Member's income fell; plan agreed", idempotencyKey: expect.any(String) });
  });

  it("lets an officer capitalise arrears in a restructure, and finance set the restructure fee", async () => {
    const preview = { loanNumber: "LN26-0000011", kind: "RESTRUCTURE", businessDate: "2026-11-29", outstandingPrincipal: "12000.00",
      stillDueNow: "0.00", credit: "0.00", instalments: 12, instalmentAmount: "1350.10", firstDue: "2026-12-01",
      interestBefore: "2340.00", interestAfter: "2900.00", firstChanged: 3, current: [], proposed: [], capitaliseArrears: true,
      capitalisedInterest: "690.00", capitalisedPenalty: "400.00", fee: "380.00", newPrincipal: "13470.00" };
    const { api, calls } = fakeApi({
      "GET /api/v1/lending/loans/LN26-0000011/guarantees": () => noGuarantees("LN26-0000011"),
      "GET /api/v1/lending/loans/LN26-0000011/schedule": () => ({ loanNumber: "LN26-0000011", status: "ACTIVE", scheduleVersion: 1,
        restructured: false, installments: [] }),
      "GET /api/v1/lending/loans/LN26-0000011/settlement": () => ({ loanNumber: "LN26-0000011", status: "ACTIVE", canSettle: false,
        businessDate: "2026-11-29", currency: "KES", principal: "12000.00", interest: "690.00", penalty: "400.00", payoff: "13090.00",
        interestWaived: "0.00", creditHeld: "0.00", stillToPay: "13090.00" }),
      "GET /api/v1/lending/loans/LN26-0000011/reschedules": () => [],
      "GET /api/v1/lending/restructure-settings": () => ({ capitaliseAllowed: true, feeFlat: "200.00", feePercent: "1.5", feeMax: "1000.00",
        updatedBy: "user:fin-1", defaults: false }),
      "POST /api/v1/lending/loans/LN26-0000011/reschedules/preview": () => preview,
    });
    renderAt("/loans/LN26-0000011", session("officer-1", "LOAN_OFFICER"), api);
    await userEvent.click(await screen.findByLabelText("Capitalise overdue interest and penalties"));
    await userEvent.click(screen.getByRole("button", { name: "Preview new schedule" }));
    expect(await screen.findByText("Capitalised into principal")).toBeTruthy();
    expect(screen.getByText("Restructure fee added to principal")).toBeTruthy();
    expect(screen.getByText(/13,470\.00/)).toBeTruthy();
    expect(calls.find((c) => c.path.endsWith("/preview"))?.body).toEqual({ kind: "RESTRUCTURE", instalments: 12, graceMonths: 0,
      capitaliseArrears: true });

    cleanup();
    const fin = fakeApi({
      "GET /api/v1/lending/restructure-settings": () => ({ capitaliseAllowed: false, feeFlat: "0.00", feePercent: "0", defaults: true }),
      "PUT /api/v1/lending/restructure-settings": () => ({ capitaliseAllowed: true, feeFlat: "200.00", feePercent: "1.5", feeMax: "1000.00",
        updatedBy: "user:fin-1", defaults: false }),
    });
    renderAt("/reschedules", session("fin-1", "FINANCE"), fin.api);
    await userEvent.click(await screen.findByLabelText("Restructures may capitalise arrears"));
    await userEvent.clear(screen.getByLabelText("Flat fee (KES)"));
    await userEvent.type(screen.getByLabelText("Flat fee (KES)"), "200");
    await userEvent.clear(screen.getByLabelText("Fee % of principal outstanding"));
    await userEvent.type(screen.getByLabelText("Fee % of principal outstanding"), "11");
    const save = screen.getByRole("button", { name: "Save restructure settings" }) as HTMLButtonElement;
    expect(save.disabled).toBe(true);
    await userEvent.clear(screen.getByLabelText("Fee % of principal outstanding"));
    await userEvent.type(screen.getByLabelText("Fee % of principal outstanding"), "1.5");
    await userEvent.type(screen.getByLabelText("Fee cap (KES, empty for none)"), "1000");
    await userEvent.click(save);
    expect((await screen.findByRole("status")).textContent).toContain("Restructure settings saved.");
    expect(fin.calls.find((c) => c.method === "PUT")?.body).toEqual({ capitaliseAllowed: true, feeFlat: "200", feePercent: "1.5", feeMax: "1000" });
    expect(screen.queryByText("Nothing is waiting.")).toBeNull();
    expect(fin.calls.some((c) => c.path === "/api/v1/lending/reschedules")).toBe(false);
  });

  it("lets a branch manager see the proposed schedule and approve another person's prepayment", async () => {
    const pending = { rescheduleId: "rs-2", loanNumber: "LN26-0000010", kind: "PREPAYMENT", status: "REQUESTED", businessDate: "2026-11-28",
      graceMonths: 0, prepayment: "3000.00", prepaymentMode: "SHORTEN_TERM", reason: "Member paid ahead and asked to finish sooner",
      requestedBy: "user:officer-1" };
    let approved = false;
    const { api, calls } = fakeApi({
      "GET /api/v1/lending/loans/LN26-0000010/guarantees": () => noGuarantees("LN26-0000010"),
      "GET /api/v1/lending/loans/LN26-0000010/schedule": () => ({ loanNumber: "LN26-0000010", status: "ACTIVE",
        scheduleVersion: approved ? 2 : 1, restructured: false, installments: [] }),
      "GET /api/v1/lending/loans/LN26-0000010/settlement": () => ({ loanNumber: "LN26-0000010", status: "ACTIVE", canSettle: false,
        businessDate: "2026-11-28", currency: "KES", principal: "12000.00", interest: "0.00", penalty: "0.00", payoff: "12000.00",
        interestWaived: "0.00", creditHeld: "3000.00", stillToPay: "9000.00" }),
      "GET /api/v1/lending/loans/LN26-0000010/reschedules": () => [approved ? { ...pending, status: "APPROVED", toVersion: 2 } : pending],
      "POST /api/v1/lending/loans/LN26-0000010/reschedules/preview": () => ({ loanNumber: "LN26-0000010", kind: "PREPAYMENT",
        outstandingPrincipal: "12000.00", stillDueNow: "0.00", credit: "3000.00", instalments: 8, instalmentAmount: "1284.05",
        firstDue: "2026-12-01", interestBefore: "2340.00", interestAfter: "1350.00", firstChanged: 1, current: [],
        proposed: [{ no: 1, dueDate: "2026-12-01", principal: "4000.00", interest: "360.00", total: "4360.00" }] }),
      "POST /api/v1/lending/reschedules/rs-2/approve": () => { approved = true; return { ...pending, status: "APPROVED", toVersion: 2 }; },
    });
    renderAt("/loans/LN26-0000010", session("mgr-1", "BRANCH_MANAGER"), api);
    expect(await screen.findByText(/Partial prepayment requested by user:officer-1/)).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Show proposed schedule" }));
    expect(await screen.findByText(/4,360\.00/)).toBeTruthy();
    expect(calls.find((c) => c.path.endsWith("/preview"))?.body).toEqual({ kind: "PREPAYMENT", amount: "3000.00", mode: "SHORTEN_TERM" });
    await userEvent.click(screen.getByRole("button", { name: "Approve new schedule" }));
    expect(await screen.findByText("New schedule approved (version 2).")).toBeTruthy();
  });

  it("lets a supervisor approve a refund of loan credit, but not one they asked for", async () => {
    const refund = (id: string, by: string) => ({ refundId: id, loanNumber: "LN26-0000007", amount: "500.00", currency: "KES", method: "SAVINGS",
      accountNumber: "SA26-0000001", reason: "Member settled early and asked for the balance", status: "REQUESTED", requestedBy: by,
      requestedAt: "2026-11-29T08:00:00Z" });
    const { api, calls } = fakeApi({
      "GET /api/v1/lending/credit-refunds?status=REQUESTED": () => [refund("r-1", "user:ops-1"), refund("r-2", "user:sup-1")],
      "GET /api/v1/lending/credit-refunds?status=APPROVED": () => [],
      "GET /api/v1/lending/credit-refunds?status=PAID": () => [],
      "POST /api/v1/lending/credit-refunds/r-1/approve": () => ({ ...refund("r-1", "user:ops-1"), status: "APPROVED", decidedBy: "user:sup-1" }),
    });
    renderAt("/credit-refunds", session("sup-1", "SUPERVISOR"), api);
    const buttons = await screen.findAllByRole("button", { name: "Approve refund" });
    expect(buttons).toHaveLength(1); // the supervisor's own request cannot be decided by them
    await userEvent.click(buttons[0]!);
    expect(await screen.findByText("500.00 paid into SA26-0000001 from loan LN26-0000007.")).toBeTruthy();
    expect(calls.filter((c) => c.method === "POST").map((c) => c.path)).toEqual(["/api/v1/lending/credit-refunds/r-1/approve"]);
  });

  it("lets a teller ask for a USSD PIN setup for an active member, never handling the PIN", async () => {
    const customer = {
      customerNumber: "CU26-0000002", firstName: "Wanjiku", lastName: "Kamau", status: "ACTIVE", createdBy: "user:officer-1",
      idType: "NATIONAL_ID", idNumber: "23456789", phoneNumber: "254722000002",
    };
    const setup = { setupId: "s-1", customerNumber: "CU26-0000002", customerName: "Wanjiku Kamau", kind: "FIRST",
      reason: "ID sighted, member present", status: "REQUESTED", requestedBy: "user:teller-1", requestedAt: "2026-11-29T08:00:00Z" };
    let requested = false;
    const { api, calls } = fakeApi({
      "GET /api/v1/customers/CU26-0000002": () => customer,
      "GET /api/v1/savings/accounts?customerNumber=CU26-0000002": () => [],
      ...noTill,
      "GET /api/v1/customers/CU26-0000002/member-pin": () => ({ customerNumber: "CU26-0000002", status: "NONE", failedAttempts: 0,
        maxAttempts: 3, setups: requested ? [setup] : [], recentEvents: [], pendingSetup: requested ? setup : undefined }),
      "POST /api/v1/customers/CU26-0000002/member-pin/setups": () => { requested = true; return setup; },
    });
    renderAt("/customers/CU26-0000002", session("teller-1", "TELLER"), api);
    expect(await screen.findByText("Not set up")).toBeTruthy();
    const ask = screen.getByRole("button", { name: "Request PIN setup" });
    expect((ask as HTMLButtonElement).disabled).toBe(true);
    await userEvent.type(screen.getByLabelText(/how the member was identified/i), "ID sighted, member present");
    await userEvent.click(ask);
    expect(await screen.findByText(/a branch manager or supervisor must approve it/)).toBeTruthy();
    const post = calls.find((c) => c.method === "POST")!;
    expect(post.body).toMatchObject({ reason: "ID sighted, member present" });
    expect(Object.keys(post.body as object).sort()).toEqual(["idempotencyKey", "reason"]);
    // The teller who asked cannot approve it.
    expect(await screen.findByText(/requested by user:teller-1/)).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Approve PIN setup" })).toBeNull();
    expect(screen.queryByLabelText(/pin$/i)).toBeNull();
  });

  it("shows a locked PIN and the member's USSD activity, and lets a manager approve someone else's reset", async () => {
    const customer = {
      customerNumber: "CU26-0000003", firstName: "Otieno", lastName: "Ouma", status: "ACTIVE", createdBy: "user:officer-1",
      idType: "NATIONAL_ID", idNumber: "34567890", phoneNumber: "254733000003",
    };
    const reset = { setupId: "s-2", customerNumber: "CU26-0000003", customerName: "Otieno Ouma", kind: "RESET",
      reason: "Member forgot PIN, ID sighted", status: "REQUESTED", requestedBy: "user:teller-1", requestedAt: "2026-11-29T08:00:00Z" };
    const { api, calls } = fakeApi({
      "GET /api/v1/customers/CU26-0000003": () => customer,
      "GET /api/v1/savings/accounts?customerNumber=CU26-0000003": () => [],
      "GET /api/v1/customers/CU26-0000003/member-pin": () => ({ customerNumber: "CU26-0000003", status: "LOCKED", failedAttempts: 3,
        maxAttempts: 3, lockedAt: "2026-11-28T19:00:00Z", pinSetAt: "2026-11-20T10:00:00Z", pendingSetup: reset, setups: [reset],
        recentEvents: [{ occurredAt: "2026-11-28T19:00:00Z", event: "PIN_LOCKED" }, { occurredAt: "2026-11-28T18:59:00Z", event: "PIN_WRONG" },
          { occurredAt: "2026-11-27T12:00:00Z", event: "PAYMENT_PROMPT", detail: "LN26-0000009 500.00" }] }),
      "POST /api/v1/member-pin-setups/s-2/approve": () => ({ ...reset, status: "APPROVED", decidedBy: "user:manager-1" }),
    });
    renderAt("/customers/CU26-0000003", session("manager-1", "BRANCH_MANAGER"), api);
    expect(await screen.findByText("Locked after too many wrong attempts")).toBeTruthy();
    expect(screen.getByText("3 of 3")).toBeTruthy();
    expect(screen.getByText("M-Pesa payment prompt")).toBeTruthy();
    expect(screen.getByText("LN26-0000009 500.00")).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Approve PIN setup" }));
    expect(await screen.findByText(/The member can now dial the USSD code/)).toBeTruthy();
    expect(calls.filter((c) => c.method === "POST").map((c) => c.path)).toEqual(["/api/v1/member-pin-setups/s-2/approve"]);
  });

  it("shows a member's SMS and lets a teller record their language and opt-outs", async () => {
    const customer = {
      customerNumber: "CU26-0000005", firstName: "Chebet", lastName: "Kirui", status: "ACTIVE", createdBy: "user:officer-1",
      idType: "NATIONAL_ID", idNumber: "45678901", phoneNumber: "254755000005",
    };
    const msg = (id: string, template: string, status: string, extra: object = {}) => ({ messageId: id, createdAt: "2026-11-28T08:00:00Z",
      customerNumber: "CU26-0000005", template, category: "TRANSACTIONAL", language: "en", body: `Sacco: body of ${id}`, status, attempts: 1,
      ...extra });
    const { api, calls } = fakeApi({
      "GET /api/v1/customers/CU26-0000005": () => customer,
      "GET /api/v1/savings/accounts?customerNumber=CU26-0000005": () => [],
      "GET /api/v1/customers/CU26-0000005/member-pin": () => ({ customerNumber: "CU26-0000005", status: "NONE", failedAttempts: 0,
        maxAttempts: 3, setups: [], recentEvents: [] }),
      "GET /api/v1/customers/CU26-0000005/sms": () => ({ customerNumber: "CU26-0000005", phone: "2547*****005", smsEnabled: true,
        preferences: { language: "en", paymentAlerts: true, reminders: true },
        messages: [msg("m-1", "PAYMENT_SAVINGS", "DELIVERED", { deliveredAt: "2026-11-28T08:01:00Z" }),
          msg("m-2", "LOAN_DUE_SOON", "QUEUED", { category: "REMINDER", lastError: "HTTP 503" }),
          msg("m-3", "PAYMENT_LOAN", "SUPPRESSED", { attempts: 0, suppressedReason: "MEMBER_OPTED_OUT" })] }),
      "PUT /api/v1/customers/CU26-0000005/sms-preferences": () => ({ customerNumber: "CU26-0000005", smsEnabled: true,
        preferences: { language: "sw", paymentAlerts: true, reminders: false, updatedBy: "user:teller-1" }, messages: [] }),
    });
    renderAt("/customers/CU26-0000005", session("teller-1", "TELLER"), api);
    expect(await screen.findByText("Savings deposit received")).toBeTruthy();
    expect(screen.getByText("Delivered")).toBeTruthy();
    expect(screen.getByText("Retrying (1 tried)")).toBeTruthy();
    expect(screen.getByText("HTTP 503")).toBeTruthy();
    expect(screen.getByText("Not sent: member opted out")).toBeTruthy();
    expect(screen.getByText(/registered phone 2547\*\*\*\*\*005/)).toBeTruthy();
    await userEvent.selectOptions(screen.getByLabelText("Language"), "sw");
    await userEvent.click(screen.getByLabelText("Loan reminders"));
    await userEvent.click(screen.getByRole("button", { name: "Save SMS choices" }));
    expect(await screen.findByText("SMS choices saved.")).toBeTruthy();
    expect(calls.find((c) => c.method === "PUT")?.body).toEqual({ language: "sw", paymentAlerts: true, reminders: false });
  });

  it("lets a branch manager resend a member's failed SMS with a reason, to the same phone", async () => {
    const customer = {
      customerNumber: "CU26-0000005", firstName: "Chebet", lastName: "Kirui", status: "ACTIVE", createdBy: "user:officer-1",
      idType: "NATIONAL_ID", idNumber: "45678901", phoneNumber: "254755000005",
    };
    const msg = (id: string, template: string, status: string, extra: object = {}) => ({ messageId: id, createdAt: "2026-11-28T08:00:00Z",
      customerNumber: "CU26-0000005", template, category: "SECURITY", language: "en", body: `Sacco: body of ${id}`, status, attempts: 1,
      resends: 0, ...extra });
    let resent = false;
    const { api, calls } = fakeApi({
      "GET /api/v1/customers/CU26-0000005": () => customer,
      "GET /api/v1/savings/accounts?customerNumber=CU26-0000005": () => [],
      "GET /api/v1/customers/CU26-0000005/member-pin": () => ({ customerNumber: "CU26-0000005", status: "NONE", failedAttempts: 0,
        maxAttempts: 3, setups: [], recentEvents: [] }),
      "GET /api/v1/customers/CU26-0000005/sms": () => ({ customerNumber: "CU26-0000005", phone: "2547*****005", smsEnabled: true,
        preferences: { language: "en", paymentAlerts: true, reminders: true },
        messages: [
          ...(resent ? [msg("m-9", "TELLER_WITHDRAWAL", "QUEUED", { attempts: 0, resendOf: "m-1", resendReason: "Phone back on",
            createdBy: "user:bm-1" })] : []),
          msg("m-1", "TELLER_WITHDRAWAL", "FAILED", { lastError: "handset off", resends: resent ? 1 : 0 }),
          msg("m-2", "PIN_SETUP_READY", "FAILED", { lastError: "handset off" })] }),
      "POST /api/v1/notifications/sms/m-1/resend": () => { resent = true; return msg("m-9", "TELLER_WITHDRAWAL", "QUEUED"); },
    });
    renderAt("/customers/CU26-0000005", session("bm-1", "BRANCH_MANAGER"), api);
    expect((await screen.findAllByText("Teller cash withdrawal")).length).toBe(1);
    const resend = screen.getAllByRole("button", { name: "Resend" });
    expect(resend).toHaveLength(1);   // not the PIN setup message
    expect((resend[0] as HTMLButtonElement).disabled).toBe(true);
    await userEvent.type(screen.getByLabelText(/Reason for resending/), "Phone back on");
    await userEvent.click(screen.getByRole("button", { name: "Resend" }));
    expect(await screen.findByText("Message queued to send again to the same phone.")).toBeTruthy();
    expect(calls.find((c) => c.method === "POST")?.body).toEqual({ reason: "Phone back on" });
    expect(await screen.findByText("Resent by user:bm-1: Phone back on")).toBeTruthy();
    expect(screen.getByText("Resent 1 time")).toBeTruthy();
  });

  it("lets operations resend selected failed SMS after an outage and shows what was not resent", async () => {
    const failed = (id: string, extra: object = {}) => ({ messageId: id, createdAt: "2026-11-28T08:00:00Z", customerNumber: "CU26-0000007",
      template: "TELLER_DEPOSIT", category: "TRANSACTIONAL", language: "en", body: `Sacco: ${id}`, status: "FAILED", attempts: 5,
      resends: 0, ...extra });
    const { api, calls } = fakeApi({
      "GET /api/v1/notifications/settings": () => ({ enabled: true, signature: "Test Sacco", reminderHour: 8, tellerAlerts: true }),
      "GET /api/v1/notifications/language": () => ({ defaultLanguage: "en", defaults: true }),
      "GET /api/v1/notifications/sms?status=FAILED": () => ({ lastSevenDays: { FAILED: 3 },
        messages: [failed("f-1"), failed("f-2"), failed("f-3", { resends: 3 })] }),
      "POST /api/v1/notifications/sms/resend": () => ({ resent: 1, refused: 1, outcomes: [
        { messageId: "f-1", resentAs: "n-1" },
        { messageId: "f-2", refused: "not resent: it failed more than 3 days ago and would no longer be timely" }] }),
    });
    renderAt("/sms", session("ops-1", "OPERATIONS"), api);
    expect(await screen.findByLabelText("SMS for teller cash deposits and withdrawals (withdrawal alerts ignore members' opt-outs)"))
      .toBeTruthy();
    await userEvent.click(await screen.findByRole("button", { name: "Select all that can be resent (2)" }));
    expect((screen.getByRole("button", { name: "Resend selected (2)" }) as HTMLButtonElement).disabled).toBe(true);
    await userEvent.type(screen.getByLabelText("Reason"), "Provider outage");
    await userEvent.click(screen.getByRole("button", { name: "Resend selected (2)" }));
    expect(await screen.findByText("1 queued to send again, 1 not resent.")).toBeTruthy();
    expect(screen.getByText(/more than 3 days ago/)).toBeTruthy();
    expect(calls.find((c) => c.method === "POST")?.body).toEqual({ messageIds: ["f-1", "f-2"], reason: "Provider outage" });
  });

  it("lets a supervisor switch SMS on and shows failed messages; operations only read the settings", async () => {
    const settings = { enabled: false, signature: "Test Sacco", senderId: "", ussdCode: "*483*1#", reminderHour: 8 };
    const overview = (status: string) => ({ lastSevenDays: { QUEUED: 2, DISPATCHED: 0, SENT: 1, DELIVERED: 40, FAILED: 1, SUPPRESSED: 3 },
      messages: status === "FAILED" ? [{ messageId: "f-1", createdAt: "2026-11-28T08:00:00Z", customerNumber: "CU26-0000007",
        template: "PAYMENT_LOAN", category: "TRANSACTIONAL", language: "sw", body: "Sacco: Tumepokea KES 500.00", status: "FAILED",
        attempts: 5, lastError: "HTTP 503: busy" }] : [] });
    const { api, calls } = fakeApi({
      "GET /api/v1/notifications/settings": () => settings,
      "PUT /api/v1/notifications/settings": () => ({ ...settings, enabled: true, updatedBy: "user:sup-1" }),
      "GET /api/v1/notifications/language": () => ({ defaultLanguage: "en", defaults: true }),
      "PUT /api/v1/notifications/language": () => ({ defaultLanguage: "sw", defaults: false, updatedBy: "user:sup-1",
        updatedAt: "2026-12-16T08:00:00Z" }),
      "GET /api/v1/notifications/sms?status=FAILED": () => overview("FAILED"),
      "GET /api/v1/notifications/sms?status=QUEUED": () => overview("QUEUED"),
    });
    renderAt("/sms", session("sup-1", "SUPERVISOR"), api);
    expect(await screen.findByText("Loan payment received (Swahili)")).toBeTruthy();
    expect(screen.getByText("HTTP 503: busy")).toBeTruthy();
    expect(screen.getByText("40")).toBeTruthy();
    await userEvent.click(screen.getByLabelText("Send SMS to members"));
    await userEvent.click(screen.getByRole("button", { name: "Save SMS settings" }));
    expect(await screen.findByText("SMS to members is on.")).toBeTruthy();
    expect(calls.find((c) => c.method === "PUT")?.body).toEqual({ enabled: true, signature: "Test Sacco", senderId: "",
      ussdCode: "*483*1#", reminderHour: 8, tellerAlerts: true });
    expect(screen.getByText("Not yet set: English.")).toBeTruthy();
    await userEvent.selectOptions(screen.getByLabelText("Default language for members"), "sw");
    await userEvent.click(screen.getByRole("button", { name: "Save default language" }));
    expect(await screen.findByText("Members without a language of their own now get Swahili.")).toBeTruthy();
    expect(calls.find((c) => c.method === "PUT" && c.path.endsWith("/language"))?.body).toEqual({ defaultLanguage: "sw" });
    await userEvent.selectOptions(screen.getByLabelText("Show"), "QUEUED");
    expect(await screen.findByText("None.")).toBeTruthy();

    const ops = fakeApi({
      "GET /api/v1/notifications/settings": () => settings,
      "GET /api/v1/notifications/language": () => ({ defaultLanguage: "sw", defaults: false, updatedBy: "user:sup-1" }),
      "GET /api/v1/notifications/sms?status=FAILED": () => overview("FAILED"),
    });
    cleanup();
    renderAt("/sms", session("ops-1", "OPERATIONS"), ops.api);
    expect(await screen.findByText("Only a supervisor changes these settings.")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Save SMS settings" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Save default language" })).toBeNull();
    expect((screen.getByLabelText("Default language for members") as HTMLSelectElement).value).toBe("sw");
  });

  it("lets finance calculate IFRS 9 provisions, request a run, approve a colleague's and set rates", async () => {
    const stages = [{ stage: 1, loans: 6, exposure: "72000.00", ecl: "720.00", coveragePct: "1.00" },
      { stage: 2, loans: 4, exposure: "48000.00", ecl: "4800.00", coveragePct: "10.00" },
      { stage: 3, loans: 0, exposure: "0.00", ecl: "0.00", coveragePct: "0.00" }];
    const run = (id: string, status: string, by: string) => ({ runId: id, asOf: "2026-10-31", status, loans: 10, requiredTotal: "5000.00",
      previousTotal: "0.00", change: "5000.00", requestedBy: by, requestedAt: "2026-11-02T08:00:00Z", stages });
    const { api, calls } = fakeApi({
      "GET /api/v1/provisioning/settings": () => ({ configured: true, allowanceAccount: "1290-LOAN-LOSS-ALLOWANCE",
        expenseAccount: "5200-IMPAIRMENT", stage2Dpd: 30, stage3Dpd: 90 }),
      "GET /api/v1/provisioning/rates": () => ({ rows: [
        { productCode: "BIASHARA", productName: "Biashara loan", stage1Pct: "1", stage2Pct: "10", stage3Pct: "50" },
        { productCode: "*", productName: "Default", stage1Pct: "2", stage2Pct: "20", stage3Pct: "100" }] }),
      "PUT /api/v1/provisioning/rates": (body) => body,
      "GET /api/v1/provisioning/runs": () => [run("r-1", "REQUESTED", "user:fin-2")],
      "GET /api/v1/provisioning/preview?asOf=2026-11-30": () => ({ asOf: "2026-11-30", monthEnd: true, stage2Dpd: 30, stage3Dpd: 90,
        loans: 10, exposure: "120000.00", requiredTotal: "5520.00", currentAllowance: "5000.00", change: "520.00", stages,
        byProduct: [], productsWithoutRates: [] }),
      "GET /api/v1/regulatory/prudential?asOf=2026-11-30": () => ({ asOf: "2026-11-30", classification: { requiredAllowance: "12720.00" } }),
      "POST /api/v1/provisioning/runs": () => ({ ...run("r-2", "REQUESTED", "user:fin-1"), asOf: "2026-11-30", requiredTotal: "5520.00",
        change: "520.00" }),
      "POST /api/v1/provisioning/runs/r-1/approve": () => run("r-1", "POSTED", "user:fin-2"),
    });
    renderAt("/provisioning", session("fin-1", "FINANCE"), api);
    fireEvent.change(await screen.findByLabelText(/As at/), { target: { value: "2026-11-30" } });
    await userEvent.click(screen.getByRole("button", { name: "Calculate" }));
    expect(await screen.findByText("4,800.00")).toBeTruthy();
    expect(screen.getByText("Stage 2 (credit risk up)")).toBeTruthy();
    expect(screen.getByText("SASRA required allowance (comparison)")).toBeTruthy();
    expect(screen.getByText("12,720.00")).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Request provision run for 2026-11-30" }));
    expect(await screen.findByText(/Another finance user must approve it/)).toBeTruthy();
    const posted = calls.find((c) => c.method === "POST" && c.path === "/api/v1/provisioning/runs")!;
    expect(posted.body).toMatchObject({ asOf: "2026-11-30" });
    await userEvent.click(screen.getByRole("button", { name: "Approve and post" }));
    await waitFor(() => expect(calls.some((c) => c.path === "/api/v1/provisioning/runs/r-1/approve")).toBe(true));
    const rate = screen.getByLabelText("BIASHARA stage 2 rate");
    await userEvent.clear(rate);
    await userEvent.type(rate, "12.5");
    await userEvent.click(screen.getByRole("button", { name: "Save rates" }));
    expect(await screen.findByText("Provision rates saved.")).toBeTruthy();
    const put = calls.find((c) => c.method === "PUT")!;
    expect((put.body as { rows: { productCode: string; stage2Pct: string }[] }).rows[0]).toMatchObject({ productCode: "BIASHARA", stage2Pct: "12.5" });
  });

  it("lets finance preview and request a year-end close, and a supervisor approve a colleague's", async () => {
    const B = "/api/v1/accounting/year-end";
    const branches = [{ branchCode: "NBO01", income: "5700.00", expenses: "2000.00", netResult: "3700.00" },
      { branchCode: "MSA01", income: "1150.00", expenses: "1500.00", netResult: "-350.00" }];
    const preview = (year: number, blocker?: string) => ({ fiscalYear: year, yearEnd: `${year}-12-31`, closable: !blocker, blocker,
      currency: "KES", totalIncome: "6850.00", totalExpenses: "3500.00", netResult: "3350.00", branches, lines: [], problems: [] });
    const close = (id: string, status: string, by: string) => ({ closeId: id, fiscalYear: 2026, yearEnd: "2026-12-31", status,
      retainedEarningsAccount: "3100-RETAINED-EARNINGS", currency: "KES", lines: 6, totalIncome: "6850.00", totalExpenses: "3500.00",
      netResult: "3350.00", requestedBy: by, requestedAt: "2027-01-05T08:00:00Z", branches });
    const { api, calls } = fakeApi({
      [`GET ${B}/closes`]: () => [close("c-1", "REQUESTED", "user:fin-2")],
      [`GET ${B}/preview?fiscalYear=2025`]: () => preview(2025, "months still open in 2025: 2025-12"),
      [`GET ${B}/preview?fiscalYear=2026`]: () => preview(2026),
      [`POST ${B}/closes`]: () => close("c-2", "REQUESTED", "user:fin-1"),
    });
    renderAt("/ledger/year-end", session("fin-1", "FINANCE"), api);
    const yearBox = await screen.findByLabelText("Financial year");
    fireEvent.change(yearBox, { target: { value: "2025" } });
    await userEvent.click(screen.getByRole("button", { name: "Show" }));
    expect(await screen.findByText(/Cannot close 2025 yet: months still open in 2025: 2025-12/)).toBeTruthy();
    expect(screen.queryByRole("button", { name: /Request close/ })).toBeNull();
    fireEvent.change(yearBox, { target: { value: "2026" } });
    await userEvent.click(screen.getByRole("button", { name: "Show" }));
    expect(await screen.findByText("-350.00")).toBeTruthy();
    expect(screen.getAllByText("3,350.00").length).toBeGreaterThan(0);
    await userEvent.type(screen.getByLabelText(/Retained earnings account/), "3100-RETAINED-EARNINGS");
    await userEvent.click(screen.getByRole("button", { name: "Request close of 2026" }));
    expect(await screen.findByText(/Another finance user or a supervisor must approve it/)).toBeTruthy();
    const posted = calls.find((c) => c.method === "POST" && c.path === `${B}/closes`)!;
    expect(posted.body).toMatchObject({ fiscalYear: 2026, retainedEarningsAccount: "3100-RETAINED-EARNINGS" });

    cleanup();
    const sup = fakeApi({
      [`GET ${B}/closes`]: () => [close("c-1", "REQUESTED", "user:fin-2")],
      [`POST ${B}/closes/c-1/approve`]: () => ({ ...close("c-1", "POSTED", "user:fin-2"), decidedBy: "user:sup-1", entryId: "e-1" }),
    });
    renderAt("/ledger/year-end", session("sup-1", "SUPERVISOR"), sup.api);
    await userEvent.click(await screen.findByRole("button", { name: "Approve and post" }));
    await waitFor(() => expect(sup.calls.some((c) => c.path === `${B}/closes/c-1/approve`)).toBe(true));
    expect(screen.queryByRole("button", { name: /Request close/ })).toBeNull();
  });

  it("lets finance upload an M-Pesa statement and resolve exceptions, and a supervisor sign the day off", async () => {
    const B = "/api/v1/payments/mpesa/statements";
    const upload = (by: string, status = "OPEN", exceptions = 2) => ({ uploadId: "u-1", accountKind: "PAYBILL", shortCode: "600993",
      clearingAccount: "1120-MPESA-C2B-CLEARING", statementDate: "2026-11-28", fileName: "paybill.csv", lineCount: 4,
      openingBalance: "0.00", closingBalance: "1517.00", totalPaidIn: "1550.00", totalWithdrawn: "33.00", balanceChainOk: true,
      status, matched: 1, exceptions, resolved: 2 - exceptions, ignored: 0, uploadedBy: by, uploadedAt: "2026-11-29T08:00:00Z" });
    const check = { live: true, ledgerBalance: "1667.00", difference: "-150.00", ledgerOnlyCount: 1, ledgerOnlyAmount: "200.00",
      ledgerOnly: [{ entryId: "e-3", businessDate: "2026-11-28", source: "MPESA", reference: "QAR0000003", amount: "200.00" }] };
    const charge = (n: number, amount: string) => ({ lineNo: n, receiptNo: `QAR000000${n}`, completedAt: "2026-11-28T09:00:00+03:00",
      details: "Pay Bill Charge", transactionStatus: "Completed", paidIn: "0.00", withdrawn: amount, category: "CHARGE",
      status: "EXCEPTION", exceptionCode: "NOT_IN_LEDGER" });
    let open = [charge(2, "15.00"), charge(4, "18.00")];
    const { api, calls } = fakeApi({
      [`GET ${B}/accounts`]: () => [{ accountKind: "PAYBILL", shortCode: "600993", clearingAccount: "1120-MPESA-C2B-CLEARING", branchCode: "NBO01" }],
      [`GET ${B}`]: () => [],
      [`POST ${B}`]: () => ({ upload: upload("user:fin-1"), check }),
      [`GET ${B}/u-1`]: () => ({ upload: upload("user:fin-1"), check }),
      [`GET ${B}/u-1/lines?status=EXCEPTION`]: () => open,
      [`POST ${B}/u-1/link`]: () => {
        open = [];
        return { upload: upload("user:fin-1", "OPEN", 0), check };
      },
    });
    renderAt("/mpesa-statements", session("fin-1", "FINANCE"), api);
    await screen.findByRole("option", { name: /Paybill 600993/ });
    expect((screen.getByRole("button", { name: "Upload and match" }) as HTMLButtonElement).disabled).toBe(true);
    await userEvent.selectOptions(screen.getByLabelText("M-Pesa account"), "PAYBILL:600993");
    fireEvent.change(screen.getByLabelText("Statement date"), { target: { value: "2026-11-28" } });
    const csv = "Receipt No.,Completion Time,Details,Transaction Status,Paid In,Withdrawn,Balance\n";
    await userEvent.upload(screen.getByLabelText("Statement file (CSV)"), new File([csv], "paybill.csv", { type: "text/csv" }));
    await userEvent.click(screen.getByRole("button", { name: "Upload and match" }));
    expect(await screen.findByText("Paybill 600993 — 2026-11-28")).toBeTruthy();
    expect(calls.find((c) => c.method === "POST")?.body).toEqual({ accountKind: "PAYBILL", shortCode: "600993",
      statementDate: "2026-11-28", fileName: "paybill.csv", csv });
    expect(screen.getByText("-150.00")).toBeTruthy();
    expect(screen.getByText("QAR0000003")).toBeTruthy();
    expect(screen.getByText(/You uploaded this statement/)).toBeTruthy();
    await userEvent.click(await screen.findByLabelText("Select line 2"));
    await userEvent.click(screen.getByLabelText("Select line 4"));
    expect(screen.getByText(/2 selected, net -33.00/)).toBeTruthy();
    await userEvent.type(screen.getByLabelText("Note (at least 10 characters)"), "Charges booked by journal");
    await userEvent.type(screen.getByLabelText("Journal entry id (to link)"), "e-4");
    await userEvent.click(screen.getByRole("button", { name: "Link to entry" }));
    expect(await screen.findByText("No open exceptions.")).toBeTruthy();
    expect(calls.find((c) => c.path === `${B}/u-1/link`)?.body).toEqual({ lineNos: [2, 4], journalEntryId: "e-4",
      note: "Charges booked by journal" });

    let attempts = 0;
    const sup = fakeApi({
      [`GET ${B}`]: () => [upload("user:fin-1", "OPEN", 0)],
      [`GET ${B}/u-1`]: () => ({ upload: upload("user:fin-1", "OPEN", 0), check }),
      [`GET ${B}/u-1/lines?status=EXCEPTION`]: () => [],
      [`POST ${B}/u-1/sign-off`]: () => {
        if (attempts++ === 0) throw new ApiError({ status: 422, title: "Unprocessable Content", detail: "rejected by a ledger rule",
          code: "RECON_NOTE_REQUIRED" });
        return { upload: { ...upload("user:fin-1", "SIGNED_OFF", 0), signedOffBy: "user:sup-1", note: "QAR0000003 on next statement" },
          check: { ...check, live: false } };
      },
    });
    cleanup();
    renderAt("/mpesa-statements?id=u-1", session("sup-1", "SUPERVISOR"), sup.api);
    await userEvent.click(await screen.findByRole("button", { name: "Sign off 2026-11-28" }));
    expect(await screen.findByText(/Add a note explaining them/)).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Upload and match" })).toBeNull();
    await userEvent.type(screen.getByLabelText(/Sign-off note/), "QAR0000003 on next statement");
    await userEvent.click(screen.getByRole("button", { name: "Sign off 2026-11-28" }));
    expect(await screen.findByText(/signed off by user:sup-1/)).toBeTruthy();
    expect(sup.calls.filter((c) => c.method === "POST").map((c) => c.body)).toEqual([{ note: undefined },
      { note: "QAR0000003 on next statement" }]);
  });

  it("lets operations ask M-Pesa about a disbursement with an unknown outcome", async () => {
    const B = "/api/v1/payments/mpesa/b2c";
    let asked = false;
    const { api, calls } = fakeApi({
      "GET /api/v1/payments/mpesa/stk-requests/attention": () => [],
      "GET /api/v1/payments/mpesa/resolutions": () => [],
      [`GET ${B}/disbursements/attention`]: () => [{ disbursementId: "d-1", loanNumber: "LN-000123", amount: "20000.00",
        currency: "KES", msisdnMasked: "2547****678", status: "DISPATCHED", attention: "TIMEOUT_UNKNOWN" }],
      [`GET ${B}/disbursements/d-1/status-queries`]: () => (asked ? [{ queryId: "q-2", status: "PENDING", reason: "MANUAL",
        requestedAt: "2026-11-25T08:00:00Z" }, { queryId: "q-1", status: "ANSWERED", outcome: "NOT_CONFIRMED", resultCode: "1",
        requestedAt: "2026-11-25T07:00:00Z" }] : [{ queryId: "q-1", status: "ANSWERED", outcome: "NOT_CONFIRMED", resultCode: "1",
        requestedAt: "2026-11-25T07:00:00Z" }]),
      [`POST ${B}/disbursements/d-1/status-queries`]: () => {
        asked = true;
        return { queryId: "q-2", status: "PENDING" };
      },
    });
    renderAt("/mpesa", session("ops-1", "OPERATIONS"), api);
    expect(await screen.findByText("Payment not confirmed (code 1)")).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Ask M-Pesa now" }));
    expect(await screen.findByText(/waiting for M-Pesa/)).toBeTruthy();
    expect((screen.getByRole("button", { name: "Ask M-Pesa now" }) as HTMLButtonElement).disabled).toBe(true);
    expect(calls.filter((c) => c.method === "POST").map((c) => c.path)).toEqual([`${B}/disbursements/d-1/status-queries`]);
  });

  it("shows the B2C float with alerts and lets finance check it and set the threshold", async () => {
    const F = "/api/v1/payments/mpesa/b2c/float";
    const latest = { checkId: "c-1", status: "ANSWERED", resultCode: "0", reason: "MANUAL", requestedBy: "user:ops-1",
      requestedAt: "2026-11-25T07:00:00Z", answeredAt: "2026-11-25T07:00:05Z", floatAccount: "Utility Account",
      floatCurrent: "30000.00", floatAvailable: "30000.00", ledgerBalance: "-20000.00", difference: "50000.00",
      committed: "40000.00", accounts: [{ name: "Working Account", currency: "KES", current: "0.00", available: "0.00" },
        { name: "Utility Account", currency: "KES", current: "30000.00", available: "30000.00" }] };
    let checks = [latest];
    const { api, calls } = fakeApi({
      [`GET ${F}`]: () => [{ shortCode: "600000", clearingAccount: "1110-MPESA-B2C-CLEARING", committedNow: "40000.00",
        settings: { shortCode: "600000", floatAccountName: "Utility Account", lowFloatThreshold: "50000.00", dailyCheckHour: 7 },
        latest, alerts: ["APPROVED_EXCEEDS_FLOAT", "LOW_FLOAT", "LEDGER_DIFFERENCE"], recent: checks }],
      [`POST ${F}/600000/checks`]: () => {
        checks = [{ ...latest, checkId: "c-2", status: "PENDING", resultCode: "", reason: "MANUAL" }, latest];
        return checks[0];
      },
      [`PUT ${F}/600000/settings`]: (body) => ({ shortCode: "600000", ...(body as object) }),
    });
    renderAt("/b2c-float", session("fin-1", "FINANCE"), api);
    expect(await screen.findByText(/add up to more than the float/)).toBeTruthy();
    expect(screen.getByText("The float is below the threshold finance set.")).toBeTruthy();
    expect(screen.getByText(/differs from the clearing account/)).toBeTruthy();
    expect(screen.getAllByText(/^50,?000\.00$/).length).toBeGreaterThan(0);
    await userEvent.click(screen.getByRole("button", { name: "Check balance now" }));
    expect(await screen.findByText(/Balance check sent to M-Pesa/)).toBeTruthy();
    const threshold = screen.getByLabelText("Alert when the float is below");
    await userEvent.clear(threshold);
    await userEvent.type(threshold, "100000.00");
    await userEvent.click(screen.getByRole("button", { name: "Save float settings" }));
    await waitFor(() => expect(calls.find((c) => c.method === "PUT")?.body).toEqual({ floatAccountName: "Utility Account",
      lowFloatThreshold: "100000.00", dailyCheckHour: 7 }));
  });

  it("shows a member's shares and lets a teller buy shares from savings", async () => {
    const S = "/api/v1/shares";
    const settings = { parValue: "100.00", minimumHolding: "1000.00", shareCapitalAccount: "3100-SHARE-CAPITAL",
      dividendSourceAccount: "3300-RETAINED-EARNINGS", dividendsPayableAccount: "2400-DIVIDENDS-PAYABLE",
      dividendTaxAccount: "2410-WHT-DIVIDENDS", dividendTaxRate: "5.00", sharesIssued: true };
    const member = { customerNumber: "CU26-0000001", name: "Member Load1", holding: "1000.00", shares: 10, minimumHolding: "1000.00",
      transactions: [{ txnId: "t-1", kind: "PURCHASE", amount: "1000.00", shares: 10, businessDate: "2026-11-27",
        accountNumber: "0100000001", createdBy: "user:teller-1", createdAt: "2026-11-27T08:00:00Z" }] };
    const { api, calls } = fakeApi({
      [`GET ${S}/settings`]: () => settings,
      [`GET ${S}/members/CU26-0000001`]: () => member,
      [`POST ${S}/purchases`]: () => ({ ...member, holding: "6000.00", shares: 60 }),
    });
    renderAt("/shares", session("teller-1", "TELLER"), api);
    expect(await screen.findByText(/every shareholder keeps at least/)).toBeTruthy();
    await userEvent.type(screen.getByLabelText("Member number"), "cu26-0000001");
    await userEvent.click(screen.getByRole("button", { name: "Show shares" }));
    expect(await screen.findByText("Bought")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Ask for the transfer" })).toBeNull();
    await userEvent.type(screen.getByLabelText("Pay from the member's savings account"), "0100000001");
    await userEvent.type(screen.getByLabelText("Amount to buy (whole shares)"), "5000");
    await userEvent.click(screen.getByRole("button", { name: "Buy shares" }));
    expect(await screen.findByText(/now holds 6,?000\.00 in shares/)).toBeTruthy();
    const body = calls.find((c) => c.method === "POST")?.body as Record<string, string>;
    expect(body).toMatchObject({ customerNumber: "CU26-0000001", accountNumber: "0100000001", amount: "5000" });
    expect(body.idempotencyKey).toBeTruthy();
    expect(calls.some((c) => c.path.endsWith("/transfers") || c.path.endsWith("/register"))).toBe(false);
  });

  it("lets a branch manager decide another person's share transfer but not their own", async () => {
    const S = "/api/v1/shares";
    const t = (id: string, by: string) => ({ transferId: id, fromCustomerNumber: "CU26-0000001", fromName: "Member Load1",
      toCustomerNumber: "CU26-0000002", toName: "Member Load2", amount: "2000.00", shares: 20, reason: "Gift to a family member",
      status: "REQUESTED", requestedBy: by, requestedAt: "2026-11-28T08:00:00Z", sellerHolding: "5000.00" });
    const { api, calls } = fakeApi({
      [`GET ${S}/settings`]: () => ({ parValue: "100.00", minimumHolding: "1000.00", sharesIssued: true }),
      [`GET ${S}/transfers`]: () => [t("x-1", "user:lo-1"), t("x-2", "user:bm-1")],
      [`GET ${S}/register`]: () => ({ parValue: "100.00", totalHolding: "6000.00", totalShares: 60, members: 2,
        holders: [{ customerNumber: "CU26-0000001", name: "Member Load1", branchCode: "NBO01", holding: "5000.00", shares: 50 }] }),
      [`POST ${S}/transfers/x-1/approve`]: () => ({ ...t("x-1", "user:lo-1"), status: "APPROVED" }),
    });
    renderAt("/shares", session("bm-1", "BRANCH_MANAGER"), api);
    expect(await screen.findAllByRole("button", { name: "Approve" })).toHaveLength(1);
    expect(screen.getByText(/Your own request/)).toBeTruthy();
    expect(await screen.findByText("Share register")).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Approve" }));
    await waitFor(() => expect(calls.filter((c) => c.method === "POST").map((c) => c.path)).toEqual([`${S}/transfers/x-1/approve`]));
  });

  it("lets finance preview and request a dividend, and a supervisor approve it", async () => {
    const S = "/api/v1/shares";
    const preview = { financialYear: 2026, recordDate: "2026-11-28", ratePct: "10.00", taxRate: "5.00", members: 3, sharesTotal: "6000.00",
      grossTotal: "600.00", taxTotal: "30.00", netTotal: "570.00", toSavingsTotal: "380.00", toPayableTotal: "190.00", lines: [] };
    const run = { runId: "r-1", financialYear: 2026, recordDate: "2026-11-28", ratePct: "10.00", taxRate: "5.00", members: 3,
      grossTotal: "600.00", taxTotal: "30.00", netTotal: "570.00", status: "REQUESTED", requestedBy: "user:fin-1",
      requestedAt: "2026-11-29T08:00:00Z" };
    let runs: unknown[] = [];
    const { api, calls } = fakeApi({
      [`GET ${S}/settings`]: () => ({ parValue: "100.00", minimumHolding: "1000.00", shareCapitalAccount: "3100-SHARE-CAPITAL",
        dividendSourceAccount: "3300-RETAINED-EARNINGS", dividendsPayableAccount: "2400-DIVIDENDS-PAYABLE",
        dividendTaxAccount: "2410-WHT-DIVIDENDS", dividendTaxRate: "5.00", sharesIssued: true }),
      [`GET ${S}/dividends`]: () => runs,
      [`POST ${S}/dividends/preview`]: () => preview,
      [`POST ${S}/dividends`]: () => {
        runs = [run];
        return run;
      },
    });
    renderAt("/dividends", session("fin-1", "FINANCE"), api);
    expect(await screen.findByText("No dividend runs yet.")).toBeTruthy();
    expect((screen.getByLabelText("Value of one share") as HTMLInputElement).disabled).toBe(true);
    fireEvent.change(screen.getByLabelText("Record date (a closed business day)"), { target: { value: "2026-11-28" } });
    await userEvent.type(screen.getByLabelText("Dividend rate (%)"), "10");
    await userEvent.click(screen.getByRole("button", { name: "Calculate" }));
    expect(await screen.findByText("Held as payable")).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Request dividend for 2026" }));
    expect(await screen.findByText(/Another finance user or a supervisor must approve it/)).toBeTruthy();
    expect(await screen.findByText(/Your own request/)).toBeTruthy();
    expect(calls.find((c) => c.path === `${S}/dividends/preview`)?.body).toMatchObject({ recordDate: "2026-11-28", ratePct: "10" });
    cleanup();

    const sup = fakeApi({
      [`GET ${S}/settings`]: () => ({ parValue: "100.00", minimumHolding: "1000.00", sharesIssued: true }),
      [`GET ${S}/dividends`]: () => [run],
      [`POST ${S}/dividends/r-1/approve`]: () => ({ ...run, status: "POSTED", decidedBy: "user:sup-1" }),
    });
    renderAt("/dividends", session("sup-1", "SUPERVISOR"), sup.api);
    await userEvent.click(await screen.findByRole("button", { name: "Approve and pay" }));
    expect(screen.queryByRole("button", { name: "Calculate" })).toBeNull();
    await waitFor(() => expect(sup.calls.some((c) => c.path === `${S}/dividends/r-1/approve`)).toBe(true));
  });

  it("lets a teller place a fixed deposit from a member's savings", async () => {
    const F = "/api/v1/fixed-deposits";
    const product = { productCode: "FD-1M", name: "One month fixed", currency: "KES", termMonths: 1, ratePct: "12.00",
      earlyRatePct: "6.00", earlyWithdrawalAllowed: true, minAmount: "1000.00", maxAmount: "500000.00", taxRatePct: "15.00",
      status: "ACTIVE", activeDeposits: 0 };
    const deposit = { depositId: "d-1", depositNumber: "FD00000001", customerNumber: "CU26-0000001", memberName: "Member Load1",
      productCode: "FD-1M", accountNumber: "0100000001", principal: "5000.00", ratePct: "12.00", earlyRatePct: "6.00",
      earlyWithdrawalAllowed: true, taxRatePct: "15.00", termMonths: 1, startDate: "2026-11-28", maturityDate: "2026-12-28",
      maturityInstruction: "PAYOUT", status: "ACTIVE", accruedInterest: "0.00" };
    const detail = { deposit, atMaturity: { nights: 30, ratePct: "12.00", interest: "49.32", tax: "7.40", netInterest: "41.92",
      total: "5041.92" }, earlyToday: { nights: 0, ratePct: "6.00", interest: "0.00", tax: "0.00", netInterest: "0.00", total: "5000.00" } };
    let deposits: unknown[] = [];
    const { api, calls } = fakeApi({
      [`GET ${F}/products`]: () => [product],
      [`GET ${F}/members/CU26-0000001`]: () => ({ customerNumber: "CU26-0000001", name: "Member Load1", activePrincipal: "0.00", deposits }),
      [`POST ${F}/deposits`]: () => {
        deposits = [deposit];
        return detail;
      },
      [`GET ${F}/deposits/FD00000001`]: () => detail,
      [`GET ${F}/early-withdrawals`]: () => [],
    });
    renderAt("/fixed-deposits", session("teller-1", "TELLER"), api);
    await userEvent.type(await screen.findByLabelText("Member number"), "cu26-0000001");
    await userEvent.click(screen.getByRole("button", { name: "Show deposits" }));
    expect(await screen.findByText("No fixed deposits yet.")).toBeTruthy();
    expect(screen.getByText(/early withdrawal earns 6.00%/)).toBeTruthy();
    await userEvent.type(screen.getByLabelText("Pay from the member's savings account"), "0100000001");
    await userEvent.type(screen.getByLabelText("Amount to deposit"), "5000");
    await userEvent.selectOptions(screen.getAllByLabelText("At maturity")[0]!, "ROLLOVER_ALL");
    await userEvent.click(screen.getByRole("button", { name: "Place deposit" }));
    expect(await screen.findByText(/FD00000001 placed: 5,?000\.00 until 2026-12-28, paying 5,?041\.92 at maturity/)).toBeTruthy();
    expect(await screen.findByText("Fixed deposit FD00000001")).toBeTruthy();
    const body = calls.find((c) => c.method === "POST")?.body as Record<string, string>;
    expect(body).toMatchObject({ customerNumber: "CU26-0000001", accountNumber: "0100000001", productCode: "FD-1M", amount: "5000",
      maturityInstruction: "ROLLOVER_ALL" });
    expect(body.idempotencyKey).toBeTruthy();
    expect(calls.some((c) => c.path.includes("/portfolio"))).toBe(false);
    expect(screen.queryByRole("button", { name: "Save product" })).toBeNull();
  });

  it("lets a branch manager approve another person's early withdrawal but not their own", async () => {
    const F = "/api/v1/fixed-deposits";
    const r = (id: string, by: string) => ({ requestId: id, depositNumber: `FD0000000${id}`, customerNumber: "CU26-0000002",
      memberName: "Member Load2", principal: "10000.00", maturityDate: "2026-12-29", reason: "Member needs school fees",
      status: "REQUESTED", requestedBy: by, requestedAt: "2026-11-29T08:00:00Z",
      quoteToday: { nights: 1, ratePct: "6.00", interest: "1.64", tax: "0.25", netInterest: "1.39", total: "10001.39" } });
    const { api, calls } = fakeApi({
      [`GET ${F}/products`]: () => [],
      [`GET ${F}/early-withdrawals`]: () => [r("1", "user:teller-1"), r("2", "user:bm-1")],
      [`GET ${F}/portfolio?days=30`]: () => ({ businessDate: "2026-11-29", active: 2, principal: "7000.00", accruedInterest: "2.30", maturingSoon: [] }),
      [`POST ${F}/early-withdrawals/1/approve`]: () => ({ ...r("1", "user:teller-1"), status: "APPROVED" }),
    });
    renderAt("/fixed-deposits", session("bm-1", "BRANCH_MANAGER"), api);
    expect(await screen.findAllByRole("button", { name: "Approve and pay" })).toHaveLength(1);
    expect(screen.getByText(/Your own request/)).toBeTruthy();
    expect(await screen.findByText("Principal held")).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Approve and pay" }));
    await waitFor(() => expect(calls.filter((c) => c.method === "POST").map((c) => c.path)).toEqual([`${F}/early-withdrawals/1/approve`]));
  });

  it("lets finance create a fixed deposit product", async () => {
    const F = "/api/v1/fixed-deposits";
    let products: unknown[] = [];
    const { api, calls } = fakeApi({
      [`GET ${F}/products`]: () => products,
      [`GET ${F}/portfolio?days=30`]: () => ({ businessDate: "2026-11-28", active: 0, principal: "0.00", accruedInterest: "0.00", maturingSoon: [] }),
      [`PUT ${F}/products/FD-12M`]: () => {
        products = [{ productCode: "FD-12M", name: "Twelve months", currency: "KES", termMonths: 12, ratePct: "10.00",
          earlyRatePct: "4.00", earlyWithdrawalAllowed: true, minAmount: "1000.00", taxRatePct: "15.00", status: "ACTIVE", activeDeposits: 0 }];
        return products[0];
      },
    });
    renderAt("/fixed-deposits", session("fin-1", "FINANCE"), api);
    expect(await screen.findByText("No fixed deposit products yet.")).toBeTruthy();
    expect(screen.queryByRole("heading", { name: "Early withdrawals" })).toBeNull();
    await userEvent.type(screen.getByLabelText("Product code"), "fd-12m");
    await userEvent.type(screen.getByLabelText("Name"), "Twelve months");
    await userEvent.type(screen.getByLabelText("Annual rate (%)"), "10");
    await userEvent.clear(screen.getByLabelText("Rate if withdrawn early (%)"));
    await userEvent.type(screen.getByLabelText("Rate if withdrawn early (%)"), "4");
    await userEvent.type(screen.getByLabelText("Deposits account (liability)"), "2600-FIXED-DEPOSITS");
    await userEvent.type(screen.getByLabelText("Interest payable (liability)"), "2610-FD-INTEREST-PAYABLE");
    await userEvent.type(screen.getByLabelText("Interest expense"), "5600-FD-INTEREST");
    await userEvent.type(screen.getByLabelText("Withholding tax payable (liability)"), "2620-WHT-FD-INTEREST");
    await userEvent.click(screen.getByRole("button", { name: "Save product" }));
    expect(await screen.findByText("Twelve months")).toBeTruthy();
    const body = calls.find((c) => c.method === "PUT")?.body as Record<string, unknown>;
    expect(body).toMatchObject({ name: "Twelve months", termMonths: 12, ratePct: "10", earlyRatePct: "4", minAmount: "1000",
      taxRatePct: "15", principalAccount: "2600-FIXED-DEPOSITS", status: "ACTIVE", earlyWithdrawalAllowed: true });
    expect(body.maxAmount).toBeUndefined();
  });

  it("shows what stops a member leaving and lets an officer ask for an exit", async () => {
    const X = "/api/v1/member-exits";
    const position = (n: string, blockers: string[]) => ({ customerNumber: n, memberName: "Member Leaver", memberStatus: "ACTIVE", blockers,
      accounts: [{ accountNumber: "0100000009", balance: "20000.00", interestGross: "6.58", interestTax: "0.99", refund: "20005.59" }],
      refundToday: "20005.59" });
    const { api, calls } = fakeApi({
      [`GET ${X}/settings`]: () => ({ noticeDays: 60, refundsPayableAccount: "2450-MEMBER-REFUNDS" }),
      [`GET ${X}`]: () => [],
      [`GET ${X}/members/CU26-0000001`]: () => position("CU26-0000001", ["1 loan(s) not yet repaid"]),
      [`GET ${X}/members/CU26-0009801`]: () => position("CU26-0009801", []),
      [`POST ${X}`]: () => ({ exitId: "e-1", customerNumber: "CU26-0009801", status: "REQUESTED", earliestExitDate: "2027-01-27" }),
    });
    renderAt("/member-exits", session("lo-1", "LOAN_OFFICER"), api);
    await userEvent.type(await screen.findByLabelText("Member number"), "CU26-0000001");
    await userEvent.click(screen.getByRole("button", { name: "Show position" }));
    expect(await screen.findByText("1 loan(s) not yet repaid")).toBeTruthy();
    await userEvent.clear(screen.getByLabelText("Member number"));
    await userEvent.type(screen.getByLabelText("Member number"), "cu26-0009801");
    await userEvent.click(screen.getByRole("button", { name: "Show position" }));
    expect(await screen.findByText("Nothing outstanding.")).toBeTruthy();
    expect(screen.getAllByText(/20,?005\.59/).length).toBeGreaterThan(0);
    await userEvent.type(screen.getByLabelText(/^Reason the member gives/), "Relocating abroad for work");
    await userEvent.click(screen.getByRole("button", { name: "Ask to leave" }));
    expect(await screen.findByText(/CU26-0009801 asked to leave; the notice period ends 2027-01-27/)).toBeTruthy();
    expect(calls.find((c) => c.method === "POST")?.body).toMatchObject({ customerNumber: "CU26-0009801", reason: "Relocating abroad for work" });
    expect(screen.queryByRole("button", { name: "Save exit settings" })).toBeNull();
  });

  it("lets a branch manager approve a clear exit but not their own or a blocked one", async () => {
    const X = "/api/v1/member-exits";
    const e = (id: string, by: string, blockers: string[]) => ({ exitId: id, customerNumber: `CU26-000000${id}`, memberName: "Member",
      reason: "Relocating abroad for work", requestedOn: "2026-11-28", noticeDays: 2, earliestExitDate: "2026-11-30", status: "REQUESTED",
      requestedBy: by, requestedAt: "2026-11-28T08:00:00Z", blockers, accounts: [] });
    const { api, calls } = fakeApi({
      [`GET ${X}/settings`]: () => ({ noticeDays: 2, refundsPayableAccount: "2450-MEMBER-REFUNDS" }),
      [`GET ${X}`]: () => [e("1", "user:lo-1", []), e("2", "user:bm-1", []), e("3", "user:lo-1", ["1 loan(s) not yet repaid"])],
      [`POST ${X}/1/approve`]: () => ({ ...e("1", "user:lo-1", []), status: "APPROVED" }),
    });
    renderAt("/member-exits", session("bm-1", "BRANCH_MANAGER"), api);
    const approve = await screen.findAllByRole("button", { name: "Approve exit" });
    expect(approve).toHaveLength(2);
    expect((approve[1] as HTMLButtonElement).disabled).toBe(true);
    expect(screen.getByText(/Your own request/)).toBeTruthy();
    await userEvent.click(approve[0]!);
    await waitFor(() => expect(calls.filter((c) => c.method === "POST").map((c) => c.path)).toEqual([`${X}/1/approve`]));
  });

  it("lets finance record a refund and another person approve a recorded one", async () => {
    const X = "/api/v1/member-exits";
    const e = (id: string, payment: unknown) => ({ exitId: id, customerNumber: `CU26-000000${id}`, memberName: "Member",
      reason: "Relocating abroad for work", earliestExitDate: "2026-11-30", status: "APPROVED", requestedBy: "user:lo-1",
      requestedAt: "2026-11-28T08:00:00Z", decidedBy: "user:bm-1", refundTotal: "20005.59", blockers: [], accounts: [], payment });
    const { api, calls } = fakeApi({
      [`GET ${X}/settings`]: () => ({ noticeDays: 2, refundsPayableAccount: "2450-MEMBER-REFUNDS" }),
      [`GET ${X}`]: () => [e("1", null), e("2", { paymentId: "p-2", amount: "20005.59", method: "CHEQUE", paidFrom: "1020-BANK",
        reference: "CHQ 88", status: "REQUESTED", requestedBy: "user:fin-2" })],
      [`POST ${X}/1/refund-payments`]: () => e("1", { paymentId: "p-1", status: "REQUESTED", requestedBy: "user:fin-1" }),
      [`POST ${X}/refund-payments/p-2/approve`]: () => e("2", { paymentId: "p-2", status: "APPROVED" }),
    });
    renderAt("/member-exits", session("fin-1", "FINANCE"), api);
    await userEvent.type(await screen.findByLabelText("Paid from account"), "1020-BANK");
    await userEvent.type(screen.getByLabelText("Payment reference"), "EFT-0001");
    await userEvent.click(screen.getByRole("button", { name: "Record refund paid" }));
    await userEvent.click(screen.getByRole("button", { name: "Approve payment" }));
    await waitFor(() => expect(calls.filter((c) => c.method === "POST").map((c) => c.path))
      .toEqual([`${X}/1/refund-payments`, `${X}/refund-payments/p-2/approve`]));
    expect(calls.find((c) => c.path === `${X}/1/refund-payments`)?.body).toMatchObject({ method: "BANK_TRANSFER", paidFromAccount: "1020-BANK",
      reference: "EFT-0001" });
    expect(screen.getByRole("button", { name: "Save exit settings" })).toBeTruthy();
  });

  it("shows an application's limit and lets the officer add and withdraw guarantors", async () => {
    const L = "/api/v1/lending";
    const app = { applicationId: "app-1", customerRef: "CU26-0000001", productCode: "BIASHARA", branchCode: "NBO01", principal: "10000.00",
      currency: "KES", termMonths: 12, firstDueDate: "2026-12-28", purpose: "Restock the shop", status: "SUBMITTED",
      submittedBy: "user:lo-1", submittedAt: "2026-11-28T08:00:00Z" };
    const limit = { customerNumber: "CU26-0000001", productCode: "BIASHARA", ruleApplies: true, savings: "8919.00", pledgedForOthers: "0.00",
      shares: "0.00", outstanding: "12000.00", ownCover: "8919.00", savingsMultiple: "3.00", limit: "14757.00", guaranteesRequired: true };
    const g = { guaranteeId: "g-1", applicationId: "app-1", borrowerNumber: "CU26-0000001", guarantorNumber: "CU26-0000002",
      guarantorName: "Member Load2", accountNumber: "0100000002", amount: "1000.00", consentReference: "Form G-1", status: "PLEDGED",
      pledgedBy: "user:lo-1", pledgedAt: "2026-11-28T09:00:00Z", applicationStatus: "SUBMITTED" };
    let guarantees: unknown[] = [g];
    const { api, calls } = fakeApi({
      [`GET ${L}/applications/app-1`]: () => app,
      [`GET ${L}/applications/app-1/cover`]: () => ({ applicationId: "app-1", borrowerNumber: "CU26-0000001", principal: "10000.00", limit,
        guaranteeNeeded: "1081.00", pledged: guarantees.length ? "1000.00" : "0.00", withinLimit: true, covered: false, guarantees }),
      [`POST ${L}/applications/app-1/guarantees`]: () => ({}),
      [`POST ${L}/guarantees/g-1/withdraw`]: () => {
        guarantees = [];
        return {};
      },
    });
    renderAt("/applications/app-1", session("lo-1", "LOAN_OFFICER"), api);
    expect(await screen.findByText("Limit and guarantors")).toBeTruthy();
    expect(screen.getByText(/3.00 x own cover, less/)).toBeTruthy();
    expect(screen.getByText("not yet covered")).toBeTruthy();
    await userEvent.type(screen.getByLabelText("Reason to withdraw CU26-0000002's pledge"), "Guarantor will pledge more");
    await userEvent.click(screen.getByRole("button", { name: "Withdraw pledge" }));
    expect(await screen.findByText("No guarantors yet.")).toBeTruthy();
    await userEvent.type(screen.getByLabelText("Guarantor member number"), "cu26-0000002");
    await userEvent.type(screen.getByLabelText("Guarantor's savings account"), "0100000002");
    await userEvent.type(screen.getByLabelText("Amount guaranteed"), "1200");
    await userEvent.type(screen.getByLabelText("Signed consent reference"), "Form G-2");
    await userEvent.click(screen.getByRole("button", { name: "Pledge guarantee" }));
    await waitFor(() => expect(calls.find((c) => c.path === `${L}/applications/app-1/guarantees`)?.body).toMatchObject({
      guarantorNumber: "CU26-0000002", accountNumber: "0100000002", amount: "1200", consentReference: "Form G-2" }));
    expect(calls.find((c) => c.path === `${L}/guarantees/g-1/withdraw`)?.body).toMatchObject({ reason: "Guarantor will pledge more" });
  });

  it("lets finance set a product's loan limit, and shows it read-only to an officer", async () => {
    const L = "/api/v1/lending";
    const rules = [{ productCode: "BIASHARA", productName: "Business loan", includeShares: false, deductOutstanding: false,
      guaranteesRequired: false }];
    const fin = fakeApi({
      [`GET ${L}/limit-rules`]: () => rules,
      [`PUT ${L}/limit-rules/BIASHARA`]: () => ({ ...rules[0], savingsMultiple: "3.00" }),
    });
    renderAt("/loan-limits", session("fin-1", "FINANCE"), fin.api);
    await userEvent.click(await screen.findByLabelText("Require guarantees for BIASHARA"));
    await userEvent.click(screen.getByRole("button", { name: "Set limit" }));
    await waitFor(() => expect(fin.calls.find((c) => c.method === "PUT")?.body).toEqual({ savingsMultiple: "3.00", includeShares: true,
      deductOutstanding: true, guaranteesRequired: true }));
    cleanup();
    const officer = fakeApi({ [`GET ${L}/limit-rules`]: () => [{ ...rules[0], savingsMultiple: "3.00", guaranteesRequired: true }] });
    renderAt("/loan-limits", session("lo-1", "LOAN_OFFICER"), officer.api);
    expect(await screen.findByText("3.00 x")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Save" })).toBeNull();
  });

  it("shows a past-due loan's guarantors and lets an officer ask to call on them", async () => {
    const L = "/api/v1/lending";
    const line = (id: string, n: string, pledged: string, locked: string) => ({ guaranteeId: id, guarantorNumber: n, guarantorName: `Member ${n}`,
      accountNumber: "0100000002", pledged, locked, recovered: "0.00", status: "PLEDGED" });
    const position = { loanNumber: "LN26-0000003", borrowerNumber: "CU26-0000003", loanStatus: "ACTIVE", daysPastDue: 58, minDaysPastDue: 30,
      owed: "11520.00", locked: "6000.00", callable: "6000.00", callAllowed: true,
      guarantees: [line("g-2", "CU26-0000002", "4000.00", "4000.00"), line("g-6", "CU26-0000006", "2000.00", "2000.00")] };
    let requested: unknown[] = [];
    const { api, calls } = fakeApi({
      [`GET ${L}/loans/LN26-0000003/schedule`]: () => ({ loanNumber: "LN26-0000003", status: "ACTIVE", installments: [] }),
      [`GET ${L}/loans/LN26-0000003/settlement`]: () => ({ loanNumber: "LN26-0000003", status: "ACTIVE", canSettle: false,
        businessDate: "2026-11-29", currency: "KES", principal: "12000.00", interest: "0.00", penalty: "0.00", payoff: "12000.00",
        interestWaived: "0.00", creditHeld: "0.00", stillToPay: "12000.00" }),
      [`GET ${L}/loans/LN26-0000003/reschedules`]: () => [],
      [`GET ${L}/loans/LN26-0000003/guarantees`]: () => position,
      [`GET ${L}/guarantor-calls`]: () => requested,
      [`POST ${L}/loans/LN26-0000003/guarantor-calls`]: () => {
        requested = [{ callId: "c-1", loanNumber: "LN26-0000003", borrowerNumber: "CU26-0000003", daysPastDue: 58, amount: "1000.00",
          reason: "Borrower has stopped paying", status: "REQUESTED", requestedBy: "user:lo-1", requestedAt: "2026-11-29T08:00:00Z",
          lines: [{ guaranteeId: "g-2", guarantorNumber: "CU26-0000002", guarantorName: "Member", accountNumber: "0100000002",
            amount: "666.67", applied: false }] }];
        return requested[0];
      },
    });
    renderAt("/loans/LN26-0000003", session("lo-1", "LOAN_OFFICER"), api);
    expect(await screen.findByRole("heading", { name: "Guarantors" })).toBeTruthy();
    expect(screen.getByText("Can be called").nextSibling?.textContent).toContain("6,000.00");
    await userEvent.type(screen.getByLabelText("Amount"), "1000");
    await userEvent.type(screen.getByLabelText("Reason"), "Borrower has stopped paying");
    await userEvent.click(screen.getByRole("button", { name: "Ask for approval" }));
    await waitFor(() => expect(calls.find((c) => c.path === `${L}/loans/LN26-0000003/guarantor-calls`)?.body).toMatchObject({
      amount: "1000", reason: "Borrower has stopped paying", idempotencyKey: expect.any(String) }));
    expect(await screen.findByText(/666.67/)).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Ask for approval" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Approve and recover" })).toBeNull();
  });

  it("lets a branch manager approve a guarantor call and finance set guarantor calls up", async () => {
    const L = "/api/v1/lending";
    const call = (id: string, by: string) => ({ callId: id, loanNumber: "LN26-0000003", borrowerNumber: "CU26-0000003", daysPastDue: 58,
      amount: "1000.00", reason: "Borrower has stopped paying", status: "REQUESTED", requestedBy: by, requestedAt: "2026-11-29T08:00:00Z",
      lines: [] });
    const settings = { recoveryClearingAccount: "1190-GUARANTOR-RECOVERIES", minDaysPastDue: 90, releaseAsRepaid: false,
      updatedBy: "user:fin-1", updatedAt: "2026-11-28T08:00:00Z" };
    const bm = fakeApi({
      [`GET ${L}/guarantee-settings`]: () => settings,
      [`GET ${L}/guarantor-calls?status=REQUESTED`]: () => [call("c-1", "user:lo-1"), call("c-2", "user:bm-1")],
      [`POST ${L}/guarantor-calls/c-1/approve`]: () => ({ ...call("c-1", "user:lo-1"), status: "APPROVED" }),
    });
    renderAt("/guarantor-calls", session("bm-1", "BRANCH_MANAGER"), bm.api);
    const buttons = await screen.findAllByRole("button", { name: "Approve and recover" });
    expect(buttons).toHaveLength(1);
    expect(screen.getByText("Your own request - a colleague must decide.")).toBeTruthy();
    await userEvent.click(buttons[0]!);
    await waitFor(() => expect(bm.calls.some((c) => c.path === `${L}/guarantor-calls/c-1/approve`)).toBe(true));
    expect(screen.queryByRole("button", { name: "Save" })).toBeNull();
    cleanup();
    const fin = fakeApi({
      [`GET ${L}/guarantee-settings`]: () => settings,
      [`GET ${L}/guarantor-calls?status=REQUESTED`]: () => [],
      [`PUT ${L}/guarantee-settings`]: (body) => ({ ...settings, ...(body as object) }),
    });
    renderAt("/guarantor-calls", session("fin-1", "FINANCE"), fin.api);
    const days = await screen.findByLabelText("Call guarantors from (days past due)");
    await userEvent.clear(days);
    await userEvent.type(days, "60");
    await userEvent.click(screen.getByLabelText("Release guarantees as loans are repaid"));
    await userEvent.click(screen.getByRole("button", { name: "Save" }));
    await waitFor(() => expect(fin.calls.find((c) => c.method === "PUT")?.body).toEqual({
      recoveryClearingAccount: "1190-GUARANTOR-RECOVERIES", minDaysPastDue: 60, releaseAsRepaid: true }));
  });

  it("lists PIN requests for a supervisor, who cannot approve their own", async () => {
    const setup = (id: string, by: string, name: string) => ({ setupId: id, customerNumber: `CU26-000000${id.slice(-1)}`, customerName: name,
      kind: "FIRST", reason: "ID sighted, member present", status: "REQUESTED", requestedBy: by, requestedAt: "2026-11-29T08:00:00Z" });
    const { api, calls } = fakeApi({
      "GET /api/v1/member-pin-setups": () => [setup("s-4", "user:teller-1", "Akinyi Odhiambo"), setup("s-5", "user:sup-1", "Mutua Kioko")],
      "POST /api/v1/member-pin-setups/s-4/reject": () => ({ ...setup("s-4", "user:teller-1", "Akinyi Odhiambo"), status: "REJECTED" }),
    });
    renderAt("/pin-requests", session("sup-1", "SUPERVISOR"), api);
    expect(await screen.findAllByRole("button", { name: "Approve PIN setup" })).toHaveLength(1);
    const reject = screen.getByRole("button", { name: "Reject" });
    expect((reject as HTMLButtonElement).disabled).toBe(true);
    await userEvent.type(screen.getByLabelText("Note for PIN setup of CU26-0000004"), "Phone number not confirmed");
    await userEvent.click(reject);
    expect(await screen.findByText("PIN setup for Akinyi Odhiambo rejected.")).toBeTruthy();
    expect(calls.find((c) => c.method === "POST")?.body).toEqual({ reason: "Phone number not confirmed" });
  });

  it("shows portfolio at risk by branch, loans in arrears and closed loans holding credit", async () => {
    const { api, calls } = fakeApi({
      "GET /api/v1/reports/portfolio-at-risk": () => ({ asOf: "2026-11-30",
        branches: [{ branchCode: "NBO01", currency: "KES", loans: 1, portfolio: "10000.00", atRisk1: "10000.00", atRisk30: "0.00",
          atRisk90: "0.00", par1: "100.00", par30: "0.00", par90: "0.00" }],
        loansInArrears: [{ loanNumber: "LN-B00001", branchCode: "NBO01", daysPastDue: 6, bucket: "DPD_1_30", classification: "WATCH",
          arrearsAmount: "5300.00", outstandingPrincipal: "10000.00" }],
        closedWithCredit: [{ loanNumber: "LN-B00002", branchCode: "NBO01", closedOn: "2026-11-29", creditBalance: "40.00" }] }),
      "GET /api/v1/reports/portfolio-at-risk?asOf=2026-11-29": () => ({ asOf: "2026-11-29", branches: [], loansInArrears: [], closedWithCredit: [] }),
    });
    renderAt("/portfolio", session("manager-1", "BRANCH_MANAGER"), api);
    expect(await screen.findByText("By branch, as of 2026-11-30")).toBeTruthy();
    expect(screen.getByText("100.00%")).toBeTruthy();
    expect(screen.getByText("LN-B00001")).toBeTruthy();
    expect(screen.getByText("LN-B00002")).toBeTruthy();
    fireEvent.change(screen.getByLabelText("As of"), { target: { value: "2026-11-29" } });
    await userEvent.click(screen.getByRole("button", { name: "Show" }));
    expect(await screen.findByText("No loan is in arrears.")).toBeTruthy();
    expect(calls.some((c) => c.path.endsWith("asOf=2026-11-29"))).toBe(true);
  });

  it("lets a supervisor approve another person's write-off but not their own", async () => {
    const base = { currency: "KES", status: "PENDING", daysPastDue: 185, principalOutstanding: "6000.00",
      interestOutstanding: "240.00", penaltyOutstanding: "0.00", reason: "Customer unreachable since May", recovered: "0.00" };
    const { api, calls } = fakeApi({
      "GET /api/v1/lending/write-offs?status=PENDING": () => [
        { ...base, writeOffId: "w-1", loanNumber: "LN-X00001", requestedBy: "user:manager-1" },
        { ...base, writeOffId: "w-2", loanNumber: "LN-X00002", requestedBy: "user:sup-1" }],
      "GET /api/v1/lending/write-offs?status=APPROVED": () => [],
      "POST /api/v1/lending/write-offs/w-1/approve": () => ({ ...base, writeOffId: "w-1", loanNumber: "LN-X00001",
        status: "APPROVED", writtenOff: "6240.00" }),
    });
    renderAt("/write-offs", session("sup-1", "SUPERVISOR"), api);
    expect(await screen.findAllByRole("button", { name: "Approve write-off" })).toHaveLength(1);
    expect(screen.queryByRole("button", { name: "Request write-off" })).toBeNull();
    await userEvent.click(screen.getByRole("button", { name: "Approve write-off" }));
    expect((await screen.findByRole("status")).textContent).toContain("LN-X00001 written off: 6240.00 KES");
    expect(calls.filter((c) => c.method === "POST").map((c) => c.path)).toEqual(["/api/v1/lending/write-offs/w-1/approve"]);
  });

  it("shows a balanced trial balance and drills into an account and an entry", async () => {
    const { api } = fakeApi({
      "GET /api/v1/accounting/trial-balance": () => ({ asOf: "2026-12-01",
        accounts: [{ accountCode: "2960-WHT-PAYABLE", name: "Withholding tax payable", accountClass: "LIABILITY", currency: "KES",
          debit: "0.00", credit: "3.71", balance: "3.71" },
          { accountCode: "5300-SAVINGS-INTEREST", name: "Interest on savings", accountClass: "EXPENSE", currency: "KES",
          debit: "3.71", credit: "0.00", balance: "3.71" }],
        totals: [{ currency: "KES", debit: "3.71", credit: "3.71", difference: "0.00", balanced: true }] }),
      "GET /api/v1/accounting/gl-accounts/2960-WHT-PAYABLE/activity?from=2026-12-01&to=2026-12-01": () => ({
        account: { accountCode: "2960-WHT-PAYABLE", name: "Withholding tax payable", accountClass: "LIABILITY" },
        from: "2026-12-01", to: "2026-12-01", openingBalance: "0.00", totalDebit: "0.00", totalCredit: "3.71", closingBalance: "3.71",
        lines: [{ businessDate: "2026-11-30", entryId: "e-1", source: "EOD", reference: "savings-interest:x:2026-11-30",
          branchCode: "NBO01", credit: "3.71", balance: "3.71" }], truncated: false }),
      "GET /api/v1/accounting/journal-entries/e-1": () => ({ entryId: "e-1", businessDate: "2026-11-30", source: "EOD",
        reference: "savings-interest:x:2026-11-30", actor: "user:ops-b", lines: [
          { lineNo: 1, accountCode: "2120-INTEREST-PAYABLE", accountName: "Payable", side: "DEBIT", amount: "24.00", branchCode: "NBO01" },
          { lineNo: 2, accountCode: "2110-SAVINGS-CONTROL", accountName: "Savings", side: "CREDIT", amount: "20.40", branchCode: "NBO01", depositAccount: "2000000014" },
          { lineNo: 3, accountCode: "2960-WHT-PAYABLE", accountName: "WHT", side: "CREDIT", amount: "3.60", branchCode: "NBO01" }] }),
    });
    renderAt("/ledger", session("fin-1", "FINANCE"), api);
    expect((await screen.findByRole("status")).textContent).toContain("KES: debits 3.71, credits 3.71 - balanced.");
    await userEvent.click(screen.getByRole("link", { name: "2960-WHT-PAYABLE" }));
    expect(await screen.findByText("savings-interest:x:2026-11-30")).toBeTruthy();
    await userEvent.click(screen.getByRole("link", { name: "savings-interest:x:2026-11-30" }));
    expect(await screen.findByText("2000000014")).toBeTruthy();
    const nav = screen.getByRole("navigation", { name: "Main" });
    expect(within(nav).getAllByRole("link").map((a) => a.textContent)).toEqual(["Worklist", "Loan limits", "Guarantor calls", "Member shares", "Fixed deposits", "Savings rates", "Members leaving", "Account closures", "Credit refunds", "Reschedules", "General ledger", "Prudential returns",
      "SASRA returns", "Insiders and contingencies", "Statement forms", "M-Pesa statements", "B2C float", "Provisioning", "Year-end close", "Appropriations", "Dividends", "Cash orders"]);
  });

  it("flags control accounts that do not match their records", async () => {
    const { api } = fakeApi({
      "GET /api/v1/accounting/reconciliation": () => ({ recorded: false, checkedAt: "2026-12-01T09:00:00+03:00", differences: 1,
        results: [
          { checkCode: "LOAN_PRINCIPAL", accountCode: "1200-LOANS-PRINCIPAL", currency: "KES", ledgerBalance: "500.00",
            subledgerBalance: "0.00", difference: "500.00", items: 2, reconciled: false },
          { checkCode: "SAVINGS_CONTROL", accountCode: "2110-SAVINGS-CONTROL", currency: "KES", ledgerBalance: "41754.96",
            subledgerBalance: "41754.96", difference: "0.00", items: 3, reconciled: true }] }),
    });
    renderAt("/ledger/reconciliation", session("fin-1", "FINANCE"), api);
    expect((await screen.findByRole("status")).textContent).toContain("1 control account(s) do not match");
    expect(screen.getByText("Loan principal")).toBeTruthy();
    expect(screen.getAllByText("500.00")).toHaveLength(2);
  });

  it("proposes a balanced manual journal and keeps the proposer from posting it", async () => {
    const journal = { journalId: "j-1", businessDate: "2026-12-01", narrative: "Reclassify a fee booked to clearing", status: "PENDING",
      requestedBy: "user:fin-1", totalDebit: "250.00", lines: [
        { lineNo: 1, accountCode: "1120-MPESA-C2B-CLEARING", side: "DEBIT", amount: "250.00", branchCode: "NBO01" },
        { lineNo: 2, accountCode: "4200-FEE-WITHDRAWAL", side: "CREDIT", amount: "250.00", branchCode: "NBO01" }] };
    const { api, calls } = fakeApi({
      "GET /api/v1/accounting/manual-journals?status=PENDING": () => [journal],
      "GET /api/v1/accounting/manual-journals?status=POSTED": () => [],
      "POST /api/v1/accounting/manual-journals": () => journal,
    });
    renderAt("/ledger/journals", session("fin-1", "FINANCE"), api);
    expect(await screen.findByText("Your own request - a colleague must decide.")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Post journal" })).toBeNull();
    await userEvent.type(screen.getByLabelText("Narrative"), "Reclassify a fee booked to clearing");
    await userEvent.type(screen.getByLabelText("Account 1"), "1120-MPESA-C2B-CLEARING");
    await userEvent.type(screen.getByLabelText("Amount 1"), "250");
    await userEvent.type(screen.getByLabelText("Branch 1"), "NBO01");
    await userEvent.type(screen.getByLabelText("Account 2"), "4200-FEE-WITHDRAWAL");
    await userEvent.type(screen.getByLabelText("Amount 2"), "200");
    await userEvent.type(screen.getByLabelText("Branch 2"), "NBO01");
    const propose = screen.getByRole("button", { name: "Propose journal" });
    expect((propose as HTMLButtonElement).disabled).toBe(true);
    expect(screen.getByText(/out by 50.00/)).toBeTruthy();
    await userEvent.clear(screen.getByLabelText("Amount 2"));
    await userEvent.type(screen.getByLabelText("Amount 2"), "250");
    await userEvent.type(screen.getByLabelText("Reverse on (optional)"), "2026-12-02");
    await userEvent.click(propose);
    expect((await screen.findByRole("status")).textContent).toContain("Journal for 250.00 proposed");
    expect(calls.find((c) => c.method === "POST")?.body).toMatchObject({ reverseOn: "2026-12-02" });
    expect(calls.find((c) => c.method === "POST")?.body).toMatchObject({ narrative: "Reclassify a fee booked to clearing",
      lines: [{ accountCode: "1120-MPESA-C2B-CLEARING", side: "DEBIT", amount: "250" }, { accountCode: "4200-FEE-WITHDRAWAL", side: "CREDIT", amount: "250" }] });
  });

  it("shows the income statement and a balance sheet that balances, with CSV downloads", async () => {
    const { api } = fakeApi({
      "GET /api/v1/accounting/income-statement": () => ({ from: "2026-11-01", to: "2026-11-30",
        income: [{ accountCode: "4000-INTEREST-INCOME", name: "Interest income", accountClass: "INCOME", currency: "KES", amount: "390.00" }],
        expenses: [{ accountCode: "5300-SAVINGS-INTEREST", name: "Interest on savings", accountClass: "EXPENSE", currency: "KES", amount: "24.74" }],
        totals: [{ currency: "KES", totalIncome: "390.00", totalExpenses: "24.74", netProfit: "365.26" }] }),
      "GET /api/v1/accounting/balance-sheet": () => ({ asOf: "2026-12-01",
        assets: [{ accountCode: "1200-LOANS-PRINCIPAL", name: "Loans", accountClass: "ASSET", currency: "KES", amount: "1000.00" }],
        liabilities: [{ accountCode: "2110-SAVINGS-CONTROL", name: "Savings", accountClass: "LIABILITY", currency: "KES", amount: "634.74" }],
        equity: [], totals: [{ currency: "KES", totalAssets: "1000.00", totalLiabilities: "634.74", totalEquity: "0.00",
          unclosedEarnings: "365.26", liabilitiesAndEquity: "1000.00", balanced: true }] }),
    });
    renderAt("/ledger/statements", session("fin-1", "FINANCE"), api);
    const statuses = await screen.findAllByRole("status");
    expect(statuses.map((s) => s.textContent).join(" ")).toMatch(/net profit 365.26.*balances\./s);
    expect(screen.getAllByRole("button", { name: "Download CSV" })).toHaveLength(2);
  });

  it("shows the audit trail with refused actions highlighted and the chain status", async () => {
    const { api } = fakeApi({
      "GET /api/v1/audit/staff-actions": () => [
        { chainNo: 2, occurredAt: "2026-11-20T09:02:00+03:00", actor: "user:teller-1", roles: "TELLER", method: "POST",
          route: "/api/v1/lending/write-offs/{writeOffId}/approve", path: "/api/v1/lending/write-offs/x/approve", status: 403,
          durationMs: 3, requestId: "r-2" },
        { chainNo: 1, occurredAt: "2026-11-20T09:01:00+03:00", actor: "user:officer-1", roles: "LOAN_OFFICER", method: "GET",
          route: "/api/v1/customers", path: "/api/v1/customers", query: "q=***", status: 200, durationMs: 5, requestId: "r-1" }],
      "GET /api/v1/audit/staff-actions/verify": () => ({ intact: false, firstBrokenChainNo: 2, rows: 2 }),
    });
    renderAt("/audit", session("sup-1", "SUPERVISOR"), api);
    expect((await screen.findByRole("status")).textContent).toContain("Trail broken at record 2");
    expect(await screen.findByText("/api/v1/customers?q=***")).toBeTruthy();
    expect(screen.getByText("403").closest("tr")?.className).toBe("attention");
  });

  it("downloads a PDF statement for the period shown and lists it in the register", async () => {
    const account = { accountNumber: "2000000030", customerNumber: "CU26-0000003", customerName: "Wanjiru Kamau",
      productName: "Savings", currency: "KES", status: "ACTIVE", ledgerBalance: "5000.00", heldAmount: "0.00",
      availableBalance: "5000.00" };
    const issue = { reference: "ST-ABCDEFGH23", accountNumber: "2000000030", customerNumber: "CU26-0000003",
      customerName: "Wanjiru Kamau", currency: "KES", from: "2026-11-01", to: "2026-11-30", openingBalance: "0.00",
      totalDebits: "0.00", totalCredits: "5000.00", closingBalance: "5000.00", lines: 1, pages: 1, channel: "STAFF",
      issuedBy: "user:teller-1", issuedAt: "2026-12-12T08:00:00Z" };
    let issued = false;
    const { api, calls } = fakeApi({
      "GET /api/v1/savings/accounts/2000000030": () => account,
      "GET /api/v1/savings/accounts/2000000030/statement": () => ({ from: "2026-11-12", to: "2026-12-12", currency: "KES",
        openingBalance: "0.00", closingBalance: "5000.00", totalDebits: "0.00", totalCredits: "5000.00", lines: [] }),
      "GET /api/v1/savings/accounts/2000000030/statement?from=2026-11-01&to=2026-11-30": () => ({ from: "2026-11-01",
        to: "2026-11-30", currency: "KES", openingBalance: "0.00", closingBalance: "5000.00", totalDebits: "0.00",
        totalCredits: "5000.00", lines: [] }),
      "GET /api/v1/savings/accounts/2000000030/statements": () => (issued ? [issue] : []),
      "GET /api/v1/savings/accounts/2000000030/statement.pdf?from=2026-11-01&to=2026-11-30": () => {
        issued = true;
        return { blob: new Blob(["%PDF-1.7"]), filename: "statement.pdf", reference: "ST-ABCDEFGH23" };
      },
      "GET /api/v1/savings/accounts/2000000030/closure-quote": () => ({ accountNumber: "2000000030", currency: "KES",
        balance: "5000.00", interestGross: "0.00", interestTax: "0.00", payout: "5000.00", blockers: [], payoutAccounts: [] }),
    });
    renderAt("/accounts/2000000030", session("teller-1", "TELLER"), api);
    await userEvent.type(await screen.findByLabelText("From"), "2026-11-01");
    await userEvent.type(screen.getByLabelText("To"), "2026-11-30");
    await userEvent.click(screen.getByRole("button", { name: "Show" }));
    await userEvent.click(screen.getByRole("button", { name: /download pdf statement/i }));
    expect((await screen.findByRole("status")).textContent).toMatch(/ST-ABCDEFGH23 issued/);
    expect(await screen.findByText(/PDF statements issued for this account \(1\)/)).toBeTruthy();
    expect(calls.some((c) => c.path.includes("statement.pdf?from=2026-11-01&to=2026-11-30"))).toBe(true);
  });

  it("checks an uploaded statement against the register and says when it does not match", async () => {
    const issue = { reference: "ST-ABCDEFGH23", accountNumber: "2000000030", customerNumber: "CU26-0000003",
      customerName: "Wanjiru Kamau", currency: "KES", from: "2026-11-01", to: "2026-11-30", openingBalance: "0.00",
      totalDebits: "0.00", totalCredits: "5000.00", closingBalance: "5000.00", lines: 1, pages: 1, channel: "STAFF",
      issuedBy: "user:teller-1", issuedAt: "2026-12-12T08:00:00Z" };
    let genuine = true;
    const { api, calls } = fakeApi({
      "POST /api/v1/savings/statements/verify": () => {
        if (genuine) return issue;
        throw new ApiError({ status: 404, title: "Not Found",
          detail: "this file does not match any statement we issued; it may have been altered" });
      },
      "GET /api/v1/savings/statements/ST-ABCDEFGH23": () => issue,
    });
    renderAt("/statements/check", session("bm-1", "BRANCH_MANAGER"), api);
    const pdf = new File(["%PDF-1.7"], "statement.pdf", { type: "application/pdf" });
    await userEvent.upload(await screen.findByLabelText("Statement PDF"), pdf);
    await userEvent.click(screen.getByRole("button", { name: "Check file" }));
    expect(await screen.findByText(/Genuine: this file matches the register/)).toBeTruthy();
    expect(screen.getByText("KES 5,000.00", { selector: "strong *, strong" })).toBeTruthy();
    expect(calls.find((c) => c.method === "POST")?.body).toBe(pdf);

    genuine = false;
    await userEvent.click(screen.getByRole("button", { name: "Check file" }));
    expect(await screen.findByText(/may have been altered/)).toBeTruthy();
    expect(screen.queryByText(/Genuine/)).toBeNull();

    await userEvent.type(screen.getByLabelText("Reference"), "ST-ABCDEFGH23");
    await userEvent.click(screen.getByRole("button", { name: "Look up" }));
    expect(await screen.findByText("Register entry")).toBeTruthy();
  });

  it("lets finance set the statutory reserve and request an appropriation of a closed year with the statutory share first", async () => {
    const preview = { fiscalYear: 2026, closed: true, netResult: "3350.00", statutoryPct: "20.00", statutoryMinimum: "670.00",
      retainedEarningsAccount: "3100-RETAINED", retainedEarningsBalance: "4050.00", statutoryReserveAccount: "3200-STATUTORY",
      statutoryReserveBalance: "0.00", alreadyAppropriated: false, blockers: [] };
    const { api, calls } = fakeApi({
      "GET /api/v1/accounting/appropriations/settings": () => ({ configured: true, statutoryReserveAccount: "3200-STATUTORY",
        statutoryPct: "20.00", updatedBy: "user:fin-1", updatedAt: "2027-01-02T08:00:00Z" }),
      "PUT /api/v1/accounting/appropriations/settings": () => ({ configured: true, statutoryReserveAccount: "3200-STATUTORY",
        statutoryPct: "25.00", updatedBy: "user:fin-1" }),
      "GET /api/v1/accounting/appropriations": () => [],
      "GET /api/v1/accounting/appropriations/preview?fiscalYear=2026": () => preview,
      "POST /api/v1/accounting/appropriations": (body) => ({ appropriationId: "ap-1", fiscalYear: 2026, status: "REQUESTED",
        retainedEarningsAccount: "3100-RETAINED", total: "1020.00", lines: (body as { lines: unknown[] }).lines }),
    });
    renderAt("/ledger/appropriations", session("fin-1", "FINANCE"), api);
    const pct = await screen.findByLabelText("Share of the net surplus (%)");
    // wait for the saved settings to fill the field, or they can overwrite what is typed
    await waitFor(() => expect((pct as HTMLInputElement).value).toBe("20.00"));
    await userEvent.clear(pct);
    await userEvent.type(pct, "25");
    await userEvent.click(screen.getByRole("button", { name: "Save statutory reserve settings" }));
    expect(await screen.findByText("Statutory reserve settings saved.")).toBeTruthy();
    expect(calls.find((c) => c.method === "PUT")?.body).toEqual({ statutoryReserveAccount: "3200-STATUTORY", statutoryPct: "25" });

    const year = screen.getByLabelText("Financial year");
    await userEvent.clear(year);
    await userEvent.type(year, "2026");
    await userEvent.click(screen.getByRole("button", { name: "Show" }));
    expect(await screen.findByText("At least to the statutory reserve (20.00%)")).toBeTruthy();
    expect((screen.getByLabelText("Amount of line 1") as HTMLInputElement).value).toBe("670.00");
    expect((screen.getByLabelText("Account of line 1") as HTMLInputElement).readOnly).toBe(true);
    await userEvent.click(screen.getByRole("button", { name: "Add a line" }));
    await userEvent.selectOptions(screen.getByLabelText("Purpose of line 2"), "PAYABLE");
    await userEvent.type(screen.getByLabelText("Account of line 2"), "2800-HONORARIA");
    await userEvent.type(screen.getByLabelText("Amount of line 2"), "350.00");
    await userEvent.type(screen.getByLabelText("Narrative of line 2"), "Honoraria");
    expect(screen.getByText("1,020.00")).toBeTruthy();   // exact total of the lines
    await userEvent.type(screen.getByLabelText("Branch the entry is posted in"), "NBO01");
    await userEvent.type(screen.getByLabelText("Resolution (board or general meeting)"), "AGM 2027 resolution 4");
    await userEvent.click(screen.getByRole("button", { name: "Request appropriation of 2026" }));
    expect(await screen.findByText(/Another finance user or a supervisor must approve it/)).toBeTruthy();
    const body = calls.find((c) => c.method === "POST")?.body as Record<string, unknown>;
    expect(body).toMatchObject({ fiscalYear: 2026, branchCode: "NBO01", resolution: "AGM 2027 resolution 4", lines: [
      { purpose: "STATUTORY_RESERVE", accountCode: "3200-STATUTORY", amount: "670.00", narrative: "Statutory reserve 20.00% of 2026 surplus" },
      { purpose: "PAYABLE", accountCode: "2800-HONORARIA", amount: "350.00", narrative: "Honoraria" }] });
  });

  it("lets a supervisor approve a colleague's appropriation but not change the settings", async () => {
    const item = (requestedBy: string) => ({ appropriationId: "ap-1", fiscalYear: 2026, status: "REQUESTED", branchCode: "NBO01",
      retainedEarningsAccount: "3100-RETAINED", total: "1020.00", resolution: "AGM 2027 resolution 4", requestedBy,
      requestedAt: "2027-01-02T08:00:00Z", lines: [{ lineNo: 1, purpose: "STATUTORY_RESERVE", accountCode: "3200-STATUTORY",
        accountName: "Statutory reserve", amount: "670.00", narrative: "Statutory reserve" }] });
    const { api, calls } = fakeApi({
      "GET /api/v1/accounting/appropriations/settings": () => ({ configured: true, statutoryReserveAccount: "3200-STATUTORY", statutoryPct: "20.00" }),
      "GET /api/v1/accounting/appropriations": () => [item("user:fin-1")],
      "POST /api/v1/accounting/appropriations/ap-1/approve": () => ({ ...item("user:fin-1"), status: "POSTED", entryId: "e-1" }),
    });
    renderAt("/ledger/appropriations", session("sup-1", "SUPERVISOR"), api);
    expect(await screen.findByText("Only finance changes these settings.")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Save statutory reserve settings" })).toBeNull();
    expect(screen.getByText(/Statutory reserve: 3200-STATUTORY Statutory reserve 670.00/)).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Approve and post" }));
    await waitFor(() => expect(calls.some((c) => c.path === "/api/v1/accounting/appropriations/ap-1/approve")).toBe(true));
  });

  it("shows Form 3 in the official bands, lets finance prepare a return and lets two other people sign it", async () => {
    const row = (band: number, range: string, depositType: string, accounts: number, amount: string) =>
      ({ band, range, depositType, accounts, amount, amountThousands: String(Math.round(Number(amount) / 1000)) });
    const deposits = { asOf: "2026-11-30", currency: "KES", totalAccounts: 10, totalAmount: "365900.00", totalAmountThousands: "366",
      accruedInterestIncluded: "45.00", notes: ["Amounts include interest accrued and not yet credited (45.00), as the form's footnote asks."],
      rows: [row(1, "Less than 50,000", "NON_WITHDRAWABLE", 0, "0.00"), row(1, "Less than 50,000", "SAVINGS", 7, "172799.00"),
        row(2, "50,000 to 100,000", "SAVINGS", 3, "193101.00")], totals: [], overdrawn: [] };
    const prepared = { submissionId: "s-1", returnCode: "FORM3_DEPOSITS", form: "Form 3", title: "Statement of deposit return",
      periodEnd: "2026-11-30", dueDate: "2026-12-15", status: "PREPARED", sha256: "ab".repeat(32), preparedBy: "user:fin-1",
      preparedAt: "2026-12-02T08:00:00Z", late: false };
    let list: unknown[] = [];
    const { api, calls } = fakeApi({
      "GET /api/v1/regulatory/submissions": () => list,
      "GET /api/v1/regulatory/deposit-products": () => [{ productCode: "SAVP", name: "Member savings", depositType: "SAVINGS" }],
      "PUT /api/v1/regulatory/deposit-products/SAVP": () => ({ productCode: "SAVP", depositType: "NON_WITHDRAWABLE", setBy: "user:fin-1" }),
      "GET /api/v1/regulatory/deposit-return?asOf=2026-11-30": () => deposits,
      "POST /api/v1/regulatory/submissions": () => { list = [prepared]; return prepared; },
    });
    renderAt("/regulatory/returns", session("fin-1", "FINANCE"), api);
    const asOf = await screen.findByLabelText("As at (a closed day, usually a month end)");
    await userEvent.clear(asOf);
    await userEvent.type(asOf, "2026-11-30");
    await userEvent.click(screen.getByRole("button", { name: "Show deposits" }));
    expect(await screen.findByText("Deposits at 2026-11-30 (amounts include accrued interest)")).toBeTruthy();
    expect(screen.getAllByText("Less than 50,000").length).toBe(2);
    expect(screen.getByText("366")).toBeTruthy();
    await userEvent.selectOptions(screen.getByLabelText("Type of deposit for SAVP"), "NON_WITHDRAWABLE");
    await waitFor(() => expect(calls.some((c) => c.method === "PUT")).toBe(true));
    const period = screen.getByLabelText("Period end");
    await userEvent.clear(period);
    await userEvent.type(period, "2026-11-30");
    await userEvent.click(screen.getByRole("button", { name: "Prepare return" }));
    expect(await screen.findByText(/Form 3 for 2026-11-30 prepared \(due 2026-12-15\)/)).toBeTruthy();
    expect(calls.find((c) => c.method === "POST")?.body).toEqual({ returnCode: "FORM3_DEPOSITS", periodEnd: "2026-11-30" });
    // the preparer cannot sign
    expect(await screen.findByText("You prepared it: two other people sign.")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Sign as authorising signatory" })).toBeNull();
  });

  it("lets a supervisor sign a return, and finance record the submission of a certified one", async () => {
    const base = { returnCode: "FORM3_DEPOSITS", form: "Form 3", title: "Statement of deposit return", periodEnd: "2026-11-30",
      dueDate: "2026-12-15", sha256: "cd".repeat(32), preparedBy: "user:fin-1", preparedAt: "2026-12-02T08:00:00Z", late: false };
    const { api, calls } = fakeApi({
      "GET /api/v1/regulatory/submissions": () => [{ ...base, submissionId: "s-1", status: "PREPARED", signatory1: "user:fin-2" },
        { ...base, submissionId: "s-2", returnCode: "FORM1_CAPITAL", form: "Form 1", status: "CERTIFIED", signatory1: "user:fin-2",
          signatory2: "user:sup-1" }],
      "GET /api/v1/regulatory/deposit-products": () => [],
      "POST /api/v1/regulatory/submissions/s-1/sign": () => ({ ...base, submissionId: "s-1", status: "CERTIFIED" }),
    });
    renderAt("/regulatory/returns", session("sup-1", "SUPERVISOR"), api);
    await userEvent.click(await screen.findByRole("button", { name: "Sign as authorising signatory" }));
    await waitFor(() => expect(calls.some((c) => c.path === "/api/v1/regulatory/submissions/s-1/sign")).toBe(true));
    // a supervisor neither prepares nor records the submission
    expect(screen.queryByRole("button", { name: "Prepare return" })).toBeNull();
    expect(screen.queryByLabelText("SASRA reference for Form 1")).toBeNull();

    const fin = fakeApi({
      "GET /api/v1/regulatory/submissions": () => [{ ...base, submissionId: "s-2", returnCode: "FORM1_CAPITAL", form: "Form 1",
        status: "CERTIFIED", signatory1: "user:fin-2", signatory2: "user:sup-1" }],
      "GET /api/v1/regulatory/deposit-products": () => [],
      "POST /api/v1/regulatory/submissions/s-2/submitted": () => ({ ...base, submissionId: "s-2", status: "SUBMITTED" }),
    });
    cleanup();
    renderAt("/regulatory/returns", session("fin-1", "FINANCE"), fin.api);
    await userEvent.type(await screen.findByLabelText("SASRA reference for Form 1"), "SASRA-2026-11-007");
    await userEvent.type(screen.getByLabelText("Date submitted for Form 1"), "2026-12-10");
    await userEvent.click(screen.getByRole("button", { name: "Record submission" }));
    await waitFor(() => expect(fin.calls.find((c) => c.method === "POST")?.body)
      .toEqual({ reference: "SASRA-2026-11-007", submittedOn: "2026-12-10" }));
  });
  it("shows Form 6 with the prior year in KSh '000, and lets finance map an account to a line", async () => {
    const f6 = { form: "Form 6", title: "Statement of financial position", currency: "KES", asOf: "2026-12-31", priorAsOf: "2025-12-31",
      balanced: true, unmapped: [], notes: ["Pre-closing: the year's surplus is shown on line 13.2."],
      rows: [{ ref: "1", label: "Cash and cash equivalents", kind: "GROUP", level: 0, current: "125000.00", prior: "0.00", currentThousands: "125",
        priorThousands: "0", accounts: [] },
        { ref: "13.2", label: "Current year surplus", kind: "COMPUTED", level: 1, current: "4210.50", prior: "0.00", currentThousands: "4",
          priorThousands: "0", accounts: [] }] };
    const mapping = { lines: [{ lineRef: "F6-1.1", form: "FORM6", ref: "1.1", label: "Cash", accountClasses: ["ASSET"], accounts: [] }],
      unmapped: [{ accountCode: "1001-CASH", name: "Cash", accountClass: "ASSET", current: "125000.00" }] };
    const { api, calls } = fakeApi({
      "GET /api/v1/regulatory/forms/financial-position": () => f6,
      "GET /api/v1/regulatory/statement-mapping": () => mapping,
      "PUT /api/v1/regulatory/statement-mapping": () => ({ ...mapping, unmapped: [] }),
    });
    renderAt("/regulatory/forms", session("fin-1", "FINANCE"), api);
    expect(await screen.findByText("Form 6 - Statement of financial position")).toBeTruthy();
    expect(screen.getByText("Current year surplus")).toBeTruthy();
    expect(screen.getByText("125")).toBeTruthy();
    expect(screen.getByText("Prior year (2025-12-31)")).toBeTruthy();
    await userEvent.click(screen.getByRole("link", { name: "Map accounts to the forms" }));
    await userEvent.selectOptions(await screen.findByLabelText("Line for 1001-CASH"), "F6-1.1");
    await userEvent.click(screen.getByRole("button", { name: "Save mapping (1)" }));
    await waitFor(() => expect(calls.find((c) => c.method === "PUT")?.body)
      .toEqual({ changes: [{ accountCode: "1001-CASH", lineRef: "F6-1.1" }] }));
  });
  it("lets finance propose a recurring month-end accrual, another person activate it, and shows what could not be posted", async () => {
    const base = { recurringId: "r-1", narrative: "Monthly audit fee accrual", intervalMonths: 1, dayOfMonth: 31, startDate: "2026-12-12",
      reverseNextDay: true, requestedBy: "user:fin-1", requestedAt: "2026-12-12T08:00:00Z", totalDebit: "5000.00",
      nextOccurrences: ["2026-12-31", "2027-01-31", "2027-02-28"], occurrences: [], lines: [
        { lineNo: 1, accountCode: "5400-AUDIT-FEES", accountName: "Audit fees", side: "DEBIT", amount: "5000.00", branchCode: "NBO01" },
        { lineNo: 2, accountCode: "2850-ACCRUED-EXPENSES", accountName: "Accrued expenses", side: "CREDIT", amount: "5000.00", branchCode: "NBO01" }] };
    const failure = { kind: "RECURRING", refId: "r-9", businessDate: "2026-11-29", reason: "MANUAL_JOURNAL_ACCOUNT: 5410-RENT is not an active postable KES account",
      narrative: "Monthly rent" };
    const fin = fakeApi({
      "GET /api/v1/accounting/recurring-journals": () => [{ ...base, status: "PENDING" }],
      "GET /api/v1/accounting/scheduled-journal-failures": () => [failure],
      "POST /api/v1/accounting/recurring-journals": () => ({ ...base, status: "PENDING" }),
    });
    renderAt("/ledger/recurring-journals", session("fin-1", "FINANCE"), fin.api);
    expect(await screen.findByText("Your own request - a colleague must decide.")).toBeTruthy();
    expect(screen.getByText(/every month on the last day, from 2026-12-12; reversed the next day/)).toBeTruthy();
    expect(screen.getByText(/5410-RENT is not an active postable/)).toBeTruthy();
    await userEvent.type(screen.getByLabelText("Narrative"), "Monthly audit fee accrual");
    await userEvent.type(screen.getByLabelText("Start date"), "2026-12-12");
    await userEvent.type(screen.getByLabelText("Account 1"), "5400-AUDIT-FEES");
    await userEvent.type(screen.getByLabelText("Amount 1"), "5000");
    await userEvent.type(screen.getByLabelText("Branch 1"), "NBO01");
    await userEvent.type(screen.getByLabelText("Account 2"), "2850-ACCRUED-EXPENSES");
    await userEvent.type(screen.getByLabelText("Amount 2"), "5000");
    await userEvent.type(screen.getByLabelText("Branch 2"), "NBO01");
    await userEvent.click(screen.getByRole("button", { name: "Propose recurring journal" }));
    expect((await screen.findByRole("status")).textContent).toContain("first on 2026-12-31");
    expect(fin.calls.find((c) => c.method === "POST")?.body).toMatchObject({ intervalMonths: 1, dayOfMonth: 31, startDate: "2026-12-12",
      reverseNextDay: true, lines: [{ accountCode: "5400-AUDIT-FEES", side: "DEBIT", amount: "5000" },
        { accountCode: "2850-ACCRUED-EXPENSES", side: "CREDIT", amount: "5000" }] });

    cleanup();
    const sup = fakeApi({
      "GET /api/v1/accounting/recurring-journals": () => [{ ...base, status: "PENDING" }],
      "GET /api/v1/accounting/scheduled-journal-failures": () => [],
      "POST /api/v1/accounting/recurring-journals/r-1/activate": () => ({ ...base, status: "ACTIVE", decidedBy: "user:sup-1" }),
    });
    renderAt("/ledger/recurring-journals", session("sup-1", "SUPERVISOR"), sup.api);
    expect(screen.queryByRole("button", { name: "Propose recurring journal" })).toBeNull();
    await userEvent.click(await screen.findByRole("button", { name: "Activate" }));
    expect((await screen.findByRole("status")).textContent).toContain("end of day posts it on each date");
    expect(screen.getByText("Every scheduled journal and reversal was posted.")).toBeTruthy();
  });
  it("lets finance propose a tiered savings rate from a date, another person approve it, and manage tax exemptions", async () => {
    const pending = { rateId: "r-1", productCode: "SAVP", effectiveFrom: "2027-01-01", reason: "Board resolution 7 of 2026",
      status: "PENDING", tiers: [{ minBalance: "0", rate: "2" }, { minBalance: "10000", rate: "7.3" }], requestedBy: "user:fin-1",
      requestedAt: "2026-12-12T08:00:00Z", inForce: false, tierMethod: "BANDED" };
    const product = { productCode: "SAVP", productName: "Member savings", flatRate: "6", flatMinBalance: "1000", withholdingTaxRate: "15",
      interestGlsSet: true, schedules: [pending] };
    const exemption = { exemptionId: "x-1", customerNumber: "CU26-0009821", memberName: "Member Rates", certificateRef: "KRA-EXM-1",
      reason: "Registered charity exemption", validFrom: "2026-12-12", status: "PENDING", requestedBy: "user:fin-1",
      requestedAt: "2026-12-12T08:00:00Z", exemptToday: false };
    const fin = fakeApi({
      "GET /api/v1/savings/rates": () => [product],
      "GET /api/v1/savings/tax-exemptions": () => [exemption],
      "POST /api/v1/savings/rates": () => pending,
      "POST /api/v1/savings/tax-exemptions": () => exemption,
    });
    renderAt("/savings-rates", session("fin-1", "FINANCE"), fin.api);
    expect((await screen.findByText(/2% from 0; 7.3% from 10000/)).textContent).toContain("banded: each slice of the balance");
    expect(screen.getAllByText("Your own request - a colleague must decide.")).toHaveLength(2);
    await userEvent.selectOptions(screen.getByLabelText("Product"), "SAVP");
    await userEvent.type(screen.getByLabelText("Effective from"), "2027-01-01");
    await userEvent.type(screen.getByLabelText("Reason"), "Board resolution 7 of 2026");
    await userEvent.selectOptions(screen.getByLabelText("How the tiers apply"), "BANDED");
    await userEvent.type(screen.getByLabelText("Rate 1"), "2");
    await userEvent.click(screen.getByRole("button", { name: "Add tier" }));
    await userEvent.type(screen.getByLabelText("Minimum balance 2"), "500");
    await userEvent.type(screen.getByLabelText("Rate 2"), "7.3");
    await userEvent.clear(screen.getByLabelText("Minimum balance 1"));
    await userEvent.type(screen.getByLabelText("Minimum balance 1"), "600");
    expect((screen.getByRole("button", { name: "Propose rate change" }) as HTMLButtonElement).disabled).toBe(true);
    await userEvent.clear(screen.getByLabelText("Minimum balance 1"));
    await userEvent.type(screen.getByLabelText("Minimum balance 1"), "0");
    await userEvent.click(screen.getByRole("button", { name: "Propose rate change" }));
    expect((await screen.findByRole("status")).textContent).toContain("Rate change for SAVP from 2027-01-01 proposed");
    expect(fin.calls.find((c) => c.method === "POST")?.body).toMatchObject({ productCode: "SAVP", effectiveFrom: "2027-01-01",
      tierMethod: "BANDED", tiers: [{ minBalance: "0", rate: "2" }, { minBalance: "500", rate: "7.3" }] });
    await userEvent.type(screen.getByLabelText("Member number"), "CU26-0009821");
    await userEvent.type(screen.getByLabelText("Certificate reference"), "KRA-EXM-1");
    await userEvent.type(screen.getByLabelText("Valid from"), "2026-12-12");
    await userEvent.type(screen.getByLabelText(/^Account number/), "SAV-0001234");
    await userEvent.type(screen.getByLabelText("Exemption reason"), "Registered charity exemption");
    await userEvent.click(screen.getByRole("button", { name: "Request exemption" }));
    expect((await screen.findByRole("status")).textContent).toContain("Exemption for CU26-0009821 requested");
    expect(fin.calls.find((c) => c.path.endsWith("/tax-exemptions") && c.method === "POST")?.body)
      .toMatchObject({ customerNumber: "CU26-0009821", accountNumber: "SAV-0001234" });
    expect(screen.getByText("All accounts")).toBeTruthy();

    cleanup();
    const sup = fakeApi({
      "GET /api/v1/savings/rates": () => [product],
      "GET /api/v1/savings/tax-exemptions": () => [{ ...exemption, status: "ACTIVE", decidedBy: "user:sup-1", exemptToday: true,
        accountNumber: "SAV-0001234" }],
      "POST /api/v1/savings/rates/r-1/approve": () => ({ ...pending, status: "APPROVED", decidedBy: "user:sup-1" }),
      "POST /api/v1/savings/tax-exemptions/x-1/revoke": () => ({ ...exemption, status: "REVOKED", revokedOn: "2026-12-12" }),
    });
    renderAt("/savings-rates", session("sup-1", "SUPERVISOR"), sup.api);
    expect(screen.queryByRole("button", { name: "Propose rate change" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Request exemption" })).toBeNull();
    await userEvent.click(await screen.findByRole("button", { name: "Approve" }));
    expect((await screen.findByRole("status")).textContent).toContain("it applies from 2027-01-01");
    expect(screen.getByText("exempt today", { exact: false })).toBeTruthy();
    expect(screen.getByText("Account SAV-0001234")).toBeTruthy();
    const revoke = screen.getByRole("button", { name: "Revoke" }) as HTMLButtonElement;
    expect(revoke.disabled).toBe(true);
    await userEvent.type(screen.getByLabelText("Reason to revoke CU26-0009821"), "Certificate withdrawn");
    await userEvent.click(revoke);
    expect((await screen.findByRole("status")).textContent).toContain("tax applies to CU26-0009821 from today");
    expect(sup.calls.find((c) => c.path.endsWith("/revoke"))?.body).toMatchObject({ reason: "Certificate withdrawn" });
  });
  it("lists M-Pesa statement days not signed off, saves posting settings, and posts charges from a statement", async () => {
    const B = "/api/v1/payments/mpesa/statements";
    const upload = { uploadId: "u-2", accountKind: "PAYBILL", shortCode: "600993", clearingAccount: "1120-MPESA-C2B-CLEARING",
      statementDate: "2026-11-29", fileName: "paybill.csv", lineCount: 3, openingBalance: "1517.00", closingBalance: "1197.00",
      totalPaidIn: "700.00", totalWithdrawn: "1020.00", balanceChainOk: true, status: "OPEN", matched: 1, exceptions: 2, resolved: 0,
      ignored: 0, uploadedBy: "user:fin-1", uploadedAt: "2026-11-30T08:00:00Z" };
    const check = { live: true, ledgerBalance: "1197.00", difference: "0.00", ledgerOnlyCount: 0, ledgerOnlyAmount: "0.00", ledgerOnly: [] };
    const posted = { upload: { ...upload, exceptions: 0, resolved: 2 }, check, postings: [
      { category: "CHARGE", entryId: "e-7", counterAccount: "5310-MPESA-CHARGES", amount: "-20.00", lineCount: 1, postedBy: "user:fin-2",
        postedAt: "2026-11-30T09:00:00Z" },
      { category: "TRANSFER", entryId: "e-8", counterAccount: "1050-BANK", amount: "-1000.00", lineCount: 1, postedBy: "user:fin-2",
        postedAt: "2026-11-30T09:00:00Z" }] };
    const { api, calls } = fakeApi({
      [`GET ${B}/accounts`]: () => [{ accountKind: "PAYBILL", shortCode: "600993", clearingAccount: "1120-MPESA-C2B-CLEARING", branchCode: "NBO01" }],
      [`GET ${B}`]: () => [upload],
      [`GET ${B}/overdue`]: () => ({ graceDays: 2, lastClosedDay: "2026-11-29", days: [
        { accountKind: "PAYBILL", shortCode: "600993", statementDate: "2026-11-26" },
        { accountKind: "PAYBILL", shortCode: "600993", statementDate: "2026-11-27", uploadStatus: "OPEN" }] }),
      [`GET ${B}/posting-settings`]: () => [],
      [`PUT ${B}/posting-settings`]: () => ({ accountKind: "PAYBILL", shortCode: "600993", chargesAccount: "5310-MPESA-CHARGES",
        bankAccount: "1050-BANK", autoPost: true, setBy: "user:fin-2" }),
      [`GET ${B}/u-2`]: () => ({ upload, check, postings: [] }),
      [`GET ${B}/u-2/lines?status=EXCEPTION`]: () => [],
      [`POST ${B}/u-2/post-from-statement`]: () => posted,
    });
    renderAt("/mpesa-statements?id=u-2", session("fin-2", "FINANCE"), api);
    expect(await screen.findByText("Days not signed off (2)")).toBeTruthy();
    expect(screen.getByText("not uploaded")).toBeTruthy();
    expect(screen.getByText("uploaded, not signed off")).toBeTruthy();
    await userEvent.type(await screen.findByLabelText("Charges account for 600993"), "5310-MPESA-CHARGES");
    await userEvent.type(screen.getByLabelText("Bank account for 600993"), "1050-BANK");
    await userEvent.click(screen.getByLabelText("post automatically"));
    await userEvent.click(screen.getByRole("button", { name: "Save" }));
    await waitFor(() => expect(calls.find((c) => c.method === "PUT")?.body).toEqual({ accountKind: "PAYBILL", shortCode: "600993",
      chargesAccount: "5310-MPESA-CHARGES", bankAccount: "1050-BANK", autoPost: true }));
    await userEvent.click(await screen.findByRole("button", { name: "Post charges and transfers" }));
    expect(await screen.findByText("M-Pesa charges")).toBeTruthy();
    expect(screen.getByText("Transfers with the bank")).toBeTruthy();
    expect(screen.getByText("-1,000.00")).toBeTruthy();
  });
  it("shows vaults over their limit and overdue counts, and lets a supervisor set a vault limit and the count frequency", async () => {
    let limit = "200000.00";
    const vault = () => ({ branchCode: "NBO01", currency: "KES", cashHeld: "250000.00", maxCash: limit,
      overLimitBy: Number(limit) < 250000 ? (250000 - Number(limit)).toFixed(2) : undefined, lastConfirmedDate: "2026-11-20",
      lastConfirmedBy: "user:bm-1", lastVariance: "0.00", countDueBy: "2026-11-27", countOverdueDays: 2 });
    const { api, calls } = fakeApi({
      "GET /api/v1/savings/vaults": () => [vault()],
      "GET /api/v1/savings/vault-counts": () => [],
      "GET /api/v1/savings/vault-count-policy": () => ({ everyDays: 7, defaults: true }),
      "PUT /api/v1/savings/vaults/NBO01/limit": () => { limit = "300000.00"; return vault(); },
      "PUT /api/v1/savings/vault-count-policy": () => ({ everyDays: 1, setBy: "user:sup-1", defaults: false }),
      "GET /api/v1/savings/teller/transactions": () => [],
      ...noTill,
      "GET /api/v1/savings/cash-transfers": () => [],
      "GET /api/v1/savings/till-sessions/open": () => [],
      "GET /api/v1/savings/till-sessions/closing": () => [],
    });
    renderAt("/teller", session("sup-1", "SUPERVISOR"), api);
    expect(await screen.findByText("50,000.00 over: bank the excess")).toBeTruthy();
    expect(screen.getByText("overdue 2 day(s) (was due 2026-11-27)")).toBeTruthy();
    expect(screen.getByText(/every 7 closed day\(s\) \(default\)/)).toBeTruthy();
    await userEvent.type(screen.getByLabelText("Limit for the NBO01 vault"), "300000");
    await userEvent.click(screen.getByRole("button", { name: "Set limit" }));
    expect(await screen.findByText("The NBO01 vault limit is now 300,000.00.")).toBeTruthy();
    expect(calls.find((c) => c.path.endsWith("/limit"))?.body).toEqual({ currency: "KES", maxCash: "300000" });
    await userEvent.type(screen.getByLabelText("Count every (closed days)"), "1");
    await userEvent.click(screen.getByRole("button", { name: "Save count frequency" }));
    expect(await screen.findByText("Vaults must now be counted every 1 closed day(s).")).toBeTruthy();
    expect(calls.find((c) => c.path.endsWith("/vault-count-policy") && c.method === "PUT")?.body).toEqual({ everyDays: 1 });
  });
  it("lets a supervisor set member payment limits, and shows them to a branch manager", async () => {
    const defaults = { maxPerPrompt: "150000.00", ussdMaxPerDay: "150000.00", ussdMaxPromptsPerDay: 5, appMaxPerDay: "300000.00",
      appMaxPromptsPerDay: 10, defaults: true };
    const sup = fakeApi({
      "GET /api/v1/member-pin-setups": () => [],
      "GET /api/v1/member-payment-limits": () => defaults,
      "PUT /api/v1/member-payment-limits": () => ({ ...defaults, ussdMaxPerDay: "50000.00", defaults: false, setBy: "user:sup-1",
        setAt: "2026-12-12T17:00:00Z" }),
    });
    renderAt("/pin-requests", session("sup-1", "SUPERVISOR"), sup.api);
    const ussd = await screen.findByLabelText("USSD: most a member may pay a day (KES)");
    expect((ussd as HTMLInputElement).value).toBe("150000");
    expect(screen.getByText(/These are the defaults/)).toBeTruthy();
    await userEvent.clear(ussd);
    await userEvent.type(ussd, "50000");
    await userEvent.click(screen.getByRole("button", { name: "Save limits" }));
    expect((await screen.findByRole("status")).textContent).toContain("Member payment limits saved.");
    expect(sup.calls.find((c) => c.method === "PUT")?.body).toEqual({ maxPerPrompt: "150000", ussdMaxPerDay: "50000",
      ussdMaxPromptsPerDay: 5, appMaxPerDay: "300000", appMaxPromptsPerDay: 10 });

    cleanup();
    const bm = fakeApi({ "GET /api/v1/member-pin-setups": () => [], "GET /api/v1/member-payment-limits": () => defaults });
    renderAt("/pin-requests", session("bm-1", "BRANCH_MANAGER"), bm.api);
    expect(((await screen.findByLabelText("App: payments a member may start a day")) as HTMLInputElement).disabled).toBe(true);
    expect(screen.queryByRole("button", { name: "Save limits" })).toBeNull();
  });

  it("lets a supervisor switch SIM-swap checks on and release a held payout, but not one they approved", async () => {
    const held = (id: string, ref: string, by: string, purpose = "B2C_PAYOUT") => ({ checkId: id, purpose, subjectId: "x", reference: ref,
      phone: "2547*****678", status: "HELD", holdReason: "RECENT_SWAP", holdDays: 7, attempts: 0, provider: "TEST-ONLY simulator",
      lastSwapAt: "2026-12-11T09:00:00Z", requestedBy: by, requestedAt: "2026-12-13T08:00:00Z", resultAt: "2026-12-13T08:00:05Z" });
    const { api, calls } = fakeApi({
      "GET /api/v1/sim-swap/settings": () => ({ enabled: false, holdDays: 7, defaults: true, pending: 0, held: 2 }),
      "PUT /api/v1/sim-swap/settings": () => ({ enabled: true, holdDays: 14, checkLogins: true, loginValidHours: 12, defaults: false,
        setBy: "user:sup-1", setAt: "2026-12-13T09:00:00Z", pending: 0, held: 2 }),
      "GET /api/v1/sim-swap/checks": () => [held("c-1", "LN-S00001", "user:manager-1"), held("c-2", "CU26-0000002", "user:sup-1", "PIN_SETUP"),
        held("c-9", "CU26-0000009", "ussd:CU26-0000009", "USSD_LOGIN")],
      "POST /api/v1/sim-swap/checks/c-1/release": () => ({ ...held("c-1", "LN-S00001", "user:manager-1"), status: "RELEASED" }),
    });
    renderAt("/sim-swap", session("sup-1", "SUPERVISOR"), api);
    expect((await screen.findByRole("alert")).textContent).toContain("2 payout(s) or PIN setup(s) are held");
    expect(screen.getByText(/Off: payouts and PIN setups go ahead without a check/)).toBeTruthy();
    expect(screen.getByText("Your own request - a colleague must decide.")).toBeTruthy();
    expect(screen.getAllByRole("button", { name: "Release" })).toHaveLength(2);
    expect(screen.getByText(/USSD login for member CU26-0000009/)).toBeTruthy();

    await userEvent.click(screen.getByLabelText("Check SIM swaps"));
    await userEvent.clear(screen.getByLabelText("Hold period (days)"));
    await userEvent.type(screen.getByLabelText("Hold period (days)"), "14");
    await userEvent.click(screen.getByLabelText(/Also check USSD/));
    await userEvent.clear(screen.getByLabelText("A clear login check lasts (hours)"));
    await userEvent.type(screen.getByLabelText("A clear login check lasts (hours)"), "12");
    await userEvent.click(screen.getByRole("button", { name: "Save settings" }));
    expect((await screen.findByRole("status")).textContent).toContain("USSD logins are checked too, each clear check lasting 12 hours");
    expect(calls.find((c) => c.method === "PUT")?.body).toEqual({ enabled: true, holdDays: 14, checkLogins: true, loginValidHours: 12 });

    const release = screen.getAllByRole("button", { name: "Release" })[0] as HTMLButtonElement;
    expect(release.disabled).toBe(true);
    await userEvent.type(screen.getByLabelText("How it was verified, LN-S00001"), "Borrower came in with ID and the new SIM");
    await userEvent.click(release);
    await waitFor(() => expect(screen.getByRole("status").textContent).toContain(
      "M-Pesa payout for loan LN-S00001 released: the payment is sent."));
    expect(calls.find((c) => c.method === "POST")?.body).toEqual({ reason: "Borrower came in with ID and the new SIM" });
  });

  it("shows SIM-swap checks to operations without the settings form", async () => {
    const { api } = fakeApi({
      "GET /api/v1/sim-swap/settings": () => ({ enabled: true, holdDays: 7, defaults: false, setBy: "user:sup-1",
        setAt: "2026-12-13T09:00:00Z", pending: 1, held: 0 }),
      "GET /api/v1/sim-swap/checks": () => [{ checkId: "c-3", purpose: "PIN_SETUP", subjectId: "x", reference: "CU26-0000003",
        phone: "2547*****001", status: "PENDING", holdDays: 7, attempts: 1, lastFailure: "TEST-ONLY timeout",
        requestedBy: "user:sup-1", requestedAt: "2026-12-13T08:00:00Z" }],
    });
    renderAt("/sim-swap", session("ops-1", "OPERATIONS"), api);
    expect(await screen.findByText("PIN setup for member CU26-0000003")).toBeTruthy();
    expect(screen.getByText(/1 failed attempt\(s\): TEST-ONLY timeout/)).toBeTruthy();
    expect(screen.getByText(/1 check\(s\) waiting for the provider/)).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Save settings" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Release" })).toBeNull();
  });

  it("shows the insider lending report with non-performing loans first, and lets finance restrict a product", async () => {
    let open = true;
    const line = (loan: string, np: boolean) => ({ customerNumber: "CU26-0000002", memberName: "Wanjiku Kamau", category: "DIRECTOR",
      staffLogin: "user:wanjiku", loanNumber: loan, productCode: "BIASHARA", productOpenToAllMembers: true, annualRate: "14.00",
      principal: "20000.00", outstandingPrincipal: "12000.00", arrearsAmount: np ? "3000.00" : "0.00", daysPastDue: np ? 120 : 0,
      classification: np ? "DOUBTFUL" : "NORMAL", nonPerforming: np, submittedBy: "user:lo-1", approvedBy: np ? "user:wanjiku" : "user:bm-1",
      ownApproval: np, currency: "KES" });
    const report = (asOf: string) => ({ asOf, insiders: 2, insidersWithLoans: 1, loans: 2, outstandingPrincipal: "24000.00",
      nonPerformingLoans: 1, insidersWithNonPerformingLoans: 1, restrictedProductLoans: 0,
      lines: [line("LN26-0000007", true), line("LN26-0000003", false)] });
    const fake = fakeApi({
      "GET /api/v1/regulatory/insiders": () => [],
      "GET /api/v1/regulatory/off-balance-items": () => [],
      "GET /api/v1/regulatory/insider-settings": () => ({ insidersMayGuarantee: false }),
      "GET /api/v1/regulatory/insider-lending": () => report("2026-12-12"),
      "GET /api/v1/regulatory/insider-lending?date=2026-11-30": () => report("2026-11-30"),
      "GET /api/v1/regulatory/loan-product-access": () => [{ productCode: "STAFF", name: "Staff loan", openToAllMembers: open,
        ...(open ? {} : { changedBy: "user:fin-1", changedAt: "2026-12-13T09:00:00Z", reason: "Only staff may take it" }) }],
      "PUT /api/v1/regulatory/loan-product-access/STAFF": () => { open = false;
        return { productCode: "STAFF", name: "Staff loan", openToAllMembers: false }; },
    });
    renderAt("/regulatory/insiders", session("fin-1", "FINANCE"), fake.api);
    expect((await screen.findByText(/1 insider\(s\) have 1 non-performing/)).textContent).toContain("tell the CEO and the board");
    expect(screen.getByText(/At 2026-12-12: 2 insider\(s\), 1 with loans; 2 loan\(s\)/)).toBeTruthy();
    expect(screen.getByText("own approval")).toBeTruthy();
    const rows = screen.getAllByRole("row").map((r) => r.textContent ?? "");
    expect(rows.findIndex((t) => t.includes("LN26-0000007"))).toBeLessThan(rows.findIndex((t) => t.includes("LN26-0000003")));

    fireEvent.change(screen.getByLabelText("Closed day"), { target: { value: "2026-11-30" } });
    await userEvent.click(screen.getByRole("button", { name: "Show" }));
    expect(await screen.findByText(/At 2026-11-30/)).toBeTruthy();

    const restrict = screen.getByRole("button", { name: "Restrict" }) as HTMLButtonElement;
    expect(restrict.disabled).toBe(true);
    await userEvent.type(screen.getByLabelText("Reason for STAFF"), "Only staff may take it");
    await userEvent.click(restrict);
    expect((await screen.findByRole("status")).textContent).toContain("STAFF is no longer open to all members");
    expect(fake.calls.find((c) => c.method === "PUT")?.body).toEqual({ openToAllMembers: false, reason: "Only staff may take it" });
    expect(await screen.findByText("no - insiders cannot borrow on it")).toBeTruthy();
  });

  it("lets finance ask to cancel a scheduled reversal and another person approve it", async () => {
    let cancellation: object | undefined;
    const journal = () => ({ journalId: "mj-9", businessDate: "2026-11-28", narrative: "Accrue water bill", status: "POSTED",
      requestedBy: "user:fin-1", decidedBy: "user:fin-2", totalDebit: "800.00", lines: [], replayed: false, entryId: "e-9",
      reverseOn: "2026-12-01", reversalCancellation: cancellation });
    const fin1 = fakeApi({
      "GET /api/v1/accounting/manual-journals?status=PENDING": () => [],
      "GET /api/v1/accounting/manual-journals?status=POSTED": () => [journal()],
      "POST /api/v1/accounting/manual-journals/mj-9/reversal-cancellation": (body) => {
        cancellation = { cancellationId: "rc-1", status: "REQUESTED", reason: (body as { reason: string }).reason, requestedBy: "user:fin-1" };
        return journal();
      },
    });
    renderAt("/ledger/journals", session("fin-1", "FINANCE"), fin1.api);
    const ask = await screen.findByRole("button", { name: "Cancel reversal" }) as HTMLButtonElement;
    expect(ask.disabled).toBe(true);
    await userEvent.type(screen.getByLabelText("Why keep journal mj-9 unreversed"), "Supplier invoice received");
    await userEvent.click(ask);
    expect((await screen.findByRole("status")).textContent).toContain("another person must approve it");
    expect(fin1.calls.find((c) => c.method === "POST")?.body).toEqual({ reason: "Supplier invoice received" });
    expect(await screen.findByText("Your own request - a colleague must decide.")).toBeTruthy();
    cleanup();

    const sup = fakeApi({
      "GET /api/v1/accounting/manual-journals?status=PENDING": () => [],
      "GET /api/v1/accounting/manual-journals?status=POSTED": () => [journal()],
      "POST /api/v1/accounting/manual-journals/mj-9/reversal-cancellation/approve": () => {
        cancellation = { ...cancellation, status: "APPROVED", decidedBy: "user:sup-1" };
        return journal();
      },
    });
    renderAt("/ledger/journals", session("sup-1", "SUPERVISOR"), sup.api);
    expect(await screen.findByText(/cancellation asked by user:fin-1: Supplier invoice received/)).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Approve cancellation" }));
    expect((await screen.findByRole("status")).textContent).toContain("The reversal due 2026-12-01 is cancelled");
    expect(await screen.findByText(/approved by user:sup-1/)).toBeTruthy();
  });

  it("lets finance set an exit fee with its income account and shows it on refunds", async () => {
    const X = "/api/v1/member-exits";
    const { api, calls } = fakeApi({
      [`GET ${X}/settings`]: () => ({ noticeDays: 60, refundsPayableAccount: "2450-MEMBER-REFUNDS", exitFee: "0.00",
        updatedBy: "user:fin-2", updatedAt: "2026-11-01T08:00:00Z" }),
      [`GET ${X}`]: () => [{ exitId: "1", customerNumber: "CU26-0000001", memberName: "Member", reason: "Relocating abroad",
        earliestExitDate: "2026-11-30", status: "APPROVED", requestedBy: "user:lo-1", decidedBy: "user:bm-1", refundTotal: "19505.59",
        exitFee: "500.00", blockers: [], accounts: [], payment: null }],
      [`PUT ${X}/settings`]: () => ({ noticeDays: 60, refundsPayableAccount: "2450-MEMBER-REFUNDS", exitFee: "500.00",
        exitFeeIncomeAccount: "4300-EXIT-FEES" }),
    });
    renderAt("/member-exits", session("fin-1", "FINANCE"), api);
    expect(await screen.findByText("exit fee 500.00")).toBeTruthy();
    const fee = screen.getByLabelText("Exit fee (0 for none)");
    await userEvent.clear(fee);
    await userEvent.type(fee, "500");
    expect(screen.getByText("An exit fee needs its income account.")).toBeTruthy();
    expect((screen.getByRole("button", { name: "Save exit settings" }) as HTMLButtonElement).disabled).toBe(true);
    await userEvent.type(screen.getByLabelText("Exit fee income account"), "4300-EXIT-FEES");
    await userEvent.click(screen.getByRole("button", { name: "Save exit settings" }));
    await waitFor(() => expect(calls.find((c) => c.method === "PUT")?.body).toEqual({ noticeDays: 60,
      refundsPayableAccount: "2450-MEMBER-REFUNDS", exitFee: "500", exitFeeIncomeAccount: "4300-EXIT-FEES" }));
  });
});
