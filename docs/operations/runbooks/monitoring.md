# Runbook: monitoring and alerts (ADR-0045)

Rules: `infrastructure/monitoring/prometheus/mfi-alerts.yml` (unit-tested in CI by
`mfi-alerts.test.yml`). End-of-day alerts are explained in `end-of-day.md`; backups in
`backup-and-restore.md`.

## Set-up
- **Metrics endpoint**: each core banking instance serves `/actuator/prometheus`. It answers only a
  token carrying the role `MONITORING` (no tenant claim needed). Create a client-credentials client
  in the identity provider for the Prometheus server with `roles: ["MONITORING"]`; its secret goes in
  the secret store. That token gets 403 on every business API.
- **Scrape** (Prometheus):
  ```yaml
  scrape_configs:
    - job_name: mfi-core
      metrics_path: /actuator/prometheus
      scheme: https
      oauth2:
        client_id: mfi-monitoring
        client_secret_file: /etc/prometheus/secrets/mfi-monitoring
        token_url: https://idp.example.invalid/realms/technopick/protocol/openid-connect/token
      static_configs:
        - targets: ["core-1.internal:8080", "core-2.internal:8080"]
    - job_name: node            # node_exporter with --collector.textfile.directory for backups
      static_configs:
        - targets: ["db-1.internal:9100"]
  rule_files: ["mfi-alerts.yml"]
  ```
- **Routing** (Alertmanager): `severity="critical"` pages on-call at any hour; `severity="warning"` goes
  to the operations queue in working hours. Who is on call is a hosting and staffing decision.
- Figures per tenant are read every minute (`mfi.ops.metrics-interval`), audit chains every hour
  (`mfi.ops.audit-chain-interval`), from the database's `ops` functions. These return counts only:
  no names, phone numbers, account numbers or amounts leave the database through monitoring.
  Scraping does not touch the database.

## Figures published (label `tenant` = tenant code)
| Metric | Meaning |
|--------|---------|
| `mfi_eod_days_behind` | today in the tenant's time zone minus the open business date (0 or -1 when up to date) |
| `mfi_eod_running_seconds` | how long a running end of day has been running (0 when none) |
| `mfi_eod_last_attempt_failed` | 1 when the last end-of-day attempt failed, was blocked or interrupted |
| `mfi_reconciliation_differences` | control accounts not matching their records at the last close |
| `mfi_outbox_unpublished`, `mfi_outbox_oldest_unpublished_seconds` | events waiting to be published |
| `mfi_sms_overdue`, `mfi_sms_failed_24h` | SMS overdue by 15 minutes; SMS failed in the last day |
| `mfi_b2c_outcome_unknown` | M-Pesa loan payouts with no outcome after 15 minutes |
| `mfi_mpesa_statement_days_overdue` | M-Pesa statement days past the grace period with no signed-off statement (ADR-0066) |
| `mfi_tills_over_limit`, `mfi_vaults_over_limit` | tills and branch vaults holding more cash than their limit (ADR-0054, ADR-0067) |
| `mfi_vault_counts_overdue` | branch vaults whose confirmed count is older than the required frequency (ADR-0067) |
| `mfi_cash_orders_in_transit_overdue` | cash orders dispatched and not received within the allowed days (ADR-0074) |
| `mfi_closure_payouts_overdue` | M-Pesa or bank closure payouts approved and not paid within the allowed days (ADR-0079) |
| `mfi_sim_swap_checks_waiting` | SIM-swap checks with no answer from the provider after 15 minutes (ADR-0080) |
| `mfi_sim_swap_holds` | M-Pesa loan payouts and PIN setups held after a SIM-swap check, waiting for a person (ADR-0080) |
| `mfi_insiders_with_npl` | current insiders (directors and employees in the register) with a non-performing loan at the last closed day (ADR-0081) |
| `mfi_audit_chain_broken`, `mfi_audit_chain_links` | 1 when a tenant's audit chain does not verify; its length |
| `mfi_ops_snapshot_last_success_seconds` | when the figures were last read (no tenant label) |
| `mfi_backup_last_success_timestamp_seconds` | from `mfi-backup.sh` via node_exporter (label `database`) |

Standard metrics also come out: HTTP requests (`http_server_requests_seconds_*`), connection pool
(`hikaricp_*`), JVM memory, threads and garbage collection.

## Alerts

### MfiCoreDown
An instance has not answered the scrape for 2 minutes. Check the service (`systemctl status`, or the
Windows service), its log, and `/actuator/health/readiness`. With two or more instances behind the
load balancer, members and tellers are still served by the others; with one, nothing works.

### MfiHttpErrors
Over 5% of requests fail with 5xx for 10 minutes. Look at the application log for the errors' cause
(database unreachable, identity provider unreachable, a bad release). Roll back a release that
started it.

### MfiDatabasePoolExhausted
Requests wait for database connections. Usually a slow query or a lock: check `pg_stat_activity` for
long-running statements and lock waits. End of day holds a lock for its whole run, which is expected.

### MfiOperationalFiguresStale
The figures have not been read for 10 minutes, so the tenant alerts below cannot fire. The log shows
`OPS_METRICS:` warnings with the reason, usually the database.

### MfiReconciliationDifference
**Critical: money.** At the last close a control account in the ledger did not match its records
(savings, loans, shares, deposits and so on). Do not post manual journals to "fix" it. Finance opens
the Reconciliation page for that tenant and date, finds the first day the difference appeared, and
the entries of that day. Tell the platform team; a difference means a bug or a change made outside
the application.

