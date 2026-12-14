/*
    STAGE 2 V2.1 — BUILD TASK-PARALLEL QUEUE
    SQL Server 2014 / Standard Edition
    Service database: ForReglament_UT

    One table = one parent queue item; independent UPDATE_STATS tasks may run concurrently.
    Operations execute in phases: REBUILD -> REORGANIZE -> UPDATE_STATS.
    All statistics updates use FULLSCAN.
    This script only builds the queue; it does not execute maintenance.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO
USE [ForReglament_UT];
GO

DECLARE
    @SessionID UNIQUEIDENTIFIER = NULL, -- resolved automatically from the latest Stage 1 run
    @TargetDatabaseFilter SYSNAME = N'Happywear_New', -- production target; no manual SessionID is required
    @WindowStartAt DATETIME2(0) = NULL;

DECLARE
    @TargetDatabase SYSNAME,
    @Stage1Status TINYINT,
    @Stage1ErrorNumber INT,
    @Stage1StartedAt DATETIME2(0),
    @Stage1WindowStartTime TIME(0),
    @Stage1WindowEndTime TIME(0),
    @WindowEndAt DATETIME2(0),
    @StopStartingAt DATETIME2(0),
    @Now DATETIME2(0) = SYSDATETIME(),
    @RemainingSeconds INT,
    @WorkersCount TINYINT,
    @MaxConcurrentRebuild TINYINT,
    @ReserveSeconds INT,
    @StartupOverheadSeconds INT,
    @RebuildRate DECIMAL(12,2),
    @ReorganizeRate DECIMAL(12,2),
    @StatsFullscanRate DECIMAL(12,2),
    @StatsColumnsFullscanRate DECIMAL(12,2),
    @Dop1MaxMB DECIMAL(19,2),
    @Dop2MaxMB DECIMAL(19,2),
    @Dop4MaxMB DECIMAL(19,2),
    @Dop8 TINYINT,
    @DopBudget INT,
    @ParallelStatsSameTable BIT = 0;

IF @SessionID IS NULL
BEGIN
    IF @TargetDatabaseFilter IS NULL
        THROW 51201, N'Не задана целевая база для автоматического выбора Stage 1 SessionID.', 1;

    /* Select the latest Stage 1 run for the configured production database.
       If it was annulled, failed, or is still running, fail closed; never
       fall back to an older successful session. */
    SELECT TOP (1) @SessionID = ms.SessionID
    FROM dbo.MaintenanceSession AS ms
    WHERE ms.TargetDatabase = @TargetDatabaseFilter
      AND ms.StartedAt >= DATEADD(HOUR, -12, SYSDATETIME())
    ORDER BY ms.StartedAt DESC, ms.SessionID DESC;

    IF @SessionID IS NULL
        THROW 51201, N'За последние 12 часов не найдена сессия Stage 1 для указанной базы данных.', 1;
END;

SELECT
    @TargetDatabase = TargetDatabase,
    @Stage1Status = Status,
    @Stage1ErrorNumber = ErrorNumber,
    @Stage1StartedAt = StartedAt,
    @Stage1WindowStartTime = WindowStartTime,
    @Stage1WindowEndTime = WindowEndTime
FROM dbo.MaintenanceSession
WHERE SessionID = @SessionID;

IF @TargetDatabase IS NULL
    THROW 51202, N'SessionID не найден в dbo.MaintenanceSession.', 1;
IF COL_LENGTH(N'dbo.MaintenanceTableTaskQueue', N'IsForced') IS NULL
    THROW 51216, N'Сначала примените Stage2V21_ForceRunStats_Migration.sql.', 1;
IF @Stage1Status <> 2 OR @Stage1ErrorNumber IS NOT NULL
    THROW 51203, N'Последняя сессия Stage 1 должна завершиться успешно и не быть аннулирована.', 1;
IF @Stage1StartedAt IS NULL OR @Stage1WindowStartTime IS NULL OR @Stage1WindowEndTime IS NULL
    THROW 51217, N'В сессии Stage 1 отсутствуют время запуска или границы окна обслуживания.', 1;
IF DB_ID(@TargetDatabase) IS NULL
    THROW 51204, N'Целевая база данных недоступна.', 1;

/* Prevent a second V2 execution for the same database while the previous
   execution is queued, running, or draining active commands. */
IF EXISTS
(
    SELECT 1
    FROM dbo.MaintenanceExecution
    WHERE TargetDatabase = @TargetDatabase
      AND Status IN (0, 1, 4)
)
    THROW 51215, N'Для целевой базы уже существует активное исполнение V2.', 1;

