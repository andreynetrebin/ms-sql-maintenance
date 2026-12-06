/*
    ЭТАП 2. ФОРМИРОВАНИЕ ОЧЕРЕДИ ЗАДАНИЙ
    SQL Server 2014 / Standard Edition
    Служебная БД: ForReglament_UT

    Источники:
      - dbo.IndexWorklist
      - dbo.StatsWorklist
      - dbo.MaintenanceSession

    Скрипт:
      - не выполняет ALTER INDEX / UPDATE STATISTICS;
      - не использует историю предыдущих запусков;
      - рассчитывает длительность по объёму данных и скоростям из
        dbo.MaintenanceExecutionConfig;
      - создаёт MaintenanceExecution и строки MaintenanceTaskQueue;
      - помечает задания как пропущенные, если они не помещаются
        в оставшееся окно с учётом резерва;
      - не добавляет UPDATE_STATS для статистик индексов, которые
        будут обновлены соответствующим REBUILD.

    ПЕРЕД ЗАПУСКОМ:
      1. Убедиться, что Stage 1 завершён успешно.
      2. Заполнить четыре скорости MB/min в MaintenanceExecutionConfig.
      3. Указать SessionID из MaintenanceSession.
      4. Указать фактический момент начала окна в @WindowStartAt.
         Например: '2026-12-06T21:40:00'.

    Повторный запуск для одного SessionID запрещён: существующая очередь
    не очищается и не перезаписывается.
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

USE [ForReglament_UT];
GO

DECLARE
    @SessionID UNIQUEIDENTIFIER = NULL, -- ОБЯЗАТЕЛЬНО: SessionID этапа 1
    @WindowStartAt DATETIME2(0) = NULL; -- ОБЯЗАТЕЛЬНО: дата и время начала окна

/*===========================================================================
  1. ПРОВЕРКА ПАРАМЕТРОВ И ИСХОДНОЙ СЕССИИ
===========================================================================*/
IF @SessionID IS NULL
    THROW 51001, N'Укажите @SessionID из dbo.MaintenanceSession.', 1;

IF @WindowStartAt IS NULL
    THROW 51002, N'Укажите @WindowStartAt — фактическую дату и время начала окна.', 1;

DECLARE
    @TargetDatabase SYSNAME,
    @Stage1Status TINYINT,
    @Stage1ErrorNumber INT,
    @WindowStartTime TIME(0),
    @WindowEndTime TIME(0),
    @WindowDurationSeconds INT,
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
    @StatsSampleRate DECIMAL(12,2);

SELECT
    @TargetDatabase = TargetDatabase,
    @Stage1Status = Status,
    @Stage1ErrorNumber = ErrorNumber,
    @WindowStartTime = WindowStartTime,
    @WindowEndTime = WindowEndTime
FROM dbo.MaintenanceSession
WHERE SessionID = @SessionID;

IF @TargetDatabase IS NULL
    THROW 51003, N'SessionID не найден в dbo.MaintenanceSession.', 1;

IF @Stage1Status <> 2 OR @Stage1ErrorNumber IS NOT NULL
    THROW 51004, N'Этап 1 не завершён успешно. Проверьте Status, ErrorNumber и ErrorMessage.', 1;

IF DB_ID(@TargetDatabase) IS NULL
    THROW 51005, N'Целевая база данных не существует или недоступна.', 1;

IF @WindowStartTime IS NULL OR @WindowEndTime IS NULL
    THROW 51006, N'В MaintenanceSession не заданы WindowStartTime и WindowEndTime.', 1;

IF CONVERT(TIME(0), @WindowStartAt) <> @WindowStartTime
    THROW 51007, N'Время @WindowStartAt не совпадает с WindowStartTime из MaintenanceSession.', 1;

IF EXISTS
(
    SELECT 1
    FROM dbo.MaintenanceExecution
    WHERE SessionID = @SessionID
)
    THROW 51008, N'Для SessionID уже существует MaintenanceExecution. Повторное формирование очереди запрещено.', 1;

IF EXISTS
(
    SELECT 1
    FROM dbo.MaintenanceTaskQueue
    WHERE SessionID = @SessionID
)
    THROW 51009, N'Для SessionID уже существуют задания в MaintenanceTaskQueue.', 1;

