# Special REORGANIZE streams for _AccumRg44591 and _AccumRgTn44629

This is an additive extension to Stage 2 V2. It does not change the standard V2 worker.

## Schedule

The scenario is determined from `MaintenanceExecution.WindowStartAt`, not the current calendar date:

- Friday start (weekday offset 4 from Monday 1900-01-01): special REORGANIZE for `_AccumRg44591`.
- Saturday start (weekday offset 5): special REORGANIZE for `_AccumRgTn44629`.
- Other days: no special REORGANIZE queue.

Both tables remain eligible for their regular V2 UPDATE STATISTICS tasks every night. Standard REBUILD and REORGANIZE tasks for both tables are marked skipped by the preparation procedure.

## Candidate selection

The builder reads the schedule, page threshold, and fragmentation range from `ForReglament_UT.dbo.MaintenanceSpecialReorganizeRule`. The seed configures Friday for `dbo._AccumRg44591` and Saturday for `dbo._AccumRgTn44629`. The builder selects only:
- rowstore clustered/nonclustered indexes;
- enabled, non-hypothetical indexes with `ALLOW_PAGE_LOCKS = ON`;
- leaf-level `IN_ROW_DATA` partitions;
- at least 1,000 pages;
- fragmentation from 15% through 30%, inclusive, using SAMPLED physical statistics.

Stage 1 reads the same active configuration and marks these tables' index worklist rows as `SKIP`, preventing ordinary V2 REBUILD/REORGANIZE. It does not filter `StatsWorklist`; index and column statistics continue through regular V2 processing on every night.

Each eligible index partition is a separate queue item. No REBUILD is generated.

## Installation and execution order

Apply these scripts in the following order:

1. `sql/config/MaintenanceSpecialReorganizeRule_Seed.sql` in `ForReglament_UT`. It creates and seeds the schedule/configuration table.
2. Updated Stage 1 script (`Stage1_MaintenanceWorklists_UT-PreProd.sql` or `Stage1_MaintenanceWorklists_UT-PreProd_force_rebuild.sql`) in the target database. Both variants now mark special-table index actions as SKIP while continuing to populate their statistics normally.
3. `Stage2V2_SpecialReorganize_SchemaAndPrepare.sql` in `ForReglament_UT`.
4. `Stage2V2_SpecialReorganize_WorkerAndWatchdog.sql` in `ForReglament_UT`.

For each maintenance execution, after `Stage2V2_BuildTableQueue.sql` and before starting any standard or special workers, run:

```sql
USE ForReglament_UT;
EXEC dbo.usp_MaintenanceSpecialReorganize_Prepare
    @TargetDatabaseFilter = N'UT-PreProd';
```

This procedure:
- refuses to run after any standard V2 task has started;
- removes REBUILD/REORGANIZE tasks for the two special tables, preserving UPDATE_STATS;
- recalculates the queued duration estimate for those two table rows;
- creates the separate special queue only on the Friday/Saturday scenario.

For the V2.1 flow, start the special worker on every maintenance execution alongside the eight standard V2.1 workers. The worker checks the weekday derived from `MaintenanceExecution.WindowStartAt`; when no special table is scheduled, it exits without running REORGANIZE. Start exactly one watchdog for the execution: `dbo.usp_MaintenanceWatchdogV21`, which manages both the standard and special queues. Do not start the legacy `dbo.usp_MaintenanceSpecialReorganize_Watchdog` stub as a separate job.

Special worker job step:
```sql
USE ForReglament_UT;
EXEC dbo.usp_MaintenanceSpecialReorganize_Worker
    @SessionID = 'PUT-FRESH-SESSION-ID-HERE';
```

Unified watchdog job step:
```sql
USE ForReglament_UT;
EXEC dbo.usp_MaintenanceWatchdogV21
    @SessionID = 'PUT-FRESH-SESSION-ID-HERE';
```

The special worker is safe to start every run: it only processes a queue prepared for the matching weekday and otherwise exits without work.

## Time limit and cancellation

The worker starts no new index partition after `StopStartingAt`. The watchdog runs in a separate SQL Agent session. At the cutoff it kills the worker SPID only after verifying both SPID and `login_time`, then marks the interrupted item Status=4 (outcome unknown) and skips remaining items.

The watchdog must have permission to inspect `sys.dm_exec_sessions` / `sys.dm_exec_requests` and terminate the worker session (typically SQL Agent proxy/owner is sysadmin or has equivalent server permissions). If it cannot verify the worker session identity, it fails closed rather than claiming cancellation succeeded.

## Important

- Special work is intentionally outside `MaxParallelDopBudget` and `MaxConcurrentRebuild`.
- The watchdog is mandatory; do not run the special worker without it.
- This is a static implementation. It has not yet been executed against SQL Server 2014. Validate installation, SAMPLED DMV access, SQL Agent permissions, cancellation/rollback behavior, and the final maintenance status on UT-PreProd before production use.
- Stage 1 source worklists now explicitly mark special-table index rows as `SKIP`. Statistics are deliberately retained.
