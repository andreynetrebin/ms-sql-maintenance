/*
    STAGE 2 V2.1 — SQL SERVER AGENT JOBS
    SQL Server 2014 compatible.
    Target database: Happywear_New
    Service database: ForReglament_UT

    SAFETY:
      * Creates 10 child jobs and one orchestrator job.
      * All jobs are created DISABLED.
      * No schedules are created.
      * This script does not start any job and does not execute maintenance.
      * Enablement/scheduling is a separate, later approval step.

    Run from SSMS as a sysadmin after:
      1. Stage 2 V2.1 schema/migrations are installed.
      2. Standard worker and unified watchdog are installed.
      3. Special REORGANIZE worker is installed.
      4. Stage2V21_AgentDispatch_Procedures.sql is installed.
*/
USE [msdb];
GO
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

DECLARE @TargetDatabase SYSNAME = N'Happywear_New';
DECLARE @ServiceDatabase SYSNAME = N'ForReglament_UT';
DECLARE @RootPath NVARCHAR(260) = N'C:\SQLMaintenance\ms-sql-maintenance';
DECLARE @BuildQueuePath NVARCHAR(4000) =
    @RootPath + N'\sql\stage-2\v2\Stage2V21_BuildTableQueue.sql';

DECLARE @OrchestratorJob SYSNAME =
    N'MS SQL Maintenance V2.1 - Happywear_New - Orchestrator';
DECLARE @WatchdogJob SYSNAME =
    N'MS SQL Maintenance V2.1 - Happywear_New - Watchdog';
DECLARE @SpecialWorkerJob SYSNAME =
    N'MS SQL Maintenance V2.1 - Happywear_New - Special REORGANIZE';

DECLARE @i INT;
DECLARE @JobName SYSNAME;
DECLARE @Command NVARCHAR(MAX);
DECLARE @JobId UNIQUEIDENTIFIER;

IF DB_ID(@ServiceDatabase) IS NULL
    THROW 51920, N'Не найдена служебная база ForReglament_UT.', 1;

IF OBJECT_ID(N'ForReglament_UT.dbo.usp_MaintenanceResolveExecutionV21', N'P') IS NULL
   OR OBJECT_ID(N'ForReglament_UT.dbo.usp_MaintenancePrepareSpecialQueueV21_Auto', N'P') IS NULL
   OR OBJECT_ID(N'ForReglament_UT.dbo.usp_MaintenanceWorkerV21_Auto', N'P') IS NULL
   OR OBJECT_ID(N'ForReglament_UT.dbo.usp_MaintenanceSpecialReorganizeWorkerV21_Auto', N'P') IS NULL
   OR OBJECT_ID(N'ForReglament_UT.dbo.usp_MaintenanceWatchdogV21_Auto', N'P') IS NULL
    THROW 51921, N'Сначала установите все SQL Agent dispatch procedures V2.1.', 1;

/* Refuse to overwrite any existing job with one of the reserved names. */
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @OrchestratorJob)
   OR EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @WatchdogJob)
   OR EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @SpecialWorkerJob)
    THROW 51922, N'Одно из зарезервированных имён SQL Agent Job уже существует. Установка остановлена без изменений.', 1;

SET @i = 1;
WHILE @i <= 8
BEGIN
    SET @JobName = N'MS SQL Maintenance V2.1 - Happywear_New - Worker '
        + RIGHT(N'0' + CONVERT(NVARCHAR(2), @i), 2);

    IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @JobName)
        THROW 51923, N'Одно из имён стандартных Worker Job уже существует. Установка остановлена без изменений.', 1;

    SET @i += 1;
END;

