# Stage 2 V2.1 — task-level parallelism

V2.1 is additive. It keeps the V2 queue tables and the existing V2 procedures intact, and introduces separate worker/recovery procedures so the new scheduler can be tested without replacing the installed V2 worker.

## What changes

- A worker claims one MaintenanceTableTaskQueue row, not an entire table.
- Different tables can be processed concurrently as before.
- Within one table, REBUILD tasks are serialized.
- REORGANIZE tasks start only after all REBUILD tasks for that table are terminal and are serialized with each other.
- UPDATE_STATS tasks start only after all REBUILD and REORGANIZE tasks for that table are terminal.
- With global trace flag 7471 enabled, independent UPDATE_STATS tasks on the same table can run concurrently.
- Without global trace flag 7471, V2.1 automatically serializes UPDATE_STATS tasks within each table. Different tables can still run concurrently.
- Global MaxParallelDopBudget, MaxConcurrentRebuild, WorkersCount, and StopStartingAt are enforced.
- One special REORGANIZE worker and eight standard V2.1 workers are intended to run concurrently. Standard workers must not wait for the special queue to drain; either queue's last worker may invoke the shared finalizer after both queues become terminal.
- A successful REBUILD skips its corresponding index-statistics task unless that task is marked `IsForced=1` by the Force RUNSTAT table list.
- Force RUNSTAT tables update every column and index statistic regardless of the normal Stage 1 eligibility predicates; their index-statistics tasks are preserved after successful REBUILD.
- A grouped column-statistics task is identified only by TaskType='UPDATE_STATS' and StatsID, IndexID, StatsName all being NULL. It executes UPDATE STATISTICS ... WITH FULLSCAN, COLUMNS, MAXDOP = N.
- A malformed individual statistics task is rejected with a specific error instead of being mistaken for a grouped column-statistics task.

## SQL Server 2014 prerequisite: trace flag 7471

SQL Server 2014 requires global trace flag 7471 to run multiple UPDATE STATISTICS operations concurrently for different statistics on the same table. V2.1 detects the flag with DBCC TRACESTATUS (7471, -1).

The flag is global and must not be enabled automatically by the maintenance procedure. It can affect other workloads and Microsoft documents a potential increased deadlock risk when statistics are created and updated concurrently. If the DBA decides to use it, enable it only for the maintenance period, monitor the instance, and turn it off afterward. Prefer a startup parameter only if the flag is intended to remain enabled across restarts.

Check current state:

~~~sql
DBCC TRACESTATUS (7471, -1) WITH NO_INFOMSGS;
~~~

Enable globally (only after DBA approval):

~~~sql
DBCC TRACEON (7471, -1);
~~~

Disable globally after the maintenance period if it was enabled only for maintenance:

~~~sql
DBCC TRACEOFF (7471, -1);
~~~

## One-time installation order

Run deployment scripts in `ForReglament_UT`:

1. Confirm the base V2 schema is installed (`Stage2V2_TableAffinity_Schema.sql`).
2. Confirm the special queue/rule schema is installed (`Stage2V2_SpecialReorganize_SchemaAndPrepare.sql`).
3. `Stage2V21_WorkerLoginTime_Migration.sql` — adds nullable worker session login_time to the standard task queue.
4. `Stage2V21_ForceRunStats_Migration.sql` — adds `IsForced` to the task queue so forced index statistics are retained after REBUILD.
5. `Stage2V21_TaskParallelism_Index.sql` — additive task-claim index.
6. `Stage2V21_TryFinalizeExecution.sql` — shared race-safe finalizer.
7. `Stage2V21_MaintenanceWorker.sql` — creates `dbo.usp_MaintenanceWorkerV21`.
8. `Stage2V21_ConcurrentWorkers_Watchdog.sql` — creates `dbo.usp_MaintenanceWatchdogV21`.
9. `Stage2V21_RecoverWorker.sql` — creates `dbo.usp_MaintenanceRecoverWorkerV21`.
10. Reapply `Stage2V2_SpecialReorganize_WorkerAndWatchdog.sql` — installs the partition-aware special worker/watchdog integrated with the shared finalizer.

`Stage2V21_BuildTableQueue.sql` is an execution-time script, not a one-time deployment script. Run it for each fresh Stage 1 session after the deployment scripts are installed.

The existing `dbo.usp_MaintenanceWorkerV2` and `dbo.usp_MaintenanceRecoverWorkerV2` remain unchanged. The updated special worker replaces the previous special worker/watchdog definitions.

## Running a fresh test

Do not reuse a SessionID that already has MaintenanceExecution or queue rows. Run Stage 1 again to create a fresh session, then build the V2.1 queues with the updated Stage2V21_BuildTableQueue.sql.

Run each worker in a separate SSMS/DBeaver connection:

~~~sql
EXEC dbo.usp_MaintenanceWorkerV21
    @SessionID = 'PUT-FRESH-STAGE1-SESSION-ID-HERE',
    @WorkerNo = 1;
~~~

Repeat with WorkerNo = 2 through 8, subject to WorkersCount.

Do not run the old usp_MaintenanceWorkerV2 against a V2.1 test execution. Run the special REORGANIZE preparation and start the special worker on every maintenance execution alongside the eight V2.1 standard workers. The special worker checks the execution's WindowStartAt weekday and exits without work when no configured special table is scheduled. Standard workers process unrelated tables independently.

## Monitoring

Task distribution and status:

~~~sql
SELECT
    TableName, TaskType, Status, WorkerID, WorkerSPID, MaxDOP,
    StartedAt, CompletedAt, ErrorNumber, ErrorMessage
FROM dbo.MaintenanceTableTaskQueue
WHERE SessionID = 'PUT-SESSION-ID-HERE'
ORDER BY TableName, TaskOrder, TableTaskID;
~~~

Current global MAXDOP consumption:

~~~sql
SELECT
    SUM(CONVERT(INT, MaxDOP)) AS RunningDop,
    SUM(CASE WHEN TaskType = 'REBUILD' THEN 1 ELSE 0 END) AS RunningRebuilds,
    COUNT(*) AS RunningTasks
FROM dbo.MaintenanceTableTaskQueue
WHERE SessionID = 'PUT-SESSION-ID-HERE'
  AND Status = 1;
~~~

Worker SPIDs and active SQL requests:

~~~sql
SELECT
    t.WorkerID, t.WorkerSPID, t.TableName, t.TaskType, t.StatsName,
    r.status AS RequestStatus, r.command, r.cpu_time,
    r.total_elapsed_time / 1000.0 AS ElapsedSeconds,
    r.wait_type, r.blocking_session_id
FROM dbo.MaintenanceTableTaskQueue AS t
LEFT JOIN sys.dm_exec_requests AS r
    ON r.session_id = t.WorkerSPID
WHERE t.SessionID = 'PUT-SESSION-ID-HERE'
  AND t.Status = 1;
~~~

## Recovery

Only after confirming that the worker's SQL session is gone, run:

~~~sql
EXEC dbo.usp_MaintenanceRecoverWorkerV21
    @SessionID = 'PUT-SESSION-ID-HERE',
    @WorkerNo = 1;
~~~

An in-flight operation with unknown outcome is marked failed and is never automatically retried. Other queued tasks remain available to the remaining workers if the window is still open.

## Important test boundaries

- First validate on UT-PreProd, not PROD.
- Use a fresh Stage 1 session and a fresh V2 execution.
- Confirm DBCC TRACESTATUS before interpreting same-table concurrency.
- Confirm that different UPDATE_STATS rows on the same table have different WorkerID/SPID values when TF 7471 is enabled.
- Confirm the sum of active task MaxDOP values never exceeds MaxParallelDopBudget.
- Confirm no two REBUILD/REORGANIZE tasks for the same table overlap.
- Confirm the task order phases and successful REBUILD skip behavior.
- Do not consider the implementation production-ready until these tests pass on the target SQL Server build.


## Concurrent workers and cutoff policy (design contract)

The agreed behavior and acceptance tests are documented in
[Stage2V21_ConcurrentWorkers_Cutoff_Design.md](Stage2V21_ConcurrentWorkers_Cutoff_Design.md).

The additive worker identity migration is
[Stage2V21_WorkerLoginTime_Migration.sql](Stage2V21_WorkerLoginTime_Migration.sql).
It adds `WorkerLoginTime` to the standard task queue so the watchdog can verify
the exact SQL session before issuing KILL and protect against SPID reuse.

At `StopStartingAt`:
- queued tasks are not started and are marked Status=4;
- active standard REORGANIZE and UPDATE_STATS are cancelled after SPID/login_time
  verification and rollback completion;
- active special REORGANIZE is cancelled by the watchdog on the same basis;
- active standard REBUILD is never killed and is allowed to finish;
- no worker may claim another task after the cutoff.

**Implementation status:** the branch now includes the standard worker changes, standard watchdog, shared finalizer, and partition-aware special worker/watchdog. These changes have not yet been executed against SQL Server 2014. Do not start a new Stage 1 session until the scripts have been deployed and the static review plus deployment checks below are complete.

Standard watchdog job step (run in a separate SQL Agent session):

~~~sql
USE ForReglament_UT;
EXEC dbo.usp_MaintenanceWatchdogV21
    @SessionID = 'PUT-FRESH-SESSION-ID-HERE';
~~~

Special worker job step must use the explicit fresh SessionID:

~~~sql
USE ForReglament_UT;
EXEC dbo.usp_MaintenanceSpecialReorganize_Worker
    @SessionID = 'PUT-FRESH-SESSION-ID-HERE';
~~~

The old `dbo.usp_MaintenanceSpecialReorganize_Watchdog` procedure is replaced with a fail-fast stub in V2.1. Disable the old special-watchdog SQL Agent job; only `dbo.usp_MaintenanceWatchdogV21` is allowed to run. The unified watchdog handles special cancellation too.

Do not rely on automatic TargetDatabaseFilter resolution for a test run: historical Status=4 executions are retained and must never be selected accidentally.

Start all eight standard workers and the special worker on every execution as independent SQL Agent jobs/connections; the special worker exits when no work is scheduled for that weekday. Start exactly one watchdog job: `dbo.usp_MaintenanceWatchdogV21`. It manages both the standard and special queues at the cutoff; do not start a second special watchdog job. The unified watchdog waits until StopStartingAt, closes admission in both queues, cancels active standard REORGANIZE/UPDATE_STATS and special REORGANIZE using the recorded SPID/login_time pair, waits for the exact sessions/rollback to finish, and lets active standard REBUILDs finish.

The shared finalizer sets the execution terminal status only after both queues have no Status 0/1 rows. Status 4 on MaintenanceExecution is an admission-closed/draining state; it is not the final result.
