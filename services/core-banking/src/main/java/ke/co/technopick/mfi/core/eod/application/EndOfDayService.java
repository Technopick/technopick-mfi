package ke.co.technopick.mfi.core.eod.application;

import java.math.BigDecimal;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import javax.sql.DataSource;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.util.List;
import java.util.UUID;
import ke.co.technopick.mfi.core.accounting.application.ReconciliationService;
import ke.co.technopick.mfi.core.lending.application.GuarantorCallService;
import ke.co.technopick.mfi.core.messaging.persistence.Outbox;
import ke.co.technopick.mfi.core.savings.application.SavingsInterestService;
import ke.co.technopick.mfi.core.savings.application.SavingsInterestService.AccrualGroup;
import ke.co.technopick.mfi.core.savings.application.SavingsInterestService.AccrualResult;
import ke.co.technopick.mfi.core.savings.application.SavingsInterestService.PostingResult;
import ke.co.technopick.mfi.core.savings.domain.SavingsInterest;
import ke.co.technopick.mfi.core.tenancy.persistence.TenantSession;
import ke.co.technopick.mfi.core.accounting.application.RecurringJournalService;
import ke.co.technopick.mfi.core.termdeposits.application.FixedDepositEndOfDayStep;
import ke.co.technopick.mfi.core.termdeposits.application.FixedDepositService.ClosureResult;
import ke.co.technopick.mfi.core.notification.application.NotificationService;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Service;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * Closes the business day (ADR-0019, ADR-0020). Steps, each in its own transaction so a crash
 * resumes without double posting: start (or resume) the run; for each active loan accrue interest,
 * charge penalties and snapshot arrears; accrue savings interest per product and branch; credit
 * interest to accounts on the last day of the month; accrue fixed-deposit interest and close deposits
 * maturing on the next date (ADR-0041); post recurring journals due today and reversals due by today
 * (ADR-0065); record the subledger-to-control
 * reconciliation (ADR-0024); then complete the run and move the business
 * date forward one day. The database refuses to complete while any till is open (V18) and refuses
 * to move the date before the run has completed (V4).
 *
 * <p>Only one process runs a tenant's end of day at a time (ADR-0029): the run holds a PostgreSQL
 * session-level advisory lock on a dedicated connection for its whole duration. If the process
 * dies, its connection closes and the lock is released, so a run left RUNNING without its lock was
 * interrupted and is resumed at once; a run whose lock is held is never resumed, however long it
 * takes. (This replaces the earlier rule that treated a run older than 10 minutes as interrupted,
 * which could start a second run beside a long but live one.)
 */
@Service
public class EndOfDayService {

    /** SQL that is true while some session holds the tenant's end-of-day lock. */
    static final String LOCK_HELD = """
            WITH k AS (SELECT hashtextextended('mfi:eod:' || CAST(:t AS text), 0) AS v)
            SELECT EXISTS (SELECT 1 FROM pg_locks l, k WHERE l.locktype = 'advisory' AND l.objsubid = 1 AND l.granted
                              AND l.classid = ((k.v >> 32) & 4294967295)::oid AND l.objid = (k.v & 4294967295)::oid)
            """;

    public record OpenTill(String tillCode, String teller, String status) { }

    public record EndOfDayStatus(LocalDate businessDate, String runStatus, OffsetDateTime runStartedAt, String failureReason,
                                 List<OpenTill> openTills, int activeLoans, boolean interestPostingDay,
                                 LocalDate lastClosedDate, boolean runInProgress) { }

    public record EndOfDaySummary(LocalDate closedDate, LocalDate newBusinessDate, int loansProcessed,
                                  String loanInterestAccrued, String penaltiesCharged, int loansInArrears,
                                  int loansClosed, String creditApplied, int reconciliationDifferences,
                                  int accountsAccrued,
                                  String interestAccrued, int accountsCredited, String interestCredited,
                                  String taxWithheld, int fixedDepositsAccrued, String fixedDepositInterestAccrued,
                                  int fixedDepositsMatured, int fixedDepositsRolledOver, int recurringJournalsPosted,
                                  int journalsReversed, int scheduledJournalFailures, StepTimings timings) { }

    /** How long each step of the run took, in milliseconds (for operations and load testing). */
    public record StepTimings(long loansMs, long savingsAccrualMs, long interestCreditMs, long fixedDepositsMs, long closeMs,
                              long totalMs) { }

    private static final org.slf4j.Logger log = org.slf4j.LoggerFactory.getLogger(EndOfDayService.class);

