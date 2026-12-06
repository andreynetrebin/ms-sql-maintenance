/*
    Мониторинг исполнения Stage 2.
    Укажите SessionID перед запуском.
*/
USE [ForReglament_UT];
GO

DECLARE @SessionID UNIQUEIDENTIFIER = NULL; -- ОБЯЗАТЕЛЬНО: SessionID Stage 1

IF @SessionID IS NULL
    THROW 51211, N'Укажите @SessionID.', 1;

SELECT
    e.SessionID,
    e.TargetDatabase,
    e.Status AS ExecutionStatus,
    CASE e.Status
        WHEN 0 THEN N'Подготовлено'
        WHEN 1 THEN N'Выполняется'
        WHEN 2 THEN N'Завершено'
        WHEN 3 THEN N'Завершено с ошибками'
        WHEN 4 THEN N'Новые задания остановлены по резерву времени'
    END AS ExecutionStatusText,
    e.WindowStartAt,
    e.WindowEndAt,
    e.StopStartingAt,
    e.WorkersCount,
    e.MaxConcurrentRebuild,
    e.StartedAt,
    e.CompletedAt,
    DATEDIFF(SECOND, e.StartedAt, ISNULL(e.CompletedAt, SYSDATETIME())) AS ElapsedSeconds
FROM dbo.MaintenanceExecution AS e
WHERE e.SessionID = @SessionID;

SELECT
    q.Status,
    CASE q.Status
        WHEN 0 THEN N'Ожидает'
        WHEN 1 THEN N'Выполняется'
        WHEN 2 THEN N'Успешно'
        WHEN 3 THEN N'Ошибка'
        WHEN 4 THEN N'Пропущено'
    END AS StatusText,
    q.TaskType,
    COUNT(*) AS TaskCount,
    SUM(q.EstimatedWorkMB) AS EstimatedWorkMB,
    SUM(q.EstimatedDurationSeconds) AS EstimatedSeconds,
    SUM(ISNULL(q.ActualDurationSeconds, 0)) AS ActualSeconds
FROM dbo.MaintenanceTaskQueue AS q
WHERE q.SessionID = @SessionID
GROUP BY q.Status, q.TaskType
ORDER BY q.TaskType, q.Status;

SELECT
    TaskID,
    TaskType,
    SchemaName,
    TableName,
    IndexName,
    StatsName,
    Status,
    WorkerID,
    WorkerSPID,
    StartedAt,
    CompletedAt,
    EstimatedDurationSeconds,
    ActualDurationSeconds,
    ErrorNumber,
    ErrorMessage,
    SkipReason
FROM dbo.MaintenanceTaskQueue
WHERE SessionID = @SessionID
  AND Status IN (1, 3, 4)
ORDER BY
    CASE Status WHEN 1 THEN 0 WHEN 3 THEN 1 ELSE 2 END,
    StartedAt DESC,
    TaskID;
GO
