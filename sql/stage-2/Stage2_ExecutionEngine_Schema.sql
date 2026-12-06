/*
    ЭТАП 2. СХЕМА ИСПОЛНИТЕЛЬНОГО МЕХАНИЗМА
    SQL Server 2014 / Standard Edition
    Служебная БД: ForReglament_UT

    Упрощённая версия:
      - не использует длительность операций из предыдущих запусков;
      - не прерывает выполняющиеся команды и не использует KILL;
      - новые задания не должны стартовать после окончания окна;
      - длительность оценивается по размеру данных и настраиваемой скорости;
      - ограничение параллельных REBUILD задаётся в параметрах запуска.

    Этот скрипт создаёт только структуру и начальную конфигурацию.
    Он не запускает обслуживание и не наполняет очередь.
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

USE [ForReglament_UT];
GO

/*===========================================================================
  1. ПАРАМЕТРЫ ИСПОЛНИТЕЛЬНОГО МЕХАНИЗМА

  Скорости намеренно оставлены NULL: до первого запуска нужно указать
  консервативные значения в MB/min. Это исключает незаметное использование
  произвольной оценки времени.
===========================================================================*/
IF OBJECT_ID(N'dbo.MaintenanceExecutionConfig', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.MaintenanceExecutionConfig
    (
        ConfigID TINYINT NOT NULL
            CONSTRAINT PK_MaintenanceExecutionConfig PRIMARY KEY,
        WorkersCount TINYINT NOT NULL
            CONSTRAINT DF_MaintenanceExecutionConfig_WorkersCount DEFAULT (6),
        MaxConcurrentRebuild TINYINT NOT NULL
            CONSTRAINT DF_MaintenanceExecutionConfig_MaxConcurrentRebuild DEFAULT (2),
        ReserveSeconds INT NOT NULL
            CONSTRAINT DF_MaintenanceExecutionConfig_ReserveSeconds DEFAULT (600),
        StartupOverheadSeconds INT NOT NULL
            CONSTRAINT DF_MaintenanceExecutionConfig_StartupOverheadSeconds DEFAULT (60),

        RebuildMBPerMinute DECIMAL(12,2) NULL,
        ReorganizeMBPerMinute DECIMAL(12,2) NULL,
        StatsFullscanMBPerMinute DECIMAL(12,2) NULL,
        StatsSampleMBPerMinute DECIMAL(12,2) NULL,

        UpdatedAt DATETIME2(0) NOT NULL
            CONSTRAINT DF_MaintenanceExecutionConfig_UpdatedAt DEFAULT (SYSDATETIME()),

        CONSTRAINT CK_MaintenanceExecutionConfig_ConfigID
            CHECK (ConfigID = 1),
        CONSTRAINT CK_MaintenanceExecutionConfig_WorkersCount
            CHECK (WorkersCount BETWEEN 1 AND 10),
        CONSTRAINT CK_MaintenanceExecutionConfig_MaxConcurrentRebuild
            CHECK (MaxConcurrentRebuild BETWEEN 1 AND 2),
        CONSTRAINT CK_MaintenanceExecutionConfig_ReserveSeconds
            CHECK (ReserveSeconds >= 0),
        CONSTRAINT CK_MaintenanceExecutionConfig_StartupOverheadSeconds
            CHECK (StartupOverheadSeconds >= 0),
        CONSTRAINT CK_MaintenanceExecutionConfig_RebuildRate
            CHECK (RebuildMBPerMinute IS NULL OR RebuildMBPerMinute > 0),
        CONSTRAINT CK_MaintenanceExecutionConfig_ReorganizeRate
            CHECK (ReorganizeMBPerMinute IS NULL OR ReorganizeMBPerMinute > 0),
        CONSTRAINT CK_MaintenanceExecutionConfig_StatsFullscanRate
            CHECK (StatsFullscanMBPerMinute IS NULL OR StatsFullscanMBPerMinute > 0),
        CONSTRAINT CK_MaintenanceExecutionConfig_StatsSampleRate
            CHECK (StatsSampleMBPerMinute IS NULL OR StatsSampleMBPerMinute > 0)
    );
END;
GO

IF NOT EXISTS
(
    SELECT 1
    FROM dbo.MaintenanceExecutionConfig
    WHERE ConfigID = 1
)
BEGIN
    INSERT INTO dbo.MaintenanceExecutionConfig
    (
        ConfigID, WorkersCount, MaxConcurrentRebuild,
        ReserveSeconds, StartupOverheadSeconds,
        RebuildMBPerMinute, ReorganizeMBPerMinute,
        StatsFullscanMBPerMinute, StatsSampleMBPerMinute
    )
    VALUES
    (
        1, 6, 2, 600, 60,
        NULL, NULL, NULL, NULL
    );
END;
GO

/*===========================================================================
  2. СОСТОЯНИЕ ТЕКУЩЕГО ИСПОЛНЕНИЯ

  Одна строка соответствует одному SessionID из этапа 1.
  Статусы:
    0 = подготовлен (очередь ещё не запущена)
    1 = выполняется
    2 = завершён
    3 = завершён с ошибками
    4 = остановлен по окончанию окна (новые задания не выдаются;
        уже выполняющиеся задания продолжают работу)
===========================================================================*/
IF OBJECT_ID(N'dbo.MaintenanceExecution', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.MaintenanceExecution
    (
        SessionID UNIQUEIDENTIFIER NOT NULL
            CONSTRAINT PK_MaintenanceExecution PRIMARY KEY,
        TargetDatabase SYSNAME NOT NULL,
        Status TINYINT NOT NULL
            CONSTRAINT DF_MaintenanceExecution_Status DEFAULT (0),

        WindowStartAt DATETIME2(0) NOT NULL,
        WindowEndAt DATETIME2(0) NOT NULL,
        StopStartingAt DATETIME2(0) NOT NULL,

        WorkersCount TINYINT NOT NULL,
        MaxConcurrentRebuild TINYINT NOT NULL,
        ReserveSeconds INT NOT NULL,

        CreatedAt DATETIME2(0) NOT NULL
            CONSTRAINT DF_MaintenanceExecution_CreatedAt DEFAULT (SYSDATETIME()),
        StartedAt DATETIME2(0) NULL,
        CompletedAt DATETIME2(0) NULL,
        LastErrorNumber INT NULL,
        LastErrorMessage NVARCHAR(4000) NULL,

        CONSTRAINT FK_MaintenanceExecution_MaintenanceSession
            FOREIGN KEY (SessionID)
            REFERENCES dbo.MaintenanceSession(SessionID),
        CONSTRAINT CK_MaintenanceExecution_Status
            CHECK (Status BETWEEN 0 AND 4),
        CONSTRAINT CK_MaintenanceExecution_Window
            CHECK (WindowEndAt > WindowStartAt
                   AND StopStartingAt <= WindowEndAt),
        CONSTRAINT CK_MaintenanceExecution_Workers
            CHECK (WorkersCount BETWEEN 1 AND 10),
        CONSTRAINT CK_MaintenanceExecution_RebuildLimit
            CHECK (MaxConcurrentRebuild BETWEEN 1 AND 2),
        CONSTRAINT CK_MaintenanceExecution_Reserve
            CHECK (ReserveSeconds >= 0)
    );

    CREATE INDEX IX_MaintenanceExecution_Status
        ON dbo.MaintenanceExecution(Status, WindowEndAt);
END;
GO

/*===========================================================================
  3. ОЧЕРЕДЬ ЗАДАНИЙ

  TaskType:
    REBUILD
    REORGANIZE
    UPDATE_STATS

  Status:
    0 = ожидает
    1 = выполняется
    2 = успешно
    3 = ошибка
    4 = пропущено (не помещается в оставшееся окно или иная причина)

  EstimatedWorkMB — объём, к которому применяется скорость из конфигурации.
  EstimatedDurationSeconds рассчитывается при формировании очереди.
  Фактическая длительность сохраняется только для диагностики текущего
  запуска и не используется для оценки будущих запусков.
===========================================================================*/
IF OBJECT_ID(N'dbo.MaintenanceTaskQueue', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.MaintenanceTaskQueue
    (
        TaskID BIGINT IDENTITY(1,1) NOT NULL
            CONSTRAINT PK_MaintenanceTaskQueue PRIMARY KEY CLUSTERED,

        SessionID UNIQUEIDENTIFIER NOT NULL,
        TaskType VARCHAR(20) NOT NULL,
        Status TINYINT NOT NULL
            CONSTRAINT DF_MaintenanceTaskQueue_Status DEFAULT (0),

        ObjectID INT NOT NULL,
        IndexID INT NULL,
        StatsID INT NULL,

        SchemaName SYSNAME NOT NULL,
        TableName SYSNAME NOT NULL,
        IndexName SYSNAME NULL,
        StatsName SYSNAME NULL,

        EstimatedWorkMB DECIMAL(19,2) NOT NULL,
        EstimatedDurationSeconds INT NOT NULL,

        WorkerID NVARCHAR(128) NULL,
        WorkerSPID SMALLINT NULL,
        CreatedAt DATETIME2(0) NOT NULL
            CONSTRAINT DF_MaintenanceTaskQueue_CreatedAt DEFAULT (SYSDATETIME()),
        StartedAt DATETIME2(0) NULL,
        CompletedAt DATETIME2(0) NULL,
        ActualDurationSeconds INT NULL,

        ErrorNumber INT NULL,
        ErrorMessage NVARCHAR(4000) NULL,
        SkipReason NVARCHAR(1000) NULL,

        CONSTRAINT FK_MaintenanceTaskQueue_MaintenanceExecution
            FOREIGN KEY (SessionID)
            REFERENCES dbo.MaintenanceExecution(SessionID),
        CONSTRAINT CK_MaintenanceTaskQueue_TaskType
            CHECK (TaskType IN ('REBUILD', 'REORGANIZE', 'UPDATE_STATS')),
        CONSTRAINT CK_MaintenanceTaskQueue_Status
            CHECK (Status BETWEEN 0 AND 4),
        CONSTRAINT CK_MaintenanceTaskQueue_WorkSize
            CHECK (EstimatedWorkMB >= 0),
        CONSTRAINT CK_MaintenanceTaskQueue_EstimatedDuration
            CHECK (EstimatedDurationSeconds >= 0),
        CONSTRAINT CK_MaintenanceTaskQueue_TaskKeys
            CHECK
            (
                (TaskType IN ('REBUILD', 'REORGANIZE')
                    AND IndexID IS NOT NULL AND StatsID IS NULL)
                OR
                (TaskType = 'UPDATE_STATS'
                    AND StatsID IS NOT NULL)
            )
    );

    CREATE INDEX IX_MaintenanceTaskQueue_Claim
        ON dbo.MaintenanceTaskQueue
           (SessionID, Status, TaskType, EstimatedDurationSeconds, TaskID);

    CREATE INDEX IX_MaintenanceTaskQueue_Worker
        ON dbo.MaintenanceTaskQueue
           (SessionID, Status, WorkerID)
        INCLUDE (TaskType, StartedAt, TaskID);

    CREATE INDEX IX_MaintenanceTaskQueue_Session_Status
        ON dbo.MaintenanceTaskQueue(SessionID, Status, TaskType);
END;
GO

/*===========================================================================
  4. ПРОВЕРКА СОЗДАННОЙ СТРУКТУРЫ И ПАРАМЕТРОВ
===========================================================================*/
SELECT
    ConfigID,
    WorkersCount,
    MaxConcurrentRebuild,
    ReserveSeconds,
    StartupOverheadSeconds,
    RebuildMBPerMinute,
    ReorganizeMBPerMinute,
    StatsFullscanMBPerMinute,
    StatsSampleMBPerMinute,
    UpdatedAt
FROM dbo.MaintenanceExecutionConfig
WHERE ConfigID = 1;

SELECT
    t.name AS TableName,
    SUM(p.rows) AS ApproxRows
FROM sys.tables AS t
LEFT JOIN sys.partitions AS p
    ON p.object_id = t.object_id
   AND p.index_id IN (0, 1)
WHERE t.name IN
(
    N'MaintenanceExecutionConfig',
    N'MaintenanceExecution',
    N'MaintenanceTaskQueue'
)
GROUP BY t.name
ORDER BY t.name;
GO

PRINT N'Структура Stage 2 создана. Исполнение обслуживания не запускалось.';
GO