/* 8 standard worker jobs. They are disabled and have no schedules. */
SET @i = 1;
WHILE @i <= 8
BEGIN
    SET @JobName = N'MS SQL Maintenance V2.1 - Happywear_New - Worker '
        + RIGHT(N'0' + CONVERT(NVARCHAR(2), @i), 2);

    EXEC msdb.dbo.sp_add_job
        @job_name = @JobName,
        @enabled = 0,
        @description = N'Stage 2 V2.1 standard worker. Disabled until explicit production approval.';

    SET @Command =
        N'EXEC dbo.usp_MaintenanceWorkerV21_Auto '
        + N'@TargetDatabase = N''' + @TargetDatabase + N''', '
        + N'@WorkerNo = ' + CONVERT(NVARCHAR(10), @i) + N';';

    EXEC msdb.dbo.sp_add_jobstep
        @job_name = @JobName,
        @step_name = N'Run standard worker',
        @subsystem = N'TSQL',
        @database_name = @ServiceDatabase,
        @command = @Command,
        @on_success_action = 1,
        @on_fail_action = 2;

    EXEC msdb.dbo.sp_add_jobserver
        @job_name = @JobName,
        @server_name = N'(LOCAL)';

    SET @i += 1;
END;

/* Unified watchdog: must run concurrently with all workers. */
EXEC msdb.dbo.sp_add_job
    @job_name = @WatchdogJob,
    @enabled = 0,
    @description = N'Stage 2 V2.1 unified watchdog for standard and special queues. Disabled until explicit production approval.';

EXEC msdb.dbo.sp_add_jobstep
    @job_name = @WatchdogJob,
    @step_name = N'Run unified watchdog',
    @subsystem = N'TSQL',
    @database_name = @ServiceDatabase,
    @command = N'EXEC dbo.usp_MaintenanceWatchdogV21_Auto @TargetDatabase = N''Happywear_New'';',
    @on_success_action = 1,
    @on_fail_action = 2;

EXEC msdb.dbo.sp_add_jobserver
    @job_name = @WatchdogJob,
    @server_name = N'(LOCAL)';

/* Dedicated special REORGANIZE worker. */
EXEC msdb.dbo.sp_add_job
    @job_name = @SpecialWorkerJob,
    @enabled = 0,
    @description = N'Stage 2 V2.1 special REORGANIZE worker. Disabled until explicit production approval.';

EXEC msdb.dbo.sp_add_jobstep
    @job_name = @SpecialWorkerJob,
    @step_name = N'Run special REORGANIZE worker',
    @subsystem = N'TSQL',
    @database_name = @ServiceDatabase,
    @command = N'EXEC dbo.usp_MaintenanceSpecialReorganizeWorkerV21_Auto @TargetDatabase = N''Happywear_New'';',
    @on_success_action = 1,
    @on_fail_action = 2;

EXEC msdb.dbo.sp_add_jobserver
    @job_name = @SpecialWorkerJob,
    @server_name = N'(LOCAL)';

/* Main orchestrator. It is also disabled and has no schedule. */
EXEC msdb.dbo.sp_add_job
    @job_name = @OrchestratorJob,
    @enabled = 0,
    @description = N'Stage 2 V2.1 orchestrator for Happywear_New. Creates queues, starts parallel child jobs, and waits for final status. No schedule is installed.';

/* Step 1: fail closed before creating an execution or starting child jobs. */
SET @Command = N'
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @Stage1SessionID UNIQUEIDENTIFIER;
DECLARE @Stage1Status TINYINT;
DECLARE @Stage1ErrorNumber INT;
DECLARE @ChildJobsRunning INT;

SELECT TOP (1)
    @Stage1SessionID = SessionID,
    @Stage1Status = Status,
    @Stage1ErrorNumber = ErrorNumber
FROM dbo.MaintenanceSession
WHERE TargetDatabase = N''Happywear_New''
  AND StartedAt >= DATEADD(HOUR, -12, SYSDATETIME())
ORDER BY StartedAt DESC, SessionID DESC;

IF @Stage1SessionID IS NULL
    THROW 51924, N''За последние 12 часов не найдена Stage1-сессия Happywear_New.'', 1;

IF @Stage1Status <> 2 OR @Stage1ErrorNumber IS NOT NULL
    THROW 51925, N''Последняя Stage1-сессия не завершилась успешно. Stage2 не запускается.'', 1;

IF EXISTS
(
    SELECT 1 FROM dbo.MaintenanceExecution
    WHERE TargetDatabase = N''Happywear_New''
      AND Status IN (0, 1, 4)
)
    THROW 51926, N''Для Happywear_New уже существует активное Stage2-исполнение.'', 1;

SELECT @ChildJobsRunning = COUNT(*)
FROM msdb.dbo.sysjobactivity AS a
INNER JOIN msdb.dbo.sysjobs AS j ON j.job_id = a.job_id
WHERE a.session_id = (SELECT MAX(session_id) FROM msdb.dbo.syssessions)
  AND a.start_execution_date IS NOT NULL
  AND a.stop_execution_date IS NULL
  AND j.name IN
  (
      N''MS SQL Maintenance V2.1 - Happywear_New - Watchdog'',
      N''MS SQL Maintenance V2.1 - Happywear_New - Special REORGANIZE'',
      N''MS SQL Maintenance V2.1 - Happywear_New - Worker 01'',
      N''MS SQL Maintenance V2.1 - Happywear_New - Worker 02'',
      N''MS SQL Maintenance V2.1 - Happywear_New - Worker 03'',
      N''MS SQL Maintenance V2.1 - Happywear_New - Worker 04'',
      N''MS SQL Maintenance V2.1 - Happywear_New - Worker 05'',
      N''MS SQL Maintenance V2.1 - Happywear_New - Worker 06'',
      N''MS SQL Maintenance V2.1 - Happywear_New - Worker 07'',
      N''MS SQL Maintenance V2.1 - Happywear_New - Worker 08''
  );

IF @ChildJobsRunning <> 0
    THROW 51927, N''Одна или несколько дочерних SQL Agent Job уже выполняются.'', 1;

IF OBJECT_ID(N''dbo.usp_MaintenanceResolveExecutionV21'', N''P'') IS NULL
   OR OBJECT_ID(N''dbo.usp_MaintenancePrepareSpecialQueueV21_Auto'', N''P'') IS NULL
    THROW 51928, N''Не установлены dispatch procedures V2.1.'', 1;

PRINT N''Preflight passed. No maintenance operation has been started.'';
';

EXEC msdb.dbo.sp_add_jobstep
    @job_name = @OrchestratorJob,
    @step_name = N'01 - Preflight',
    @subsystem = N'TSQL',
    @database_name = @ServiceDatabase,
    @command = @Command,
    @on_success_action = 3,
    @on_fail_action = 2;

/* Step 2: build the queue only. sqlcmd -b propagates SQL errors to Agent. */
SET @Command =
    N'sqlcmd -S "$(ESCAPE_SQUOTE(SRVR))" -E -b -r 1 -l 30 -t 0 -d '
    + @ServiceDatabase + N' -i "' + @BuildQueuePath + N'"';

EXEC msdb.dbo.sp_add_jobstep
    @job_name = @OrchestratorJob,
    @step_name = N'02 - Build Stage2 V2.1 queues',
    @subsystem = N'CmdExec',
    @command = @Command,
    @on_success_action = 3,
    @on_fail_action = 2;

/* Step 3: special queue preparation must finish before any worker starts. */
EXEC msdb.dbo.sp_add_jobstep
    @job_name = @OrchestratorJob,
    @step_name = N'03 - Prepare special REORGANIZE queue',
    @subsystem = N'TSQL',
    @database_name = @ServiceDatabase,
    @command = N'EXEC dbo.usp_MaintenancePrepareSpecialQueueV21_Auto @TargetDatabase = N''Happywear_New'';',
    @on_success_action = 3,
    @on_fail_action = 2;

/*
    Step 4: start watchdog first, then 8 standard workers and special worker.
    sp_start_job is asynchronous. The orchestrator waits for Status 2 or 3.
    Status 4 is an intermediate cutoff state; REBUILD is allowed to drain.
*/
SET @Command = N'
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @SessionID UNIQUEIDENTIFIER;
DECLARE @ExecutionStatus TINYINT;
DECLARE @WatchdogRunning INT;
DECLARE @WatchdogStartAt DATETIME2(0) = SYSDATETIME();
DECLARE @TargetDatabase SYSNAME = N''Happywear_New'';

EXEC dbo.usp_MaintenanceResolveExecutionV21
    @TargetDatabase = @TargetDatabase,
    @SessionID = @SessionID OUTPUT;

/* Start watchdog before workers so cutoff supervision is already active. */
EXEC msdb.dbo.sp_start_job
    @job_name = N''MS SQL Maintenance V2.1 - Happywear_New - Watchdog'';

EXEC msdb.dbo.sp_start_job
    @job_name = N''MS SQL Maintenance V2.1 - Happywear_New - Worker 01'';
EXEC msdb.dbo.sp_start_job
    @job_name = N''MS SQL Maintenance V2.1 - Happywear_New - Worker 02'';
EXEC msdb.dbo.sp_start_job
    @job_name = N''MS SQL Maintenance V2.1 - Happywear_New - Worker 03'';
EXEC msdb.dbo.sp_start_job
    @job_name = N''MS SQL Maintenance V2.1 - Happywear_New - Worker 04'';
EXEC msdb.dbo.sp_start_job
    @job_name = N''MS SQL Maintenance V2.1 - Happywear_New - Worker 05'';
EXEC msdb.dbo.sp_start_job
    @job_name = N''MS SQL Maintenance V2.1 - Happywear_New - Worker 06'';
EXEC msdb.dbo.sp_start_job
    @job_name = N''MS SQL Maintenance V2.1 - Happywear_New - Worker 07'';
EXEC msdb.dbo.sp_start_job
    @job_name = N''MS SQL Maintenance V2.1 - Happywear_New - Worker 08'';

EXEC msdb.dbo.sp_start_job
    @job_name = N''MS SQL Maintenance V2.1 - Happywear_New - Special REORGANIZE'';

PRINT N''All V2.1 child jobs have been submitted. Waiting for finalization.'';

WHILE 1 = 1
BEGIN
    SELECT @ExecutionStatus = Status
    FROM dbo.MaintenanceExecution
    WHERE SessionID = @SessionID;

    IF @ExecutionStatus IS NULL
        THROW 51929, N''Строка MaintenanceExecution неожиданно отсутствует.'', 1;

    IF @ExecutionStatus IN (2, 3)
        BREAK;

    SELECT @WatchdogRunning = COUNT(*)
    FROM msdb.dbo.sysjobactivity AS a
    INNER JOIN msdb.dbo.sysjobs AS j ON j.job_id = a.job_id
    WHERE j.name = N''MS SQL Maintenance V2.1 - Happywear_New - Watchdog''
      AND a.session_id = (SELECT MAX(session_id) FROM msdb.dbo.syssessions)
      AND a.start_execution_date IS NOT NULL
      AND a.stop_execution_date IS NULL;

    IF @WatchdogRunning = 0
       AND DATEDIFF(SECOND, @WatchdogStartAt, SYSDATETIME()) > 15
        THROW 51931, N''Unified watchdog завершился до финализации Stage2. Требуется разбор состояния очередей.'', 1;

    /* Status=4 is expected while active REBUILD operations drain. */
    WAITFOR DELAY ''00:00:05'';
END;

IF @ExecutionStatus = 3
    THROW 51930, N''Stage2 V2.1 завершилась с ошибками. Последующие задачи обслуживания запускать нельзя.'', 1;

PRINT N''Stage2 V2.1 completed successfully.'';
';

EXEC msdb.dbo.sp_add_jobstep
    @job_name = @OrchestratorJob,
    @step_name = N'04 - Start workers and wait for finalization',
    @subsystem = N'TSQL',
    @database_name = @ServiceDatabase,
    @command = @Command,
    @on_success_action = 1,
    @on_fail_action = 2;

EXEC msdb.dbo.sp_add_jobserver
    @job_name = @OrchestratorJob,
    @server_name = N'(LOCAL)';

PRINT N'Stage 2 V2.1 SQL Agent jobs created DISABLED. No schedules were created and no jobs were started.';
GO
