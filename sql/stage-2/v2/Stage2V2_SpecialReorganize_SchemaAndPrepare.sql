/*
    SPECIAL TABLE REORGANIZE — additive Stage 2 V2 extension
    SQL Server 2014 / Standard Edition
    Run after Stage2V2_TableAffinity_Schema.sql.

    The two special tables never enter the standard REBUILD/REORGANIZE path.
    Their UPDATE STATISTICS tasks remain in the regular V2 queue every night.
    Special REORGANIZE candidates are built only for the night selected by
    MaintenanceExecution.WindowStartAt (Friday/Saturday), not current date.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO
USE [ForReglament_UT];
GO

IF OBJECT_ID(N'dbo.MaintenanceSpecialReorganizeQueue', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.MaintenanceSpecialReorganizeQueue
    (
        SpecialTaskID BIGINT IDENTITY(1,1) NOT NULL
            CONSTRAINT PK_MaintenanceSpecialReorganizeQueue PRIMARY KEY CLUSTERED,
        SessionID UNIQUEIDENTIFIER NOT NULL,
        TargetDatabase SYSNAME NOT NULL,
        ObjectID INT NOT NULL,
        SchemaName SYSNAME NOT NULL,
        TableName SYSNAME NOT NULL,
        IndexID INT NOT NULL,
        IndexName SYSNAME NOT NULL,
        PartitionNumber INT NOT NULL,
        PageCount BIGINT NOT NULL,
        FragmentationPct DECIMAL(9,4) NOT NULL,
        Status TINYINT NOT NULL
            CONSTRAINT DF_MSRQ_Status DEFAULT (0),
        WorkerSPID SMALLINT NULL,
        StartedAt DATETIME2(0) NULL,
        CompletedAt DATETIME2(0) NULL,
        ActualDurationSeconds INT NULL,
        ErrorNumber INT NULL,
        ErrorMessage NVARCHAR(4000) NULL,
        SkipReason NVARCHAR(1000) NULL,
        CreatedAt DATETIME2(0) NOT NULL
            CONSTRAINT DF_MSRQ_CreatedAt DEFAULT (SYSDATETIME()),
        CONSTRAINT FK_MSRQ_Execution
            FOREIGN KEY (SessionID) REFERENCES dbo.MaintenanceExecution(SessionID),
        CONSTRAINT UQ_MSRQ_Session_Index_Partition
            UNIQUE (SessionID, ObjectID, IndexID, PartitionNumber),
        CONSTRAINT CK_MSRQ_Status CHECK (Status BETWEEN 0 AND 4),
        CONSTRAINT CK_MSRQ_Candidate CHECK
            (PageCount >= 1000 AND FragmentationPct >= 15.0 AND FragmentationPct <= 30.0)
    );

    CREATE INDEX IX_MSRQ_Claim
        ON dbo.MaintenanceSpecialReorganizeQueue(SessionID, Status, PageCount DESC)
        INCLUDE (ObjectID, IndexID, PartitionNumber, WorkerSPID);
END;
GO

IF OBJECT_ID(N'dbo.usp_MaintenanceSpecialReorganize_Prepare', N'P') IS NOT NULL
    DROP PROCEDURE dbo.usp_MaintenanceSpecialReorganize_Prepare;
GO
CREATE PROCEDURE dbo.usp_MaintenanceSpecialReorganize_Prepare
    @SessionID UNIQUEIDENTIFIER = NULL,
    @TargetDatabaseFilter SYSNAME = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @SessionID IS NULL
    BEGIN
        IF @TargetDatabaseFilter IS NULL
            THROW 51401, N'Задайте @TargetDatabaseFilter для автоматического определения SessionID.', 1;

        SELECT TOP (1) @SessionID = e.SessionID
        FROM dbo.MaintenanceExecution AS e
        WHERE e.TargetDatabase = @TargetDatabaseFilter
          AND e.Status IN (0, 1)
        ORDER BY e.CreatedAt DESC, e.SessionID DESC;
    END;

    IF @SessionID IS NULL
        THROW 51402, N'Не найдена активная V2 execution для специальной подготовки.', 1;

    IF NOT EXISTS
    (
        SELECT 1 FROM dbo.MaintenanceExecution
        WHERE SessionID = @SessionID AND Status IN (0, 1)
    )
        THROW 51403, N'V2 execution должна быть создана и ещё не завершена.', 1;

    IF EXISTS
    (
        SELECT 1 FROM dbo.MaintenanceTableTaskQueue
        WHERE SessionID = @SessionID AND Status = 1
    )
        THROW 51404, N'Нельзя исключать специальные таблицы после старта стандартных workers.', 1;

    /* Keep UPDATE_STATS, but permanently remove standard REBUILD/REORGANIZE
       tasks for both special tables from this execution. */
    UPDATE task
    SET Status = 4,
        CompletedAt = SYSDATETIME(),
        SkipReason = N'Таблица обслуживается специальным расписанием; стандартные REBUILD/REORGANIZE запрещены'
    FROM dbo.MaintenanceTableTaskQueue AS task
    INNER JOIN dbo.MaintenanceTableQueue AS tbl
        ON tbl.TableQueueID = task.TableQueueID
    WHERE task.SessionID = @SessionID
      AND task.Status = 0
      AND task.TaskType IN ('REBUILD', 'REORGANIZE')
      AND tbl.TableName IN (N'_AccumRg44591', N'_AccumRgTn44629');

    /* Recalculate table scheduling weights using only still-queued tasks. */
    UPDATE tbl
    SET EstimatedDurationSeconds = ISNULL(x.RemainingSeconds, 0)
    FROM dbo.MaintenanceTableQueue AS tbl
    OUTER APPLY
    (
        SELECT SUM(CONVERT(BIGINT, task.EstimatedDurationSeconds)) AS RemainingSeconds
        FROM dbo.MaintenanceTableTaskQueue AS task
        WHERE task.TableQueueID = tbl.TableQueueID
          AND task.Status = 0
    ) AS x
    WHERE tbl.SessionID = @SessionID
      AND tbl.TableName IN (N'_AccumRg44591', N'_AccumRgTn44629')
      AND tbl.Status = 0;

    DECLARE @TargetDatabase SYSNAME, @WindowStartAt DATETIME2(0), @Weekday INT;
    SELECT
        @TargetDatabase = TargetDatabase,
        @WindowStartAt = WindowStartAt
    FROM dbo.MaintenanceExecution
    WHERE SessionID = @SessionID;

    /* 1900-01-01 was Monday. Modulo 7: Friday=4, Saturday=5. */
    SET @Weekday = ((DATEDIFF(DAY, CONVERT(DATE, '19000101', 112),
                              CONVERT(DATE, @WindowStartAt)) % 7) + 7) % 7;

    DECLARE @SpecialTable SYSNAME;
    SET @SpecialTable =
        CASE @Weekday
            WHEN 4 THEN N'_AccumRg44591'
            WHEN 5 THEN N'_AccumRgTn44629'
            ELSE NULL
        END;

    IF @SpecialTable IS NULL
    BEGIN
        PRINT N'Для дня старта этого окна специальный REORGANIZE не предусмотрен. Стандартные UPDATE STATISTICS остаются в очереди.';
        RETURN;
    END;

    IF EXISTS (SELECT 1 FROM dbo.MaintenanceSpecialReorganizeQueue WHERE SessionID = @SessionID)
        THROW 51405, N'Специальная очередь для SessionID уже построена.', 1;

    DECLARE @ObjectID INT, @SchemaName SYSNAME;
    SELECT
        @ObjectID = t.object_id,
        @SchemaName = s.name
    FROM
        (SELECT @TargetDatabase AS DatabaseName) AS d
    CROSS JOIN sys.schemas AS s
    INNER JOIN sys.tables AS t ON t.schema_id = s.schema_id
    WHERE 1 = 0; -- Object metadata is resolved in target-database dynamic SQL below.

    DECLARE @Sql NVARCHAR(MAX);
    SET @Sql = N'
    INSERT INTO dbo.MaintenanceSpecialReorganizeQueue
    (
        SessionID, TargetDatabase, ObjectID, SchemaName, TableName,
        IndexID, IndexName, PartitionNumber, PageCount, FragmentationPct
    )
    SELECT
        @pSessionID, @pDatabase, t.object_id, s.name, t.name,
        i.index_id, i.name, ps.partition_number, ps.page_count,
        CONVERT(DECIMAL(9,4), ps.avg_fragmentation_in_percent)
    FROM ' + QUOTENAME(@TargetDatabase) + N'.sys.tables AS t
    INNER JOIN ' + QUOTENAME(@TargetDatabase) + N'.sys.schemas AS s
        ON s.schema_id = t.schema_id
    INNER JOIN ' + QUOTENAME(@TargetDatabase) + N'.sys.indexes AS i
        ON i.object_id = t.object_id
    CROSS APPLY ' + QUOTENAME(@TargetDatabase) + N'.sys.dm_db_index_physical_stats
        (DB_ID(@pDatabase), t.object_id, i.index_id, NULL, ''SAMPLED'') AS ps
    WHERE t.name = @pTable
      AND i.index_id > 0
      AND i.type IN (1, 2)
      AND i.is_disabled = 0
      AND i.is_hypothetical = 0
      AND ps.alloc_unit_type_desc = ''IN_ROW_DATA''
      AND ps.index_level = 0
      AND ps.page_count >= 1000
      AND ps.avg_fragmentation_in_percent >= 15.0
      AND ps.avg_fragmentation_in_percent <= 30.0;';

    EXEC sys.sp_executesql
        @Sql,
        N'@pSessionID UNIQUEIDENTIFIER, @pDatabase SYSNAME, @pTable SYSNAME',
        @pSessionID = @SessionID,
        @pDatabase = @TargetDatabase,
        @pTable = @SpecialTable;

    PRINT N'Special REORGANIZE queue prepared for '
        + QUOTENAME(@SpecialTable) + N'. Only indexes in the 15-30% range and >=1000 pages were selected.';
END;
GO

PRINT N'Special REORGANIZE schema and queue preparation procedure created.';
GO