IF EXISTS (SELECT 1 FROM dbo.MaintenanceExecution WHERE SessionID = @SessionID)
    THROW 51205, N'Для SessionID уже существует MaintenanceExecution. Повторное построение запрещено.', 1;
IF EXISTS (SELECT 1 FROM dbo.MaintenanceTableQueue WHERE SessionID = @SessionID)
    THROW 51206, N'Для SessionID уже существует MaintenanceTableQueue.', 1;
IF EXISTS (SELECT 1 FROM dbo.MaintenanceTableTaskQueue WHERE SessionID = @SessionID)
    THROW 51207, N'Для SessionID уже существует MaintenanceTableTaskQueue.', 1;

SELECT
    @WorkersCount = WorkersCount,
    @MaxConcurrentRebuild = MaxConcurrentRebuild,
    @ReserveSeconds = ReserveSeconds,
    @StartupOverheadSeconds = StartupOverheadSeconds,
    @RebuildRate = RebuildMBPerMinute,
    @ReorganizeRate = ReorganizeMBPerMinute,
    @StatsFullscanRate = StatsFullscanMBPerMinute,
    @StatsColumnsFullscanRate = StatsColumnsFullscanMBPerMinute,
    @Dop1MaxMB = MaxDop1MaxMB,
    @Dop2MaxMB = MaxDop2MaxMB,
    @Dop4MaxMB = MaxDop4MaxMB,
    @Dop8 = MaxDop8Value,
    @DopBudget = MaxParallelDopBudget
FROM dbo.MaintenanceExecutionConfig
WHERE ConfigID = 1;

IF @WorkersCount IS NULL OR @DopBudget IS NULL
    THROW 51208, N'Не найдена или не обновлена конфигурация Stage 2 V2. Сначала примените миграцию схемы.', 1;

/* SQL Server 2014 needs global TF 7471 for concurrent UPDATE STATISTICS
   on different statistics of the same table. */
CREATE TABLE #TraceStatus
(
    TraceFlag INT,
    Status INT,
    [Global] INT,
    [Session] INT
);

INSERT INTO #TraceStatus
EXEC (N'DBCC TRACESTATUS (7471, -1) WITH NO_INFOMSGS;');

SELECT @ParallelStatsSameTable =
    CASE WHEN EXISTS
    (
        SELECT 1
        FROM #TraceStatus
        WHERE TraceFlag = 7471 AND Status = 1 AND [Global] = 1
    )
    THEN 1 ELSE 0 END;
IF @RebuildRate IS NULL OR @ReorganizeRate IS NULL
   OR @StatsFullscanRate IS NULL OR @StatsColumnsFullscanRate IS NULL
   OR @StatsColumnsFullscanRate <= 0
    THROW 51209, N'Не заданы скорости обслуживания в MaintenanceExecutionConfig.', 1;

/* Use the maintenance window captured by Stage 1, not the later queue-build
   timestamp. This preserves the exact 21:40 start even when Stage 1 takes time. */
SET @WindowStartAt = DATEADD
(
    SECOND,
    DATEDIFF(SECOND, CONVERT(TIME(0), '00:00:00'), @Stage1WindowStartTime),
    CONVERT(DATETIME2(0), CONVERT(DATE, @Stage1StartedAt))
);
IF @WindowStartAt > @Stage1StartedAt
    SET @WindowStartAt = DATEADD(DAY, -1, @WindowStartAt);

SET @WindowEndAt = DATEADD
(
    SECOND,
    DATEDIFF(SECOND, CONVERT(TIME(0), '00:00:00'), @Stage1WindowEndTime),
    CONVERT(DATETIME2(0), CONVERT(DATE, @WindowStartAt))
);
IF @Stage1WindowEndTime <= @Stage1WindowStartTime
    SET @WindowEndAt = DATEADD(DAY, 1, @WindowEndAt);

SET @StopStartingAt = DATEADD(SECOND, -@ReserveSeconds, @WindowEndAt);
SET @RemainingSeconds =
    CASE WHEN @Now >= @StopStartingAt THEN 0
         WHEN @Now < @WindowStartAt THEN DATEDIFF(SECOND, @WindowStartAt, @StopStartingAt)
         ELSE DATEDIFF(SECOND, @Now, @StopStartingAt) END;