/* Окно может переходить через полночь. */
SET @WindowDurationSeconds =
    CASE
        WHEN @WindowEndTime > @WindowStartTime
            THEN DATEDIFF(SECOND, @WindowStartTime, @WindowEndTime)
        ELSE DATEDIFF(SECOND, @WindowStartTime, @WindowEndTime) + 86400
    END;

SET @WindowEndAt = DATEADD(SECOND, @WindowDurationSeconds, @WindowStartAt);

SELECT
    @WorkersCount = WorkersCount,
    @MaxConcurrentRebuild = MaxConcurrentRebuild,
    @ReserveSeconds = ReserveSeconds,
    @StartupOverheadSeconds = StartupOverheadSeconds,
    @RebuildRate = RebuildMBPerMinute,
    @ReorganizeRate = ReorganizeMBPerMinute,
    @StatsFullscanRate = StatsFullscanMBPerMinute,
    @StatsSampleRate = StatsSampleMBPerMinute
FROM dbo.MaintenanceExecutionConfig
WHERE ConfigID = 1;

IF @WorkersCount IS NULL
    THROW 51010, N'Не найдена строка ConfigID = 1 в MaintenanceExecutionConfig.', 1;

IF @RebuildRate IS NULL OR @ReorganizeRate IS NULL
   OR @StatsFullscanRate IS NULL OR @StatsSampleRate IS NULL
    THROW 51011, N'Не заданы все четыре скорости MB/min в MaintenanceExecutionConfig. Очередь не сформирована.', 1;

IF @WindowEndAt <= @Now
    SET @RemainingSeconds = 0;
ELSE IF @Now < @WindowStartAt
    SET @RemainingSeconds = DATEDIFF(SECOND, @WindowStartAt, @WindowEndAt);
ELSE
    SET @RemainingSeconds = DATEDIFF(SECOND, @Now, @WindowEndAt);

SET @StopStartingAt = DATEADD(SECOND, -@ReserveSeconds, @WindowEndAt);

IF @Now >= @StopStartingAt
    SET @RemainingSeconds = 0;
ELSE IF @Now >= @WindowStartAt
    SET @RemainingSeconds =
        CASE
            WHEN DATEDIFF(SECOND, @Now, @StopStartingAt) < 0 THEN 0
            ELSE DATEDIFF(SECOND, @Now, @StopStartingAt)
        END;
ELSE
    SET @RemainingSeconds =
        CASE
            WHEN DATEDIFF(SECOND, @WindowStartAt, @StopStartingAt) < 0 THEN 0
            ELSE DATEDIFF(SECOND, @WindowStartAt, @StopStartingAt)
        END;

/*===========================================================================
  2. РАСЧЁТ ОБЪЁМА ТАБЛИЦ И ИНДЕКСОВ ДЛЯ UPDATE STATISTICS

  Для статистики индекса используем размер соответствующего индекса.
  Для статистики таблицы — размер heap/clustered index (index_id 0/1).
  Это оценка объёма чтения, а не точное число физических прочитанных MB.
===========================================================================*/
CREATE TABLE #TableSizes
(
    ObjectID INT NOT NULL PRIMARY KEY,
    TableSizeMB DECIMAL(19,2) NOT NULL
);

DECLARE @SizeSql NVARCHAR(MAX);

SET @SizeSql = N'
INSERT INTO #TableSizes(ObjectID, TableSizeMB)
SELECT
    p.object_id,
    CONVERT(DECIMAL(19,2),
        SUM(CONVERT(DECIMAL(28,4), p.reserved_page_count)) * 8.0 / 1024.0)
FROM ' + QUOTENAME(@TargetDatabase) + N'.sys.dm_db_partition_stats AS p
INNER JOIN ' + QUOTENAME(@TargetDatabase) + N'.sys.tables AS t
    ON t.object_id = p.object_id
WHERE p.index_id IN (0, 1)
GROUP BY p.object_id;';

EXEC sys.sp_executesql @SizeSql;

/*===========================================================================
  3. КАНДИДАТЫ В ОЧЕРЕДЬ И РАСЧЁТ ДЛИТЕЛЬНОСТИ
===========================================================================*/
CREATE TABLE #Candidates
(
    TaskType VARCHAR(20) NOT NULL,
    ObjectID INT NOT NULL,
    IndexID INT NULL,
    StatsID INT NULL,
    SchemaName SYSNAME NOT NULL,
    TableName SYSNAME NOT NULL,
    IndexName SYSNAME NULL,
    StatsName SYSNAME NULL,
    EstimatedWorkMB DECIMAL(19,2) NOT NULL,
    RateMBPerMinute DECIMAL(12,2) NOT NULL
);