### MfiB2cOutcomeUnknown
A loan payout went to M-Pesa and no result came back for 45 minutes. The system asks M-Pesa
automatically (ADR-0039); if it still has no answer, operations uses the B2C close-out page. Do not
pay the member again until the first payout is known to have failed.

### MfiMpesaStatementOverdue
One or more M-Pesa accounts have days, older than the grace period (2 closed days by default), whose
statement has not been uploaded or not signed off. The M-Pesa statements page lists them under
"Days not signed off". Finance downloads the day's statement from the M-Pesa portal and uploads it; a
second person signs it off once its exceptions are resolved. A day that will never have a statement
(the account was not yet in use) is excluded by setting "track from" on that page.

### MfiTillOverLimit
A till holds more cash than its limit (the insurer's cash-in-till cover) for more than 30 minutes, usually after
large member deposits. The teller page shows the till and by how much it is over. The teller returns the excess to
the vault (a till-to-vault transfer approved by the branch manager). Deposits are never refused because of the limit.

### MfiVaultOverLimit
A branch vault holds more cash than its limit (the safe's insurance cover). Cash returned from tills is never refused,
so the vault can go over. The branch banks the excess (and the head office is told); the teller page shows the vault
and the amount over. If the limit is wrong, a supervisor changes it on the teller page.

### MfiVaultCountOverdue
A branch vault has not had a confirmed count within the required frequency (every 7 closed days unless a supervisor
set otherwise). The teller page lists the vault as overdue. A teller, branch manager or supervisor counts it note by
note and a second person confirms (ADR-0055).

### MfiCashInTransitOverdue
A cash order has been in transit (dispatched but not confirmed as received) longer than the days finance allows
(2 by default). The Cash orders page marks it overdue with its seal or withdrawal reference. Call the branch and the
cash-in-transit company or bank:
- if the cash has arrived, the person who confirms it (not the dispatcher) records the receipt with the amount counted;
  any difference needs a reason and goes to the branch's shortage or overage account (ADR-0074);
- if it has not arrived, treat it as a possible loss: tell the branch manager and the security officer, and do not
  record a receipt until the cash is found or the loss is settled.

### MfiClosurePayoutOverdue
A member's closed account was approved for payment by M-Pesa or bank transfer, and the payment has not been recorded
within the business days finance allows (5 by default). The member is owed this money, and it is held in the closure
payouts payable account. The Account closures page lists the payout as overdue, with the account, amount and
destination.
- If it was paid, finance or operations records the M-Pesa receipt (with the B2C short code) or the bank reference.
  This cannot be the person who asked for the closure.
- If it was not paid, pay it from the M-Pesa portal or the bank and then record it.
- If it cannot be paid (wrong number or account, member unreachable), tell the branch manager. The payout stays in
  payable and is reconciled until it is paid; there is no automatic return.

### MfiSimSwapCheckWaiting
SIM-swap checks are on, and at least one check has had no answer from the provider for 30 minutes. The loan payout or
PIN setup it guards waits; nothing is sent and no PIN can be chosen.
- Check that the integration runtime is running and that `sim-swap-checker` appears in its log. With
  `MFI_SIM_SWAP_ENABLED=false` nothing is answered: either switch it on (with a provider) or have a supervisor switch
  checks off on the SIM-swap checks page.
- Look for `SIM-swap check ... not answered` lines. After three failures core holds the action for a person, which
  raises MfiSimSwapHold.

### MfiSimSwapHold
A SIM-swap check found a SIM card changed within the hold period, or the provider failed three times, and the payout
or PIN setup it guards has waited for a person for 30 minutes. The SIM-swap checks page lists it.
- Call the member on a number from their file (not the one just changed) or ask them to come in with their ID.
- If the change was theirs (lost or new phone), a branch manager, supervisor or operations person who neither asked
  for nor approved the action releases it, saying how this was verified. The payout is sent, or the member can
  choose a PIN.
- If the member did not change their SIM, block it. A payout fails with result code SIM_SWAP and no money is sent; the
  loan stays approved for payment another way. A PIN setup is locked. Report the suspected fraud to Safaricom and to
  your security officer.

### MfiInsiderNonPerformingLoan
A director or employee in the insider register has a loan classified substandard, doubtful or loss at the last closed
day. SASRA's circular of 24 November 2026 says a Sacco must not keep an insider with a non-performing loan owed to any
Sacco. The insider lending report on the Insiders and contingencies page lists the loan, its arrears and who approved it.
- Finance tells the CEO and the board chair the same day; recovery follows the normal collections process.
- The board decides on the insider's position. If they leave, finance or a supervisor ends the register entry with their
  last day, and the figure clears at the next close.
- This is not a system fault: nothing in the platform is blocked.

### MfiAuditChainBroken
**Critical: possible tampering.** A tenant's audit trail no longer verifies from a given link: a row
was changed or removed outside the application. Do not change anything. Preserve the database (take
a backup now and keep it), tell the security officer and the platform team, and compare with the
last backup that verifies (`mfi-restore-verify.sh --verify-only`). The log line
`AUDIT_CHAIN_BROKEN` names the tenant and link.

### MfiOutboxStuck
Events (SMS sends, M-Pesa requests, notifications) have waited over 10 minutes to be published. Check
the integration runtime and RabbitMQ. Nothing is lost: events are published when they come back.

### MfiSmsOverdue
Many SMS are overdue, or many failed. Check the SMS provider's status and the integration runtime log.
Payment confirmations are delayed meanwhile; members may call the branch.