/* Base table size includes all indexes and is used only for the MAXDOP tier. */
CREATE TABLE #TableSizes
(
    ObjectID INT NOT NULL PRIMARY KEY,
    TableSizeMB DECIMAL(19,2) NOT NULL
);

DECLARE @Sql NVARCHAR(MAX);
SET @Sql = N'
INSERT INTO #TableSizes(ObjectID, TableSizeMB)
SELECT p.object_id,
       CONVERT(DECIMAL(19,2), SUM(CONVERT(DECIMAL(28,4), p.reserved_page_count)) * 8.0 / 1024.0)
FROM ' + QUOTENAME(@TargetDatabase) + N'.sys.dm_db_partition_stats AS p
INNER JOIN ' + QUOTENAME(@TargetDatabase) + N'.sys.tables AS t
    ON t.object_id = p.object_id
WHERE p.index_id >= 0
GROUP BY p.object_id;';
EXEC sys.sp_executesql @Sql;

CREATE TABLE #Candidates
(
    TaskOrder TINYINT NOT NULL,
    TaskType VARCHAR(20) NOT NULL,
    ObjectID INT NOT NULL,
    IndexID INT NULL,
    StatsID INT NULL,
    SchemaName SYSNAME NOT NULL,
    TableName SYSNAME NOT NULL,
    IndexName SYSNAME NULL,
    StatsName SYSNAME NULL,
    IsForced BIT NOT NULL DEFAULT (0),
    EstimatedWorkMB DECIMAL(19,2) NOT NULL,
    RateMBPerMinute DECIMAL(12,2) NOT NULL
);

/* Index operations: Stage 1 already chooses exactly one action per index. */
INSERT INTO #Candidates
(
    TaskOrder, TaskType, ObjectID, IndexID, StatsID,
    SchemaName, TableName, IndexName, StatsName,
    EstimatedWorkMB, RateMBPerMinute
)
SELECT
    CASE ProposedAction WHEN 'REBUILD' THEN 1 ELSE 2 END,
    ProposedAction,
    ObjectID, IndexID, NULL,
    SchemaName, TableName, IndexName, NULL,
    ISNULL(SizeMB, 0),
    CASE ProposedAction WHEN 'REBUILD' THEN @RebuildRate ELSE @ReorganizeRate END
FROM dbo.IndexWorklist
WHERE SessionID = @SessionID
  AND ProposedAction IN ('REBUILD', 'REORGANIZE');

/* Index statistics remain individual tasks. A successful REBUILD later skips
   the matching task; if REBUILD fails, the statistics task remains eligible. */
INSERT INTO #Candidates
(
    TaskOrder, TaskType, ObjectID, IndexID, StatsID,
    SchemaName, TableName, IndexName, StatsName, IsForced,
    EstimatedWorkMB, RateMBPerMinute
)
SELECT
    3, 'UPDATE_STATS',
    sw.ObjectID, sw.IndexID, sw.StatsID,
    sw.SchemaName, sw.TableName, iw.IndexName, sw.StatsName, sw.IsForced,
    CONVERT(DECIMAL(19,2), ISNULL(iw.SizeMB, ts.TableSizeMB)),
    @StatsFullscanRate
FROM dbo.StatsWorklist AS sw
LEFT JOIN dbo.IndexWorklist AS iw
    ON iw.SessionID = sw.SessionID
   AND iw.ObjectID = sw.ObjectID
   AND iw.IndexID = sw.IndexID
LEFT JOIN #TableSizes AS ts
    ON ts.ObjectID = sw.ObjectID
WHERE sw.SessionID = @SessionID
  AND (sw.ProposedAction = 'UPDATE' OR sw.IsForced = 1)
  AND sw.IsIndexStatistics = 1;

/* A single COLUMNS statement updates every column statistic on the table.
   Use it only when Stage 1 selected every column statistic for UPDATE; otherwise
   preserve Stage 1 decisions by creating individual tasks for the selected stats. */
INSERT INTO #Candidates
(
    TaskOrder, TaskType, ObjectID, IndexID, StatsID,
    SchemaName, TableName, IndexName, StatsName,
    EstimatedWorkMB, RateMBPerMinute
)
SELECT
    3, 'UPDATE_STATS',
    sw.ObjectID, NULL, NULL,
    MAX(sw.SchemaName), MAX(sw.TableName), NULL, NULL,
    ISNULL(MAX(ts.TableSizeMB), 0),
    @StatsColumnsFullscanRate
FROM dbo.StatsWorklist AS sw
LEFT JOIN #TableSizes AS ts
    ON ts.ObjectID = sw.ObjectID
