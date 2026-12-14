# Stage 2 V2.1 — SQL Server Agent orchestration

Target database: \`Happywear_New\`  
Service database: \`ForReglament_UT\`  
SQL Server compatibility: SQL Server 2014

## Purpose

The orchestrator replaces the index/statistics maintenance chain with one controlled Stage 2 execution. SQL Server Agent runs the coordinator and starts independent child jobs so that the eight standard workers, the special REORGANIZE worker, and the unified watchdog can run concurrently.

The existing Stage 2 worker procedures remain the execution engine. The dispatch procedures resolve the one active \`MaintenanceExecution.SessionID\`; operators do not supply a SessionID.

## Job layout

- One orchestrator job.
- Eight standard worker jobs (WorkerNo 1–8).
- One special REORGANIZE worker job.
- One unified watchdog job.

The orchestrator performs these steps:

1. Preflight: latest Stage 1 session must be successful; no active Stage 2 execution or already-running child job may exist.
2. Run \`Stage2V21_BuildTableQueue.sql\` through \`sqlcmd\`. This builds the queues only; it does not execute maintenance.
3. Prepare the special REORGANIZE queue.
4. Start the watchdog, eight standard workers, and special worker asynchronously.
5. Wait for execution status 2 (success) or 3 (completed with errors). Status 4 is intermediate: active REBUILD commands are allowed to finish.

A Stage 2 result of status 3 fails the orchestrator job. The downstream maintenance-plan steps must therefore be configured to run only after the orchestrator succeeds.

## Deployment location

The CmdExec queue-build step expects this file on the SQL Server host:

\`C:\SQLMaintenance\ms-sql-maintenance\sql\stage-2\v2\Stage2V21_BuildTableQueue.sql\`

The SQL Server Agent service account must be able to read the repository directory. The \`sqlcmd\` utility must be installed and available in the SQL Server Agent CmdExec process PATH. The server token \`$(ESCAPE_SQUOTE(SRVR))\` is used for the connection target.

## Installation sequence

1. Copy the repository to the deployment directory above.
2. Install/review all existing Stage 2 V2.1 schema, migration, worker, watchdog, and special-worker scripts.
3. Run \`Stage2V21_AgentDispatch_Procedures.sql\` in \`ForReglament_UT\`. It creates only dispatch procedures.
4. Run \`Stage2V21_SQLAgentJobs_Install.sql\` from SSMS as a sysadmin. It creates 11 SQL Agent jobs, all disabled, without schedules.
5. Inspect the jobs and steps in SQL Server Agent. Verify the CmdExec command points to the deployment directory and that the Agent service account can read it.
6. Only after explicit approval and all runtime checks, run \`Stage2V21_SQLAgentJobs_Enable.sql\`. It enables the 11 jobs but creates no schedules and starts no job.

## Safety properties

- The install script does not create schedules.
- The install script creates all jobs disabled.
- The enable script only enables jobs; it does not start them.
- No Stage 2 maintenance command is executed by either installation script.
- The orchestrator rejects failed, annulled, missing, or stale Stage 1 sessions.
- More than one active Stage 2 execution is treated as an error; no arbitrary SessionID is selected.
- Child jobs that start just after the execution has already finalized exit as no-ops.
- The watchdog must remain active until the execution reaches a final status. If it exits prematurely, the orchestrator fails rather than waiting indefinitely.

## Not yet configured

The orchestrator job is standalone and has no schedule. It is not yet attached to the existing Maintenance Plan job. To preserve the later Maintenance Plan steps, a separate integration step must start this orchestrator and wait for its outcome at the exact position where the old index/statistics chain is being replaced. The existing Maintenance Plan job name and its step order must be inspected before that integration is authored.

## Validation boundary

These scripts have only been statically reviewed. They have not been installed or executed on the production SQL Server. SQL Server 2014 runtime validation and a controlled non-production execution are required before enabling or scheduling production jobs.