/* Индексы: только REBUILD и REORGANIZE из Stage 1. */
INSERT INTO #Candidates
(
    TaskType, ObjectID, IndexID, StatsID,
    SchemaName, TableName, IndexName, StatsName,
    EstimatedWorkMB, RateMBPerMinute
)
SELECT
    CASE ProposedAction
        WHEN 'REBUILD' THEN 'REBUILD'
        WHEN 'REORGANIZE' THEN 'REORGANIZE'
    END,
    ObjectID,
    IndexID,
    NULL,
    SchemaName,
    TableName,
    IndexName,
    NULL,
    ISNULL(SizeMB, 0),
    CASE ProposedAction
        WHEN 'REBUILD' THEN @RebuildRate
        WHEN 'REORGANIZE' THEN @ReorganizeRate
    END
FROM dbo.IndexWorklist
WHERE SessionID = @SessionID
  AND ProposedAction IN ('REBUILD', 'REORGANIZE');

/*
  Статистики:
    - только ProposedAction = UPDATE;
    - статистики индексов, которые обновит REBUILD, не дублируем;
    - для SAMPLE учитываем SamplePercentToUse;
    - для FULLSCAN используем 100% объёма.
*/
INSERT INTO #Candidates
(
    TaskType, ObjectID, IndexID, StatsID,
    SchemaName, TableName, IndexName, StatsName,
    EstimatedWorkMB, RateMBPerMinute
)
SELECT
    'UPDATE_STATS',
    sw.ObjectID,
    sw.IndexID,
    sw.StatsID,
    sw.SchemaName,
    sw.TableName,
    iw.IndexName,
    sw.StatsName,
    CONVERT(DECIMAL(19,2),
        CASE
            WHEN sw.IsIndexStatistics = 1 AND iw.SizeMB IS NOT NULL
                THEN iw.SizeMB
            ELSE ISNULL(ts.TableSizeMB, 0)
        END
        *
        CASE
            WHEN UPPER(ISNULL(sw.ScanMode, 'FULLSCAN')) = 'SAMPLE'
                THEN
                    CASE
                        WHEN sw.SamplePercentToUse IS NULL THEN 100.0
                        WHEN sw.SamplePercentToUse < 0 THEN 0.0
                        WHEN sw.SamplePercentToUse > 100 THEN 100.0
                        ELSE sw.SamplePercentToUse
                    END
            ELSE 100.0
        END / 100.0
    ),
    CASE
        WHEN UPPER(ISNULL(sw.ScanMode, 'FULLSCAN')) = 'SAMPLE'
            THEN @StatsSampleRate
        ELSE @StatsFullscanRate
    END
FROM dbo.StatsWorklist AS sw
LEFT JOIN dbo.IndexWorklist AS iw
    ON iw.SessionID = sw.SessionID
   AND iw.ObjectID = sw.ObjectID
   AND iw.IndexID = sw.IndexID
LEFT JOIN #TableSizes AS ts
    ON ts.ObjectID = sw.ObjectID
WHERE sw.SessionID = @SessionID
  AND sw.ProposedAction = 'UPDATE'
  AND NOT
  (
      sw.IsIndexStatistics = 1
      AND EXISTS
      (
          SELECT 1
          FROM dbo.IndexWorklist AS rebuild_iw
          WHERE rebuild_iw.SessionID = sw.SessionID
            AND rebuild_iw.ObjectID = sw.ObjectID
            AND rebuild_iw.IndexID = sw.IndexID
            AND rebuild_iw.ProposedAction = 'REBUILD'
      )
  );