WHERE sw.SessionID = @SessionID
  AND sw.ProposedAction = 'UPDATE'
  AND sw.IsIndexStatistics = 0
  AND NOT EXISTS
  (
      SELECT 1
      FROM dbo.StatsWorklist AS other
      WHERE other.SessionID = sw.SessionID
        AND other.ObjectID = sw.ObjectID
        AND other.IsIndexStatistics = 0
        AND other.ProposedAction <> 'UPDATE'
  )
GROUP BY sw.ObjectID;

/* If UPDATE/SKIP decisions are mixed, update only selected column statistics. */
INSERT INTO #Candidates
(
    TaskOrder, TaskType, ObjectID, IndexID, StatsID,
    SchemaName, TableName, IndexName, StatsName,
    EstimatedWorkMB, RateMBPerMinute
)
SELECT
    3, 'UPDATE_STATS',
    sw.ObjectID, NULL, sw.StatsID,
    sw.SchemaName, sw.TableName, NULL, sw.StatsName,
    ISNULL(ts.TableSizeMB, 0),
    @StatsFullscanRate
FROM dbo.StatsWorklist AS sw
LEFT JOIN #TableSizes AS ts
    ON ts.ObjectID = sw.ObjectID
WHERE sw.SessionID = @SessionID
  AND sw.ProposedAction = 'UPDATE'
  AND sw.IsIndexStatistics = 0
  AND EXISTS
  (
      SELECT 1
      FROM dbo.StatsWorklist AS other
      WHERE other.SessionID = sw.SessionID
        AND other.ObjectID = sw.ObjectID
        AND other.IsIndexStatistics = 0
        AND other.ProposedAction <> 'UPDATE'
  );

