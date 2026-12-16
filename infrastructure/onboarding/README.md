# Onboarding definition file (format `technopick-onboarding/v1`, ADR-0047)

One JSON file describes a new institution. Prepare it from `example-sacco-TEST-ONLY.json` (a
fictitious Sacco; its rates and limits are placeholders, not advice). Procedure:
`docs/operations/runbooks/tenant-onboarding.md`. The file holds no secrets.

| Field | Meaning |
|-------|---------|
| `format` | `technopick-onboarding/v1` |
| `prepared_by`, `reviewed_by` | two different people; loan products are created by the first and approved by the second |
| `tenant.code` | 3-32 capitals, digits, hyphens; must be new. Codes starting `TEST` are refused by production services |
| `tenant.legal_name`, `tenant.licence_type` | licence: `MICROFINANCE_BANK`, `NON_DEPOSIT_TAKING_CREDIT_PROVIDER`, `DEPOSIT_TAKING_SACCO`, `NON_WITHDRAWABLE_DEPOSIT_SACCO`, `OTHER` |
| `tenant.deposits_allowed` | `true` or `false`; savings products need `true` |
| `tenant.base_currency` | `KES` (the only currency supported for now) |
| `tenant.time_zone` | default `Africa/Nairobi` |
| `tenant.tenant_id` | optional; normally left out so a new id is generated |
| `go_live_date` | the first business date (`YYYY-MM-DD`) |
| `default_language` | optional: `en` (English) or `sw` (Swahili), the language for USSD screens and SMS for members who have not chosen their own (ADR-0087, ADR-0088); English when left out, which is warned about. A supervisor can change it later on the SMS to members page |
| `open_months` | accounting months opened from the go-live month (1-24); later months are opened in the app |
| `branches[]` | `code` (2-16 capitals/digits), `name` |
| `chart_of_accounts[]` | `code`, `name`, `class` (`ASSET`, `LIABILITY`, `EQUITY`, `INCOME`, `EXPENSE`), `subledger: true` only for savings control accounts |
| `savings_products[]` | `code`, `name`, `control_account` (LIABILITY, subledger), `interest_rate` (% a year), `interest_min_balance`, `withholding_tax_rate` (%), `interest_expense_account` (EXPENSE), `interest_payable_account` (LIABILITY), `withholding_tax_account` (LIABILITY), optional `overdraft_allowed` |
| `branch_cash[]` | per branch with tills: `branch`, `cash_account` (ASSET), `shortage_account` (EXPENSE), `overage_account` (LIABILITY or INCOME) |
| `tills[]` | `code`, `branch`, `cash_account` (ASSET, one per till), optional `max_cash` (the most the vault may fill the till to, usually the insurer's cash-in-till cover; set by the reviewer; warned about when missing) |
| `teller_policy` | `withdrawal_approval_above`, `deposit_approval_above`: cash amounts above these need a second person |
| `calendar` | optional: `saturday_closed`, `sunday_closed` (true or false, both open by default) and `holidays[]` of `date` (after the go-live date, within two years) and `name`. An instalment due on a closed day may be paid on the next open day (ADR-0058). Holidays are not preloaded: copy them from the gazette each year; a file without holidays is warned about |
| `loan_products[]` | `code`, `name`, `interest_method` (`REDUCING_BALANCE` or `FLAT`), `annual_rate` (a fraction: 0.18 = 18%), `min_principal`, `max_principal`, `min_term_months`, `max_term_months`, optional `upfront_fee_rate` (fraction, at most 0.20), `allocation_strategy` (`COMPONENT_FIRST` or `INSTALLMENT_FIRST`), `allocation_order` (PENALTY, FEE, INTEREST, PRINCIPAL in the order payments settle them), optional `penalty` (`method` `NONE`, `FLAT_ONCE` with `flat`, or `DAILY_RATE` with `daily_rate` at most 0.01; optional `grace_days`, `cap`), optional `arrears_tolerance`, and `accounts`: `principal`, `interest_receivable`, `fee_receivable`, `penalty_receivable` (ASSET), `interest_income`, `fee_income`, `penalty_income` (INCOME), `overpayment` (LIABILITY), `write_off` (EXPENSE), optional `write_off_recovery` (INCOME) |
| `mpesa.paybills[]` | `short_code`, `branch`, `clearing_account` (ASSET), `suspense_account` (LIABILITY), optional `max_amount` |
| `mpesa.b2c_accounts[]` | `short_code`, `branch`, `clearing_account` (ASSET), optional `max_amount` |
| `staff[]` | `username`, `roles` (`TELLER`, `LOAN_OFFICER`, `BRANCH_MANAGER`, `SUPERVISOR`, `OPERATIONS`, `FINANCE`), optional `branch`. At least two BRANCH_MANAGER or SUPERVISOR, one OPERATIONS and one FINANCE. Not created here: written to a CSV for the identity provider |

Each account may serve one purpose (shared income, expense and tax accounts excepted): a till's cash
account cannot also be a savings control account, for example. Every problem is listed at once.
Set up in the app afterwards, by finance or a supervisor: share capital, fixed deposit products,
member exit, loan limit and guarantor rules, IFRS 9 rates, prudential return settings and mapping,
SMS, the end-of-day schedule and B2C float thresholds.
