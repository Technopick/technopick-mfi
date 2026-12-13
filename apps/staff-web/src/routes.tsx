import { RecurringJournalsPage } from "./pages/RecurringJournalsPage";
import { SavingsRatesPage } from "./pages/SavingsRatesPage";
import { CashOrdersPage } from "./pages/CashOrdersPage";
import type { RouteObject } from "react-router";
import { Layout } from "./components/Layout";
import { ApplicationPage, ApplicationsPage, NewApplicationPage } from "./pages/ApplicationsPage";
import { CustomerPage, CustomersPage, NewCustomerPage } from "./pages/CustomersPage";
import { DisbursementsPage } from "./pages/DisbursementsPage";
import { AuditPage } from "./pages/AuditPage";
import { EndOfDayPage } from "./pages/EndOfDayPage";
import { ManualJournalsPage, PeriodsPage } from "./pages/FinancePages";
import { AccountActivityPage, JournalEntryPage, TrialBalancePage } from "./pages/LedgerPages";
import { LoanSchedulePage } from "./pages/LoanSchedulePage";
import { MpesaPage } from "./pages/MpesaPage";
import { B2cFloatPage } from "./pages/B2cFloatPage";
import { DividendsPage, SharesPage } from "./pages/SharePages";
import { FixedDepositsPage } from "./pages/FixedDepositsPage";
import { MemberExitsPage } from "./pages/MemberExitsPage";
import { AccountClosuresPage } from "./pages/AccountClosurePages";
import { StatementCheckPage } from "./pages/StatementPages";
import { CalendarPage } from "./pages/CalendarPage";
import { LoanLimitsPage } from "./pages/LoanLimitPages";
import { GuarantorCallsPage } from "./pages/GuarantorCallPages";
import { MpesaStatementsPage } from "./pages/MpesaStatementsPage";
import { PortfolioPage } from "./pages/PortfolioPage";
import { ReconciliationPage } from "./pages/ReconciliationPage";
import { PrudentialPage, RegulatorySetupPage } from "./pages/RegulatoryPages";
import { SasraReturnsPage } from "./pages/SasraReturnsPage";
import { StatementFormsPage, StatementMappingPage } from "./pages/StatementFormsPages";
import { DisclosureRegistersPage } from "./pages/DisclosureRegistersPage";
import { CreditRefundsPage } from "./pages/SettlementPages";
import { PinRequestsPage } from "./pages/MemberPinPages";
import { SimSwapPage } from "./pages/SimSwapPage";
import { SmsPage } from "./pages/SmsPages";
import { ProvisioningPage } from "./pages/ProvisioningPage";
import { YearEndPage } from "./pages/YearEndPage";
import { AppropriationsPage } from "./pages/AppropriationsPage";
import { ReschedulesPage } from "./pages/ReschedulePages";
import { StatementsPage } from "./pages/StatementsPage";
import { WriteOffsPage } from "./pages/WriteOffsPage";
import { AccountPage, TellerPage } from "./pages/SavingsPages";
import { SuspensePage } from "./pages/SuspensePage";
import { WorklistPage } from "./pages/WorklistPage";

export const routes: RouteObject[] = [
  {
    path: "/",
    element: <Layout />,
    children: [
      { index: true, element: <WorklistPage /> },
      { path: "customers", element: <CustomersPage /> },
      { path: "customers/new", element: <NewCustomerPage /> },
      { path: "customers/:number", element: <CustomerPage /> },
      { path: "accounts/:number", element: <AccountPage /> },
      { path: "teller", element: <TellerPage /> },
      { path: "applications", element: <ApplicationsPage /> },
      { path: "applications/new", element: <NewApplicationPage /> },
      { path: "applications/:id", element: <ApplicationPage /> },
      { path: "disbursements", element: <DisbursementsPage /> },
      { path: "mpesa", element: <MpesaPage /> },
      { path: "mpesa-statements", element: <MpesaStatementsPage /> },
      { path: "b2c-float", element: <B2cFloatPage /> },
      { path: "shares", element: <SharesPage /> },
      { path: "dividends", element: <DividendsPage /> },
      { path: "fixed-deposits", element: <FixedDepositsPage /> },
      { path: "savings-rates", element: <SavingsRatesPage /> },
      { path: "cash-orders", element: <CashOrdersPage /> },
      { path: "member-exits", element: <MemberExitsPage /> },
      { path: "account-closures", element: <AccountClosuresPage /> },
      { path: "statements/check", element: <StatementCheckPage /> },
      { path: "calendar", element: <CalendarPage /> },
      { path: "loan-limits", element: <LoanLimitsPage /> },
      { path: "guarantor-calls", element: <GuarantorCallsPage /> },
      { path: "suspense", element: <SuspensePage /> },
      { path: "end-of-day", element: <EndOfDayPage /> },
      { path: "portfolio", element: <PortfolioPage /> },
      { path: "audit", element: <AuditPage /> },
      { path: "ledger", element: <TrialBalancePage /> },
      { path: "ledger/reconciliation", element: <ReconciliationPage /> },
      { path: "ledger/journals", element: <ManualJournalsPage /> },
      { path: "ledger/recurring-journals", element: <RecurringJournalsPage /> },
      { path: "ledger/periods", element: <PeriodsPage /> },
      { path: "ledger/year-end", element: <YearEndPage /> },
      { path: "ledger/appropriations", element: <AppropriationsPage /> },
      { path: "ledger/statements", element: <StatementsPage /> },
      { path: "ledger/accounts/:code", element: <AccountActivityPage /> },
      { path: "ledger/entries/:id", element: <JournalEntryPage /> },
      { path: "regulatory", element: <PrudentialPage /> },
      { path: "regulatory/setup", element: <RegulatorySetupPage /> },
      { path: "regulatory/returns", element: <SasraReturnsPage /> },
      { path: "regulatory/forms", element: <StatementFormsPage /> },
      { path: "regulatory/insiders", element: <DisclosureRegistersPage /> },
      { path: "regulatory/statement-mapping", element: <StatementMappingPage /> },
      { path: "write-offs", element: <WriteOffsPage /> },
      { path: "credit-refunds", element: <CreditRefundsPage /> },
      { path: "pin-requests", element: <PinRequestsPage /> },
      { path: "sim-swap", element: <SimSwapPage /> },
      { path: "sms", element: <SmsPage /> },
      { path: "provisioning", element: <ProvisioningPage /> },
      { path: "reschedules", element: <ReschedulesPage /> },
      { path: "loans", element: <LoanSchedulePage /> },
      { path: "loans/:number", element: <LoanSchedulePage /> },
      { path: "*", element: <p className="empty">Page not found.</p> },
    ],
  },
];