IF NOT EXISTS (SELECT 1 FROM #Candidates)
    PRINT N'В Stage 1 нет задач REBUILD, REORGANIZE или UPDATE STATISTICS.';

/* Aggregate task durations per table; this is the scheduling weight. */
CREATE TABLE #TableSummary
(
    ObjectID INT NOT NULL PRIMARY KEY,
    SchemaName SYSNAME NOT NULL,
    TableName SYSNAME NOT NULL,
    TableSizeMB DECIMAL(19,2) NOT NULL,
    MaxDOP TINYINT NOT NULL,
    EstimatedDurationSeconds INT NOT NULL
);

;WITH PerTask AS
(
    SELECT
        c.*,
        CONVERT(BIGINT,
            CASE WHEN c.EstimatedWorkMB <= 0 THEN 0
                 WHEN CEILING(c.EstimatedWorkMB * 60.0 / c.RateMBPerMinute)
                      + @StartupOverheadSeconds > 2147483647 THEN 2147483647
                 ELSE CEILING(c.EstimatedWorkMB * 60.0 / c.RateMBPerMinute)
                      + @StartupOverheadSeconds END) AS DurationSeconds
    FROM #Candidates AS c
),
RebuildIndexes AS
(
    SELECT DISTINCT ObjectID, IndexID
    FROM #Candidates
    WHERE TaskType = 'REBUILD'
),
PerTableRaw AS
(
    SELECT
        p.ObjectID,
        MAX(p.SchemaName) AS SchemaName,
        MAX(p.TableName) AS TableName,
        ISNULL(MAX(ts.TableSizeMB), 0) AS TableSizeMB,
        SUM
        (
            CASE
                WHEN p.TaskType = 'UPDATE_STATS'
                 AND p.IndexID IS NOT NULL
                 AND rb.ObjectID IS NOT NULL
                 AND p.IsForced = 0
                THEN 0
                WHEN p.TaskType <> 'UPDATE_STATS'
                THEN p.DurationSeconds
                ELSE 0
            END
        ) AS SequentialDuration,
        SUM
        (
            CASE
                WHEN p.TaskType = 'UPDATE_STATS'
                 AND (p.IsForced = 1 OR NOT (p.IndexID IS NOT NULL AND rb.ObjectID IS NOT NULL))
                THEN p.DurationSeconds
                ELSE 0
            END
        ) AS StatsTotalDuration,
        MAX
        (
            CASE
                WHEN p.TaskType = 'UPDATE_STATS'
                 AND (p.IsForced = 1 OR NOT (p.IndexID IS NOT NULL AND rb.ObjectID IS NOT NULL))
                THEN p.DurationSeconds
                ELSE 0
            END
        ) AS StatsMaxDuration
    FROM PerTask AS p
    LEFT JOIN RebuildIndexes AS rb
        ON rb.ObjectID = p.ObjectID
       AND rb.IndexID = p.IndexID
    LEFT JOIN #TableSizes AS ts ON ts.ObjectID = p.ObjectID
    GROUP BY p.ObjectID
),
PerTable AS
(
    SELECT
        r.ObjectID,
        r.SchemaName,
        r.TableName,
        r.TableSizeMB,
        CASE
            WHEN r.TableSizeMB <= @Dop1MaxMB THEN 1
            WHEN r.TableSizeMB <= @Dop2MaxMB THEN 2
            WHEN r.TableSizeMB <= @Dop4MaxMB THEN 4
            ELSE @Dop8
        END AS TableDOP,
        r.SequentialDuration,
        r.StatsMaxDuration,
        r.StatsTotalDuration,
        CASE
            WHEN @ParallelStatsSameTable = 0 THEN 1
            WHEN @DopBudget / CASE
                WHEN r.TableSizeMB <= @Dop1MaxMB THEN 1
                WHEN r.TableSizeMB <= @Dop2MaxMB THEN 2
                WHEN r.TableSizeMB <= @Dop4MaxMB THEN 4
                ELSE @Dop8
            END < @WorkersCount
            THEN CASE
                WHEN @DopBudget / CASE
                    WHEN r.TableSizeMB <= @Dop1MaxMB THEN 1
                    WHEN r.TableSizeMB <= @Dop2MaxMB THEN 2
                    WHEN r.TableSizeMB <= @Dop4MaxMB THEN 4
                    ELSE @Dop8
                END < 1 THEN 1
                ELSE @DopBudget / CASE
                    WHEN r.TableSizeMB <= @Dop1MaxMB THEN 1
                    WHEN r.TableSizeMB <= @Dop2MaxMB THEN 2
                    WHEN r.TableSizeMB <= @Dop4MaxMB THEN 4
                    ELSE @Dop8
                END
            END
            ELSE @WorkersCount
        END AS StatsConcurrency
    FROM PerTableRaw AS r
)
INSERT INTO #TableSummary
(
    ObjectID, SchemaName, TableName, TableSizeMB, MaxDOP, EstimatedDurationSeconds
)
SELECT
    ObjectID, SchemaName, TableName, TableSizeMB, TableDOP,
    CASE
        WHEN SequentialDuration
             + CASE WHEN StatsMaxDuration >= CEILING(StatsTotalDuration * 1.0 / NULLIF(StatsConcurrency, 0))
                    THEN StatsMaxDuration
                    ELSE CEILING(StatsTotalDuration * 1.0 / NULLIF(StatsConcurrency, 0))
               END > 2147483647
        THEN 2147483647
        ELSE CONVERT(INT,
            SequentialDuration
            + CASE WHEN StatsMaxDuration >= CEILING(StatsTotalDuration * 1.0 / NULLIF(StatsConcurrency, 0))
                   THEN StatsMaxDuration
                   ELSE CEILING(StatsTotalDuration * 1.0 / NULLIF(StatsConcurrency, 0))
              END)
    END
FROM PerTable;

/* Persist the execution snapshot and all table/task queue rows atomically. */
BEGIN TRY
    BEGIN TRANSACTION;

    INSERT INTO dbo.MaintenanceExecution
    (
        SessionID, TargetDatabase, Status,
        WindowStartAt, WindowEndAt, StopStartingAt,
        WorkersCount, MaxConcurrentRebuild, ReserveSeconds, MaxParallelDopBudget
    )
    VALUES
    (
        @SessionID, @TargetDatabase, 0,
        @WindowStartAt, @WindowEndAt, @StopStartingAt,
        @WorkersCount, @MaxConcurrentRebuild, @ReserveSeconds, @DopBudget
    );

    INSERT INTO dbo.MaintenanceTableQueue
    (
        SessionID, ObjectID, SchemaName, TableName,
        TableSizeMB, MaxDOP, EstimatedDurationSeconds, Status, SkipReason
    )
    SELECT
        @SessionID, s.ObjectID, s.SchemaName, s.TableName,
        s.TableSizeMB, s.MaxDOP, s.EstimatedDurationSeconds,
        CASE WHEN s.TableSizeMB <= 0 THEN 4
             WHEN s.EstimatedDurationSeconds > @RemainingSeconds THEN 4
             ELSE 0 END,
        CASE WHEN s.TableSizeMB <= 0
             THEN N'Не удалось определить положительный размер таблицы'
             WHEN s.EstimatedDurationSeconds > @RemainingSeconds
             THEN N'Суммарная оценка операций таблицы не помещается до StopStartingAt'
             ELSE NULL END
    FROM #TableSummary AS s;

    INSERT INTO dbo.MaintenanceTableTaskQueue
    (
        TableQueueID, SessionID, TaskOrder, TaskType, Status,
        ObjectID, IndexID, StatsID, IsForced,
        SchemaName, TableName, IndexName, StatsName,
        EstimatedWorkMB, EstimatedDurationSeconds, MaxDOP, SkipReason
    )
    SELECT
        tq.TableQueueID, @SessionID, c.TaskOrder, c.TaskType,
        CASE WHEN tq.Status = 4 OR c.EstimatedWorkMB <= 0 THEN 4 ELSE 0 END,
        c.ObjectID, c.IndexID, c.StatsID, c.IsForced,
        c.SchemaName, c.TableName, c.IndexName, c.StatsName,
        c.EstimatedWorkMB,
        CONVERT(INT,
            CASE WHEN c.EstimatedWorkMB <= 0 THEN 0
                 WHEN CEILING(c.EstimatedWorkMB * 60.0 / c.RateMBPerMinute)
                      + @StartupOverheadSeconds > 2147483647 THEN 2147483647
                 ELSE CEILING(c.EstimatedWorkMB * 60.0 / c.RateMBPerMinute)
                      + @StartupOverheadSeconds END),
        CASE WHEN c.TaskType = 'REORGANIZE' THEN 1 ELSE tq.MaxDOP END,
        CASE WHEN tq.Status = 4 THEN tq.SkipReason
             WHEN c.EstimatedWorkMB <= 0 THEN N'Не удалось определить положительный объём данных'
             ELSE NULL END
    FROM #Candidates AS c
    INNER JOIN dbo.MaintenanceTableQueue AS tq
        ON tq.SessionID = @SessionID
       AND tq.ObjectID = c.ObjectID;

    COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
    THROW;
END CATCH;

/* Summary */
SELECT
    e.SessionID, e.TargetDatabase, e.Status AS ExecutionStatus,
    e.WindowStartAt, e.WindowEndAt, e.StopStartingAt,
    e.WorkersCount, e.MaxConcurrentRebuild, e.ReserveSeconds,
    @DopBudget AS MaxParallelDopBudget,
    @RemainingSeconds AS RemainingSecondsAtQueueBuild,
    COUNT(tq.TableQueueID) AS TotalTables,
    SUM(CASE WHEN tq.Status = 0 THEN 1 ELSE 0 END) AS QueuedTables,
    SUM(CASE WHEN tq.Status = 4 THEN 1 ELSE 0 END) AS SkippedTables
FROM dbo.MaintenanceExecution AS e
LEFT JOIN dbo.MaintenanceTableQueue AS tq ON tq.SessionID = e.SessionID
WHERE e.SessionID = @SessionID
GROUP BY e.SessionID, e.TargetDatabase, e.Status, e.WindowStartAt,
         e.WindowEndAt, e.StopStartingAt, e.WorkersCount,
         e.MaxConcurrentRebuild, e.ReserveSeconds;

SELECT TaskType, Status, COUNT(*) AS TaskCount,
       SUM(EstimatedWorkMB) AS TotalWorkMB,
       SUM(EstimatedDurationSeconds) AS SumEstimatedSeconds
FROM dbo.MaintenanceTableTaskQueue
WHERE SessionID = @SessionID
GROUP BY TaskType, Status
ORDER BY CASE TaskType WHEN 'REBUILD' THEN 1 WHEN 'REORGANIZE' THEN 2 ELSE 3 END, Status;

SELECT SchemaName, TableName, TableSizeMB, MaxDOP,
       EstimatedDurationSeconds, Status, SkipReason
FROM dbo.MaintenanceTableQueue
WHERE SessionID = @SessionID
ORDER BY EstimatedDurationSeconds DESC, TableQueueID;

PRINT CASE WHEN @ParallelStatsSameTable = 1
    THEN N'Stage 2 V2.1 queue built: TF 7471 enabled; same-table UPDATE_STATS parallelism is available. No maintenance commands were executed.'
    ELSE N'Stage 2 V2.1 queue built: TF 7471 disabled; same-table UPDATE_STATS estimate is serial. No maintenance commands were executed.'
END;
GO