    private final JdbcClient jdbc;
    private final TenantSession session;
    private final SavingsInterestService interest;
    private final LoanEndOfDayStep loans;
    private final ReconciliationService reconciliation;
    private final Outbox outbox;
    private final TransactionTemplate tx;
    private final DataSource dataSource;
    private final NotificationService notifications;
    private final FixedDepositEndOfDayStep fixedDeposits;
    private final GuarantorCallService guarantees;
    private final RecurringJournalService recurringJournals;

    public EndOfDayService(JdbcClient jdbc, TenantSession session, SavingsInterestService interest, LoanEndOfDayStep loans,
                           ReconciliationService reconciliation, Outbox outbox, PlatformTransactionManager transactions,
                           DataSource dataSource, NotificationService notifications, FixedDepositEndOfDayStep fixedDeposits,
                           GuarantorCallService guarantees, RecurringJournalService recurringJournals) {
        this.guarantees = guarantees;
        this.recurringJournals = recurringJournals;
        this.fixedDeposits = fixedDeposits;
        this.notifications = notifications;
        this.dataSource = dataSource;
        this.reconciliation = reconciliation;
        this.loans = loans;
        this.jdbc = jdbc;
        this.session = session;
        this.interest = interest;
        this.outbox = outbox;
        this.tx = new TransactionTemplate(transactions);
    }

    public EndOfDayStatus status(UUID tenantId) {
        return tx.execute(s -> {
            session.bind(tenantId);
            return readStatus();
        });
    }

    /** True while some process holds this tenant's end-of-day lock (that is, a run is really in progress). */
    public boolean inProgress(UUID tenantId) {
        return Boolean.TRUE.equals(jdbc.sql(LOCK_HELD).param("t", tenantId.toString()).query(Boolean.class).single());
    }

    public EndOfDaySummary run(UUID tenantId, String actor) {
        return run(tenantId, actor, () -> { });
    }

    /** Runs end of day; {@code whileLocked} runs first, once this process holds the tenant's run lock. */
    public EndOfDaySummary run(UUID tenantId, String actor, Runnable whileLocked) {
        Connection lock;
        try {
            lock = dataSource.getConnection();
        } catch (SQLException e) {
            throw new IllegalStateException("no database connection for the end-of-day lock", e);
        }
        boolean held = false;
        try {
            held = tryLock(lock, "SELECT pg_try_advisory_lock(hashtextextended(?, 0))", tenantId);
            if (!held) {
                throw new EndOfDayRunningException("end of day is already running for this tenant");
            }
            whileLocked.run();
            return runLocked(tenantId, actor);
        } finally {
            release(lock, held, tenantId);
        }
    }

    private static boolean tryLock(Connection c, String sql, UUID tenantId) {
        try (PreparedStatement st = c.prepareStatement(sql)) {
            st.setString(1, "mfi:eod:" + tenantId);
            try (ResultSet rs = st.executeQuery()) {
                return rs.next() && rs.getBoolean(1);
            }
        } catch (SQLException e) {
            throw new IllegalStateException("could not take the end-of-day lock", e);
        }
    }

    private static void release(Connection c, boolean held, UUID tenantId) {
        try {
            if (held && !tryLock(c, "SELECT pg_advisory_unlock(hashtextextended(?, 0))", tenantId)) {
                throw new IllegalStateException("end-of-day lock was not held at release");
            }
            c.close();
        } catch (RuntimeException | SQLException e) {
            // Never hand a connection that may still hold the lock back to the pool: drop it, which ends the session.
            log.error("EOD lock release failed for tenant {}; discarding the connection", tenantId, e);
            try {
                c.abort(Runnable::run);
            } catch (SQLException ignored) {
                log.warn("could not abort the end-of-day lock connection", ignored);
            }
        }
    }

