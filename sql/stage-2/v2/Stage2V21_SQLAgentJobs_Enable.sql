/*
    STAGE 2 V2.1 — ENABLE SQL SERVER AGENT JOBS
    SQL Server 2014 compatible.

    This script only enables the 11 previously installed jobs.
    It does NOT create schedules and does NOT start any job.
    Keep this script for the explicit activation step after all deployment
    and runtime checks have been approved.
*/
USE [msdb];
GO
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

DECLARE @JobNames TABLE (JobName SYSNAME NOT NULL PRIMARY KEY);
DECLARE @i INT = 1;
DECLARE @JobName SYSNAME;

INSERT INTO @JobNames(JobName)
VALUES
    (N'MS SQL Maintenance V2.1 - Happywear_New - Orchestrator'),
    (N'MS SQL Maintenance V2.1 - Happywear_New - Watchdog'),
    (N'MS SQL Maintenance V2.1 - Happywear_New - Special REORGANIZE');

WHILE @i <= 8
BEGIN
    INSERT INTO @JobNames(JobName)
    VALUES
    (
        N'MS SQL Maintenance V2.1 - Happywear_New - Worker '
        + RIGHT(N'0' + CONVERT(NVARCHAR(2), @i), 2)
    );
    SET @i += 1;
END;

IF EXISTS
(
    SELECT 1
    FROM @JobNames AS n
    LEFT JOIN msdb.dbo.sysjobs AS j ON j.name = n.JobName
    WHERE j.job_id IS NULL
)
    THROW 51940, N'Не найдены все 11 ожидаемых SQL Agent Job. Ничего не включено.', 1;

/* Ensure none of the jobs is currently executing before changing enablement. */
IF EXISTS
(
    SELECT 1
    FROM msdb.dbo.sysjobactivity AS a
    INNER JOIN msdb.dbo.sysjobs AS j ON j.job_id = a.job_id
    INNER JOIN @JobNames AS n ON n.JobName = j.name
    WHERE a.session_id = (SELECT MAX(session_id) FROM msdb.dbo.syssessions)
      AND a.start_execution_date IS NOT NULL
      AND a.stop_execution_date IS NULL
)
    THROW 51941, N'Одна из V2.1 SQL Agent Job уже выполняется. Включение отменено.', 1;

/* Use the supported SQL Agent procedure; do not update msdb system tables. */
DECLARE job_cursor CURSOR LOCAL FAST_FORWARD FOR
    SELECT JobName FROM @JobNames ORDER BY JobName;

OPEN job_cursor;
FETCH NEXT FROM job_cursor INTO @JobName;

WHILE @@FETCH_STATUS = 0
BEGIN
    EXEC msdb.dbo.sp_update_job
        @job_name = @JobName,
        @enabled = 1;

    FETCH NEXT FROM job_cursor INTO @JobName;
END;

CLOSE job_cursor;
DEALLOCATE job_cursor;

SELECT
    j.name AS JobName,
    j.enabled AS IsEnabled,
    COUNT(s.schedule_id) AS ScheduleCount
FROM msdb.dbo.sysjobs AS j
INNER JOIN @JobNames AS n ON n.JobName = j.name
LEFT JOIN msdb.dbo.sysjobschedules AS s ON s.job_id = j.job_id
GROUP BY j.name, j.enabled
ORDER BY j.name;

PRINT N'All 11 Stage 2 V2.1 jobs enabled. No schedules were created and no jobs were started.';
GO