/*===========================================================================
  4. СОЗДАНИЕ EXECUTION И ЗАПОЛНЕНИЕ ОЧЕРЕДИ
===========================================================================*/
BEGIN TRY
    BEGIN TRANSACTION;

    INSERT INTO dbo.MaintenanceExecution
    (
        SessionID, TargetDatabase, Status,
        WindowStartAt, WindowEndAt, StopStartingAt,
        WorkersCount, MaxConcurrentRebuild, ReserveSeconds
    )
    VALUES
    (
        @SessionID, @TargetDatabase, 0,
        @WindowStartAt, @WindowEndAt, @StopStartingAt,
        @WorkersCount, @MaxConcurrentRebuild, @ReserveSeconds
    );

    INSERT INTO dbo.MaintenanceTaskQueue
    (
        SessionID, TaskType, Status,
        ObjectID, IndexID, StatsID,
        SchemaName, TableName, IndexName, StatsName,
        EstimatedWorkMB, EstimatedDurationSeconds,
        SkipReason
    )
    SELECT
        @SessionID,
        c.TaskType,
        CASE
            WHEN c.EstimatedWorkMB <= 0 THEN 4
            WHEN d.EstimatedSeconds > @RemainingSeconds THEN 4
            ELSE 0
        END,
        c.ObjectID,
        c.IndexID,
        c.StatsID,
        c.SchemaName,
        c.TableName,
        c.IndexName,
        c.StatsName,
        c.EstimatedWorkMB,
        d.EstimatedSeconds,
        CASE
            WHEN c.EstimatedWorkMB <= 0
                THEN N'Не удалось определить положительный объём данных для оценки'
            WHEN d.EstimatedSeconds > @RemainingSeconds
                THEN N'Оценка длительности с учётом StartupOverheadSeconds превышает доступное время до StopStartingAt'
            ELSE NULL
        END
    FROM #Candidates AS c
    CROSS APPLY
    (
        SELECT CONVERT(INT,
            CASE
                WHEN c.EstimatedWorkMB <= 0 THEN 0
                WHEN CEILING(c.EstimatedWorkMB * 60.0 / c.RateMBPerMinute)
                     + @StartupOverheadSeconds > 2147483647
                    THEN 2147483647
                ELSE CEILING(c.EstimatedWorkMB * 60.0 / c.RateMBPerMinute)
                     + @StartupOverheadSeconds
            END
        ) AS EstimatedSeconds
    ) AS d;

    COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0
        ROLLBACK TRANSACTION;
    THROW;
END CATCH;

/*===========================================================================
  5. ИТОГОВАЯ СВОДКА И СПИСОК ПРОПУЩЕННЫХ ЗАДАНИЙ
===========================================================================*/
SELECT
    e.SessionID,
    e.TargetDatabase,
    e.Status AS ExecutionStatus,
    e.WindowStartAt,
    e.WindowEndAt,
    e.StopStartingAt,
    e.WorkersCount,
    e.MaxConcurrentRebuild,
    e.ReserveSeconds,
    @RemainingSeconds AS RemainingSecondsAtQueueBuild,
    COUNT(q.TaskID) AS TotalTasks,
    SUM(CASE WHEN q.Status = 0 THEN 1 ELSE 0 END) AS QueuedTasks,
    SUM(CASE WHEN q.Status = 4 THEN 1 ELSE 0 END) AS SkippedTasks,
    SUM(CASE WHEN q.TaskType = 'REBUILD' AND q.Status = 0 THEN 1 ELSE 0 END) AS RebuildQueued,
    SUM(CASE WHEN q.TaskType = 'REORGANIZE' AND q.Status = 0 THEN 1 ELSE 0 END) AS ReorganizeQueued,
    SUM(CASE WHEN q.TaskType = 'UPDATE_STATS' AND q.Status = 0 THEN 1 ELSE 0 END) AS StatsQueued
FROM dbo.MaintenanceExecution AS e
LEFT JOIN dbo.MaintenanceTaskQueue AS q
    ON q.SessionID = e.SessionID
WHERE e.SessionID = @SessionID
GROUP BY
    e.SessionID, e.TargetDatabase, e.Status,
    e.WindowStartAt, e.WindowEndAt, e.StopStartingAt,
    e.WorkersCount, e.MaxConcurrentRebuild, e.ReserveSeconds;

SELECT
    TaskID,
    TaskType,
    SchemaName,
    TableName,
    IndexName,
    StatsName,
    EstimatedWorkMB,
    EstimatedDurationSeconds,
    SkipReason
FROM dbo.MaintenanceTaskQueue
WHERE SessionID = @SessionID
  AND Status = 4
ORDER BY EstimatedDurationSeconds DESC, TaskID;

SELECT
    TaskType,
    Status,
    COUNT(*) AS TaskCount,
    SUM(EstimatedWorkMB) AS TotalWorkMB,
    SUM(EstimatedDurationSeconds) AS SumEstimatedSeconds
FROM dbo.MaintenanceTaskQueue
WHERE SessionID = @SessionID
GROUP BY TaskType, Status
ORDER BY TaskType, Status;

PRINT N'Очередь Stage 2 сформирована. Команды обслуживания не выполнялись.';
GO