    private EndOfDaySummary runLocked(UUID tenantId, String actor) {
        LocalDate date = tx.execute(s -> {
            session.bind(tenantId);
            EndOfDayStatus st = readStatus();
            if (!st.openTills().isEmpty()) {
                throw new EndOfDayBlockedException("close and balance every till first: " + st.openTills().stream()
                        .map(t -> t.tillCode() + " (" + t.teller() + ", " + t.status() + ")").toList());
            }
            if (jdbc.sql("""
                    SELECT count(*) FROM ledger.accounting_period WHERE status = 'OPEN' AND :d BETWEEN start_date AND end_date
                    """).param("d", st.businessDate().plusDays(1)).query(Integer.class).single() == 0) {
                throw new EndOfDayBlockedException("there is no open accounting period for " + st.businessDate().plusDays(1)
                        + "; finance must open it before the day can close");
            }
            // RUNNING here means an earlier process died mid-run (this process holds the lock): resume it.
            if (st.runStatus() == null) {
                jdbc.sql("INSERT INTO ledger.eod_run (tenant_id, business_date) VALUES (:t, :d)")
                    .param("t", tenantId).param("d", st.businessDate()).update();
            } else if ("FAILED".equals(st.runStatus())) {
                jdbc.sql("UPDATE ledger.eod_run SET status = 'RUNNING', failure_reason = NULL WHERE business_date = :d")
                    .param("d", st.businessDate()).update();
            } else if ("COMPLETED".equals(st.runStatus())) {
                throw new IllegalStateException("end of day for " + st.businessDate() + " completed but the date did not move");
            }
            return st.businessDate();
        });
        long t0 = System.nanoTime();
        try {
            int loansDone = 0;
            int inArrears = 0;
            int closedLoans = 0;
            BigDecimal credit = BigDecimal.ZERO.setScale(2);
            BigDecimal loanInterest = BigDecimal.ZERO.setScale(2);
            BigDecimal penalties = BigDecimal.ZERO.setScale(2);
            List<UUID> loanIds = tx.execute(s -> {
                session.bind(tenantId);
                return loans.loansToProcess(date);
            });
            for (UUID loanId : loanIds) {
                LoanEndOfDayStep.LoanResult r = tx.execute(s -> {
                    session.bind(tenantId);
                    return loans.process(tenantId, loanId, date, actor);
                });
                credit = credit.add(r.creditApplied().amount());
                closedLoans += r.closed() ? 1 : 0;
                if (r.processed() && !r.closed()) {
                    loansDone++;
                    loanInterest = loanInterest.add(r.interestAccrued().amount());
                    penalties = penalties.add(r.penalties().amount());
                    inArrears += r.daysPastDue() > 0 ? 1 : 0;
                }
            }
            // ADR-0044: guarantee locks follow the principal still outstanding, when the tenant chose that
            int relocked = tx.execute(s -> guarantees.releaseAsRepaid(tenantId, date, actor));
            if (relocked > 0) {
                log.info("EOD {}: {} guarantee lock(s) lowered as loans were repaid", date, relocked);
            }
            long t1 = System.nanoTime();
            int accrued = 0;
            BigDecimal accruedAmount = BigDecimal.ZERO.setScale(2);
            List<AccrualGroup> groups = tx.execute(s -> {
                session.bind(tenantId);
                return interest.accrualGroups(date);
            });
            for (AccrualGroup g : groups) {
                AccrualResult r = tx.execute(s -> {
                    session.bind(tenantId);
                    return interest.accrue(tenantId, g, date, actor);
                });
                accrued += r.accounts();
                accruedAmount = accruedAmount.add(r.amount());
            }
            long t2 = System.nanoTime();
            int credited = 0;
            BigDecimal net = BigDecimal.ZERO.setScale(2);
            BigDecimal tax = BigDecimal.ZERO.setScale(2);
            if (SavingsInterest.isPostingDay(date)) {
                List<UUID> accounts = tx.execute(s -> {
                    session.bind(tenantId);
                    return interest.accountsToCredit(date);
                });
                for (UUID account : accounts) {
                    PostingResult r = tx.execute(s -> {
                        session.bind(tenantId);
                        return interest.credit(tenantId, account, date, actor);
                    });
                    credited++;
                    net = net.add(r.net());
                    tax = tax.add(r.tax());
                }
            }
            long t3 = System.nanoTime();
            int fdAccrued = 0;
            BigDecimal fdInterest = BigDecimal.ZERO.setScale(2);
            List<FixedDepositEndOfDayStep.AccrualGroup> fdGroups = tx.execute(s -> {
                session.bind(tenantId);
                return fixedDeposits.accrualGroups(date);
            });
            for (FixedDepositEndOfDayStep.AccrualGroup g : fdGroups) {
                FixedDepositEndOfDayStep.AccrualResult r = tx.execute(s -> {
                    session.bind(tenantId);
                    return fixedDeposits.accrue(tenantId, g, date, actor);
                });
                fdAccrued += r.deposits();
                fdInterest = fdInterest.add(r.amount());
            }
            int fdMatured = 0;
            int fdRolled = 0;
            List<UUID> fdDue = tx.execute(s -> {
                session.bind(tenantId);
                return fixedDeposits.maturing(date);
            });
            for (UUID depositId : fdDue) {
                ClosureResult r = tx.execute(s -> {
                    session.bind(tenantId);
                    return fixedDeposits.mature(tenantId, depositId, date, actor);
                });
                fdMatured++;
                fdRolled += r.newDepositNumber() == null ? 0 : 1;
            }
            // Recurring journals due today, then reversals due by today (ADR-0065). A failure is recorded and shown,
            // and the close carries on: one closed account must not stop the institution's day.
            int journalsPosted = 0;
            int journalsReversed = 0;
            int journalFailures = 0;
            List<UUID> recurringDue = tx.execute(s -> {
                session.bind(tenantId);
                return recurringJournals.due(date);
            });
            for (UUID recurringId : recurringDue) {
                try {
                    tx.executeWithoutResult(s -> {
                        session.bind(tenantId);
                        recurringJournals.postOccurrence(tenantId, recurringId, date, actor);
                    });
                    journalsPosted++;
                } catch (RuntimeException e) {
                    journalFailures++;
                    log.warn("EOD {} recurring journal {} not posted: {}", date, recurringId, e.getMessage());
                    tx.executeWithoutResult(s -> {
                        session.bind(tenantId);
                        recurringJournals.recordFailure(tenantId, RecurringJournalService.FailureKind.RECURRING, recurringId, date,
                                e.getMessage());
                    });
                }
            }
            List<UUID> reversalsDue = tx.execute(s -> {
                session.bind(tenantId);
                return recurringJournals.reversalsDue(date);
            });
            for (UUID journalId : reversalsDue) {
                try {
                    tx.executeWithoutResult(s -> {
                        session.bind(tenantId);
                        recurringJournals.reverse(tenantId, journalId, date, actor);
                    });
                    journalsReversed++;
                } catch (RuntimeException e) {
                    journalFailures++;
                    log.warn("EOD {} reversal of manual journal {} not posted: {}", date, journalId, e.getMessage());
                    tx.executeWithoutResult(s -> {
                        session.bind(tenantId);
                        recurringJournals.recordFailure(tenantId, RecurringJournalService.FailureKind.REVERSAL, journalId, date,
                                e.getMessage());
                    });
                }
            }
            int journalsPostedCount = journalsPosted;
            int journalsReversedCount = journalsReversed;
            int journalFailureCount = journalFailures;
            long t3b = System.nanoTime();
            int fdAccruedCount = fdAccrued;
            BigDecimal fdInterestTotal = fdInterest;
            int fdMaturedCount = fdMatured;
            int fdRolledCount = fdRolled;
            int loanCount = loansDone;
            int closedCount = closedLoans;
            BigDecimal creditTotal = credit;
            int arrearsCount = inArrears;
            BigDecimal loanInterestTotal = loanInterest;
            BigDecimal penaltyTotal = penalties;
            int accruedAccounts = accrued;
            BigDecimal accruedTotal = accruedAmount;
            int creditedAccounts = credited;
            BigDecimal creditedNet = net;
            BigDecimal taxTotal = tax;
            EndOfDaySummary done = tx.execute(s -> {
                session.bind(tenantId);
                int differences = (int) reconciliation.record(tenantId, date).stream()
                    .filter(r -> !r.reconciled()).count();
                // Loan reminders for the next morning, in the closing transaction (ADR-0035).
                notifications.loanReminders(date, actor);
                int processedToday = jdbc.sql("SELECT count(*) FROM lending.arrears_snapshot WHERE as_of = :d")
                    .param("d", date).query(Integer.class).single();
                jdbc.sql("UPDATE ledger.eod_run SET status = 'COMPLETED', loans_processed = :n WHERE business_date = :d")
                    .param("n", processedToday).param("d", date).update();
                jdbc.sql("UPDATE tenancy.business_date SET current_date_ = current_date_ + 1").update();
                outbox.record(tenantId, "BusinessDayClosed", "eod_run", tenantId + ":" + date,
                        "{\"closedDate\":\"%s\",\"newBusinessDate\":\"%s\",\"loansProcessed\":%d,\"loanInterestAccrued\":\"%s\",\"penaltiesCharged\":\"%s\",\"interestAccrued\":\"%s\",\"interestCredited\":\"%s\",\"reconciliationDifferences\":%d}"
                                .formatted(date, date.plusDays(1), processedToday, loanInterestTotal.toPlainString(),
                                        penaltyTotal.toPlainString(), accruedTotal.toPlainString(), creditedNet.toPlainString(),
                                        differences),
                        "eod:" + date);
                return new EndOfDaySummary(date, date.plusDays(1), loanCount, loanInterestTotal.toPlainString(),
                        penaltyTotal.toPlainString(), arrearsCount, closedCount, creditTotal.toPlainString(), differences,
                        accruedAccounts, accruedTotal.toPlainString(),
                        creditedAccounts, creditedNet.toPlainString(), taxTotal.toPlainString(), fdAccruedCount,
                        fdInterestTotal.toPlainString(), fdMaturedCount, fdRolledCount, journalsPostedCount, journalsReversedCount,
                        journalFailureCount, null);
            });
            long t4 = System.nanoTime();
            StepTimings timings = new StepTimings(ms(t1 - t0), ms(t2 - t1), ms(t3 - t2), ms(t3b - t3), ms(t4 - t3b), ms(t4 - t0));
            log.info("EOD {} closed in {} ms (loans {}, savings accrual {}, interest credit {}, fixed deposits {}, reconciliation and close {})",
                    date, timings.totalMs(), timings.loansMs(), timings.savingsAccrualMs(), timings.interestCreditMs(),
                    timings.fixedDepositsMs(), timings.closeMs());
            return new EndOfDaySummary(done.closedDate(), done.newBusinessDate(), done.loansProcessed(),
                    done.loanInterestAccrued(), done.penaltiesCharged(), done.loansInArrears(), done.loansClosed(),
                    done.creditApplied(), done.reconciliationDifferences(), done.accountsAccrued(), done.interestAccrued(),
                    done.accountsCredited(), done.interestCredited(), done.taxWithheld(), done.fixedDepositsAccrued(),
                    done.fixedDepositInterestAccrued(), done.fixedDepositsMatured(), done.fixedDepositsRolledOver(),
                    done.recurringJournalsPosted(), done.journalsReversed(), done.scheduledJournalFailures(), timings);
        } catch (RuntimeException e) {
            String reason = e.getMessage() == null ? e.getClass().getSimpleName() : e.getMessage();
            tx.executeWithoutResult(s -> {
                session.bind(tenantId);
                jdbc.sql("UPDATE ledger.eod_run SET status = 'FAILED', failure_reason = :r WHERE business_date = :d AND status = 'RUNNING'")
                    .param("r", reason.length() > 500 ? reason.substring(0, 500) : reason).param("d", date).update();
            });
            throw e;
        }
    }

