# Special REORGANIZE streams for _AccumRg44591 and _AccumRgTn44629

This is an additive extension to Stage 2 V2. It does not change the standard V2 worker.

## Schedule

The scenario is determined from `MaintenanceExecution.WindowStartAt`, not the current calendar date:

- Friday start (weekday offset 4 from Monday 1900-01-01): special REORGANIZE for `_AccumRg44591`.
- Saturday start (weekday offset 5): special REORGANIZE for `_AccumRgTn44629`.
- Other days: no special REORGANIZE queue.

Both tables remain eligible for their regular V2 UPDATE STATISTICS tasks every night. Standard REBUILD and REORGANIZE tasks for both tables are marked skipped by the preparation procedure.

## Candidate selection

The builder selects only:
- rowstore clustered/nonclustered indexes;
- enabled, non-hypothetical indexes with `ALLOW_PAGE_LOCKS = ON`;
- leaf-level `IN_ROW_DATA` partitions;
- at least 1,000 pages;
- fragmentation from 15% through 30%, inclusive, using SAMPLED physical statistics.

Each eligible index partition is a separate queue item. No REBUILD is generated.

## Installation and execution order

Apply these scripts in `ForReglament_UT` after the ordinary V2 schema and procedures:

1. `Stage2V2_SpecialReorganize_SchemaAndPrepare.sql`
2. `Stage2V2_SpecialReorganize_WorkerAndWatchdog.sql`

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

Then start these two SQL Agent jobs in parallel with the eight ordinary V2 worker jobs:

Worker job step:
```sql
USE ForReglament_UT;
EXEC dbo.usp_MaintenanceSpecialReorganize_Worker
    @TargetDatabaseFilter = N'UT-PreProd';
```

Watchdog job step:
```sql
USE ForReglament_UT;
EXEC dbo.usp_MaintenanceSpecialReorganize_Watchdog
    @TargetDatabaseFilter = N'UT-PreProd';
```

On other nights both procedures are no-ops because the special queue is empty.

## Time limit and cancellation

The worker starts no new index partition after `StopStartingAt`. The watchdog runs in a separate SQL Agent session. At the cutoff it kills the worker SPID only after verifying both SPID and `login_time`, then marks the interrupted item Status=4 (outcome unknown) and skips remaining items.

The watchdog must have permission to inspect `sys.dm_exec_sessions` / `sys.dm_exec_requests` and terminate the worker session (typically SQL Agent proxy/owner is sysadmin or has equivalent server permissions). If it cannot verify the worker session identity, it fails closed rather than claiming cancellation succeeded.

## Important

- Special work is intentionally outside `MaxParallelDopBudget` and `MaxConcurrentRebuild`.
- The watchdog is mandatory; do not run the special worker without it.
- This is a static implementation. It has not yet been executed against SQL Server 2014. Validate installation, SAMPLED DMV access, SQL Agent permissions, cancellation/rollback behavior, and the final maintenance status on UT-PreProd before production use.
- The current implementation removes standard index operations at the V2 queue-preparation stage. The Stage 1 source worklists are not yet filtered at source; that is a remaining follow-up if the requirement is that those rows must also be absent from Stage 1 reports.
