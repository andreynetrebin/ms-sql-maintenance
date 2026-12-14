/*
    SPECIAL TABLE REORGANIZE — additive Stage 2 V2 extension
    SQL Server 2014 / Standard Edition
    Run after Stage2V2_TableAffinity_Schema.sql.

    The two special tables never enter the standard REBUILD/REORGANIZE path.
    UPDATE_STATS remains enabled except on the corresponding special
    REORGANIZE night, when statistics are skipped for that table.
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
        WorkerLoginTime DATETIME NULL,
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

IF COL_LENGTH(N'dbo.MaintenanceSpecialReorganizeQueue', N'WorkerLoginTime') IS NULL
    ALTER TABLE dbo.MaintenanceSpecialReorganizeQueue ADD WorkerLoginTime DATETIME NULL;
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
        ORDER BY e.WindowStartAt DESC, e.SessionID DESC;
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

    /* REBUILD/REORGANIZE are always prohibited for special tables.
       UPDATE_STATS is skipped only on that table's own REORGANIZE night. */
    UPDATE task
    SET Status = 4,
        CompletedAt = SYSDATETIME(),
        SkipReason = CASE
            WHEN task.TaskType = 'UPDATE_STATS'
                THEN N'UPDATE_STATS пропущен: сегодня специальный REORGANIZE этой таблицы'
            ELSE N'REBUILD/REORGANIZE для специальной таблицы запрещён; обслуживание выполняется отдельным worker'
        END
    FROM dbo.MaintenanceTableTaskQueue AS task
    INNER JOIN dbo.MaintenanceTableQueue AS tbl
        ON tbl.TableQueueID = task.TableQueueID
    WHERE task.SessionID = @SessionID
      AND task.Status = 0
      AND EXISTS
      (
          SELECT 1
          FROM dbo.MaintenanceSpecialReorganizeRule AS specialRule
          WHERE specialRule.IsActive = 1
            AND specialRule.SchemaName = tbl.SchemaName
            AND specialRule.TableName = tbl.TableName
      )
      AND
      (
          task.TaskType IN ('REBUILD', 'REORGANIZE')
          OR
          (
              task.TaskType = 'UPDATE_STATS'
              AND EXISTS
              (
                  SELECT 1
                  FROM dbo.MaintenanceSpecialReorganizeRule AS specialRule
                  WHERE specialRule.IsActive = 1
                    AND specialRule.SchemaName = tbl.SchemaName
                    AND specialRule.TableName = tbl.TableName
                    AND specialRule.StartWeekdayOffset = @Weekday
              )
          )
      );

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
      AND EXISTS
      (
          SELECT 1
          FROM dbo.MaintenanceSpecialReorganizeRule AS specialRule
          WHERE specialRule.IsActive = 1
            AND specialRule.SchemaName = tbl.SchemaName
            AND specialRule.TableName = tbl.TableName
      )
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

    DECLARE
        @SpecialSchema SYSNAME,
        @SpecialTable SYSNAME,
        @MinPageCount BIGINT,
        @MinFragmentationPct DECIMAL(9,4),
        @MaxFragmentationPct DECIMAL(9,4);

    SELECT TOP (1)
        @SpecialSchema = SchemaName,
        @SpecialTable = TableName,
        @MinPageCount = MinPageCount,
        @MinFragmentationPct = MinFragmentationPct,
        @MaxFragmentationPct = MaxFragmentationPct
    FROM dbo.MaintenanceSpecialReorganizeRule
    WHERE IsActive = 1
      AND StartWeekdayOffset = @Weekday
    ORDER BY SchemaName, TableName;

    IF @SpecialTable IS NULL
    BEGIN
        PRINT N'Для дня старта этого окна специальный REORGANIZE не предусмотрен. UPDATE_STATS для обеих специальных таблиц остаётся в стандартной очереди.';
        RETURN;
    END;

    IF EXISTS (SELECT 1 FROM dbo.MaintenanceSpecialReorganizeQueue WHERE SessionID = @SessionID)
        THROW 51405, N'Специальная очередь для SessionID уже построена.', 1;

    DECLARE @Sql NVARCHAR(MAX);
    SET @Sql = N'
    USE ' + QUOTENAME(@TargetDatabase) + N';
    INSERT INTO ForReglament_UT.dbo.MaintenanceSpecialReorganizeQueue
    (
        SessionID, TargetDatabase, ObjectID, SchemaName, TableName,
        IndexID, IndexName, PartitionNumber, PageCount, FragmentationPct
    )
    SELECT
        @pSessionID, @pDatabase, t.object_id, s.name, t.name,
        i.index_id, i.name, ps.partition_number, ps.page_count,
        CONVERT(DECIMAL(9,4), ps.avg_fragmentation_in_percent)
    FROM sys.tables AS t
    INNER JOIN sys.schemas AS s
        ON s.schema_id = t.schema_id
    INNER JOIN sys.indexes AS i
        ON i.object_id = t.object_id
    CROSS APPLY sys.dm_db_index_physical_stats
        (DB_ID(), t.object_id, i.index_id, NULL, ''SAMPLED'') AS ps
    WHERE s.name = @pSchema
      AND t.name = @pTable
      AND i.index_id > 0
      AND i.type IN (1, 2)
      AND i.is_disabled = 0
      AND i.is_hypothetical = 0
      AND i.allow_page_locks = 1
      AND ps.alloc_unit_type_desc = ''IN_ROW_DATA''
      AND ps.index_level = 0
      AND ps.page_count >= @pMinPages
      AND ps.avg_fragmentation_in_percent >= @pMinFrag
      AND ps.avg_fragmentation_in_percent <= @pMaxFrag;';

    EXEC sys.sp_executesql
        @Sql,
        N'@pSessionID UNIQUEIDENTIFIER, @pDatabase SYSNAME, @pSchema SYSNAME, @pTable SYSNAME,
          @pMinPages BIGINT, @pMinFrag DECIMAL(9,4), @pMaxFrag DECIMAL(9,4)',
        @pSessionID = @SessionID,
        @pDatabase = @TargetDatabase,
        @pSchema = @SpecialSchema,
        @pTable = @SpecialTable,
        @pMinPages = @MinPageCount,
        @pMinFrag = @MinFragmentationPct,
        @pMaxFrag = @MaxFragmentationPct;

    PRINT N'Special REORGANIZE queue prepared for '
        + QUOTENAME(@SpecialSchema) + N'.' + QUOTENAME(@SpecialTable)
        + N'. Candidate thresholds were read from MaintenanceSpecialReorganizeRule.';
END;
GO

PRINT N'Special REORGANIZE schema and queue preparation procedure created.';
GO