    private static long ms(long nanos) {
        return nanos / 1_000_000;
    }

    private EndOfDayStatus readStatus() {
        LocalDate date = jdbc.sql("SELECT current_date_ FROM tenancy.business_date").query(LocalDate.class).optional()
            .orElseThrow(() -> new IllegalStateException("tenant has no business date configured"));
        record Run(String status, OffsetDateTime startedAt, String reason) { }
        Run run = jdbc.sql("SELECT status, started_at, failure_reason FROM ledger.eod_run WHERE business_date = :d")
            .param("d", date)
            .query((rs, i) -> new Run(rs.getString(1), rs.getObject(2, OffsetDateTime.class), rs.getString(3)))
            .optional().orElse(new Run(null, null, null));
        List<OpenTill> tills = jdbc.sql("""
                SELECT t.till_code, s.teller, s.status FROM savings.till_session s
                  JOIN savings.till t ON t.tenant_id = s.tenant_id AND t.till_id = s.till_id
                 WHERE s.status <> 'CLOSED' ORDER BY t.till_code
                """)
            .query((rs, i) -> new OpenTill(rs.getString(1), rs.getString(2), rs.getString(3))).list();
        int loans = jdbc.sql("SELECT count(*) FROM lending.loan WHERE status = 'ACTIVE'").query(Integer.class).single();
        LocalDate last = jdbc.sql("SELECT max(business_date) FROM ledger.eod_run WHERE status = 'COMPLETED'")
            .query(LocalDate.class).optional().orElse(null);
        String tenant = jdbc.sql("SELECT CAST(tenancy.current_tenant() AS text)").query(String.class).single();
        boolean live = Boolean.TRUE.equals(jdbc.sql(LOCK_HELD).param("t", tenant).query(Boolean.class).single());
        return new EndOfDayStatus(date, run.status(), run.startedAt(), run.reason(), tills, loans,
                SavingsInterest.isPostingDay(date), last, live);
    }
}
