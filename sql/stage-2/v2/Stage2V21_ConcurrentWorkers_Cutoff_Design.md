# Stage 2 V2.1 — concurrent special/standard workers and cutoff policy

## Goal

Run one special REORGANIZE worker concurrently with eight standard V2.1
workers. The special queue must not hold standard workers idle. At
`StopStartingAt`, close admission and cancel in-flight work according to the
policy below.

This document records the agreed behavior. It is a design/implementation
contract, not a declaration that the SQL procedures have already been updated
or validated on SQL Server 2014.

## Worker topology

- 8 standard `usp_MaintenanceWorkerV21` sessions.
- Exactly 1 `usp_MaintenanceSpecialReorganize_Worker` session per execution,
  protected by its existing session-owned application lock.
- 1 unified watchdog session, independent from all workers; it monitors/cancels both the standard and special queues.
- Keep `MaxConcurrentRebuild = 3`, the shared
  `MaxParallelDopBudget = 48` test setting, task-level claiming, and the
  existing MAXDOP tiers unchanged.
- The special worker remains sequential: it claims and runs one special index
  REORGANIZE at a time.

## Admission and cutoff

Before `StopStartingAt`, workers may claim eligible work subject to the
existing task ordering and global resource budgets.

At/after `StopStartingAt`:

| Operation | Required behavior |
|---|---|
| REBUILD (standard) | Never KILL. Let the active command finish normally. |
| REORGANIZE (standard) | KILL the owning worker session after verifying SPID + login_time. |
| UPDATE_STATS (standard) | KILL the owning worker session after verifying SPID + login_time. |
| Special REORGANIZE | KILL the special worker session after verifying SPID + login_time. |
| Queued tasks not yet started | Mark Status=4; do not start them. |

For a killed REORGANIZE or UPDATE_STATS, wait until the exact SQL session has
disappeared (including rollback) before marking its task Status=4. Record an
explicit cancellation/unknown-outcome reason and elapsed time. Do not retry
these tasks automatically. A KILL must never be issued against an SPID unless
the current `sys.dm_exec_sessions.login_time` matches the value recorded when
the task was claimed.

A standard worker executing REBUILD is deliberately exempt. It may finish after
`StopStartingAt`; it must not claim another task afterward. If the worker
session is idle or has no active task, the watchdog must not kill it.

## Worker identity

Add nullable `WorkerLoginTime DATETIME` to
`dbo.MaintenanceTableTaskQueue`. When claiming a task, persist both
`WorkerSPID = @@SPID` and the matching
`sys.dm_exec_sessions.login_time`. Clear both fields when the task reaches a
normal terminal state. The special queue already has `WorkerLoginTime`.

## Special-table exclusion

Stage 1 / special preparation continues to remove standard REBUILD and
REORGANIZE tasks for special tables. Standard UPDATE_STATS for a special table
must not start while any matching special queue row is Status 0 or 1. This
prevents UPDATE_STATS from overlapping the special REORGANIZE sequence.
Other standard tables remain eligible throughout.

## Independent queue draining and finalization

Standard workers must not wait for the special queue to drain before exiting.
The special worker must not wait for the standard queue to drain.

Introduce one shared finalizer, protected by a transaction-owned application
lock scoped to SessionID. It may set CompletedAt and final status only when
both queues have no rows in Status 0 or 1:

- `MaintenanceTableTaskQueue`
- `MaintenanceSpecialReorganizeQueue`

Either the last standard worker or the special worker may call it after its
own queue drains. The finalizer must re-check both queues under the lock to
avoid races. It must not overwrite a still-running REBUILD or another active
operation. Preserve the existing admission-closed state (Status=4) while
REBUILDs are draining; once all work is terminal, final status is 3 if any
task failed (Status=3), otherwise 2. Status=4 task rows represent skipped or
cancelled work and are not automatically retried.

## Required implementation files

1. `Stage2V21_WorkerLoginTime_Migration.sql`
2. `Stage2V21_MaintenanceWorker.sql` — persist worker identity, remove
   special-queue waiting, defer special-table stats, stop admission at cutoff.
3. `Stage2V21_ConcurrentWorkers_Watchdog.sql` — cancel standard non-REBUILD
   and special work at cutoff; preserve active REBUILD sessions.
4. `Stage2V21_TryFinalizeExecution.sql` — shared race-safe finalizer.
5. `Stage2V2_SpecialReorganize_WorkerAndWatchdog.sql` — preserve the
   nonpartitioned-index fix (append PARTITION only for partitioned indexes)
   and call the shared finalizer after special queue drain. Its legacy special
   watchdog procedure is replaced with a fail-fast stub; the single unified
   watchdog is the only watchdog process in V2.1.
6. Update `README_V21_TaskParallelism.md` with installation order, launch
   commands, monitoring, cutoff behavior, and test cases.

## Acceptance tests on UT-PreProd

- One special worker and all eight standard workers are active concurrently.
- Standard work on unrelated tables progresses while the special queue has
  Status 0/1 rows.
- Standard UPDATE_STATS on the special table remains queued until its special
  queue is terminal.
- No more than three REBUILDs run concurrently.
- Sum of active standard task MaxDOP never exceeds the configured global budget.
- At cutoff, standard REORGANIZE and UPDATE_STATS sessions are cancelled;
  standard REBUILD sessions are not killed and are allowed to finish.
- The special REORGANIZE is cancelled at cutoff if still active.
- Queued work is marked Status=4 and no new operation starts.
- Finalization succeeds whichever queue drains first and is race-safe when
  both workers attempt finalization near-simultaneously.
- Verify rollback completion before watchdog marks a killed task terminal.
- Verify nonpartitioned special indexes execute without a PARTITION clause.
- Run only on a fresh Stage 1/Stage 2 SessionID; never reuse the interrupted
  execution.
