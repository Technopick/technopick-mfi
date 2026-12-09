# ADR-0047: Onboarding a new institution from a reviewed definition file

- Status: Accepted (increment 47, 2026-12-09). No real institution has been onboarded; the pilot
  institution's chart of accounts, products, limits and short codes are its own decisions.

## Context
Every part of the platform assumes a configured tenant: branches, a chart of accounts with the right
account classes, savings and loan products pointing at those accounts, branch cash and tills, teller
approval limits, open accounting periods, a business date, M-Pesa short codes. Until now these existed
only as hand-written SQL seeds for TEST-ONLY data. Few of the tables check how an account is used, so a
till posting to a liability account or savings held in an income account would have been accepted and
found only when the books stopped balancing.

## Decision
- **One JSON definition file per institution** (`technopick-onboarding/v1`), no secrets, prepared by
  one person and reviewed by another; the reviewer signs off its SHA-256.
- **Validation in the database** (`onboarding.validate`), reporting every problem at once:
  formats; every account used exists and has the class its purpose needs (tills and clearing ASSET,
  savings control LIABILITY with a subledger, income INCOME, and so on); one purpose per account where
  mixing would corrupt the books; branches referenced exist; branches with tills have branch cash;
  product terms in range; short codes; staff roles, and at least two approvers, one OPERATIONS and one
  FINANCE user, so maker-checker and the daily close are possible. Warnings for unused accounts, no
  penalty, a single finance user, branches without tellers, TEST codes.
- **Dry run by default** (`onboarding.apply(..., dry_run => true)`): makes every insert and runs every
  database check, deferred ones included, inside a savepoint that is always rolled back.
- **Apply** keeps the same work in one transaction and records it in `onboarding.run` (tenant, file
  hash, preparer, reviewer, operator, summary), which cannot be changed. Only a new tenant code is
  accepted: onboarding never alters an existing tenant.
- **Loan product versions** are created by the preparer and approved by the reviewer, so the existing
  database rule that a version's approver differs from its maker holds.
- **Staff** are not created: the identity provider is still undecided. The tool writes the list
  (username, roles, branch, tenant id) for whoever creates the logins.
- **Who runs it**: an administrator as the schema owner, through `mfi-tenant-onboard.sh`, which refuses
  to apply a file whose hash differs from the reviewed one. The application role cannot run it.
- **The TEST-ONLY end-to-end stack is onboarded with the same tool**, so every CI run proves that an
  onboarded tenant works through the browser journeys.

## Not built yet
Migration of members, balances, shares and running loans from a previous system; adding branches,
tills or products to an existing tenant; screens for products and limits; automatic creation of
identity provider logins.

## Consequences
- A new institution's configuration is a reviewable document with a recorded hash, not ad hoc SQL.
- Mistakes are found before anything exists; the remaining risk is a wrong but valid decision, which is
  why a second person reviews the file.
