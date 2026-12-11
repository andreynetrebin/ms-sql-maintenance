/*
    SPECIAL TABLE REORGANIZE — worker and watchdog
    SQL Server 2014 / Standard Edition.

    Run the worker and watchdog as two independent SQL Agent jobs, in parallel.
    The watchdog is required: REORGANIZE is synchronous and has no native
    statement timeout. It cancels the worker SPID at StopStartingAt.
    Requires permissions to read sys.dm_exec_sessions/requests and KILL sessions.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO
USE [ForReglament_UT];
GO

IF OBJECT_ID(N'dbo.usp_MaintenanceSpecialReorganize_Worker', N'P') IS NOT NULL
    DROP PROCEDURE dbo.usp_MaintenanceSpecialReorganize_Worker;
GO
CREATE PROCEDURE dbo.usp_MaintenanceSpecialReorganize_Worker
    @SessionID UNIQUEIDENTIFIER = NULL,
    @TargetDatabaseFilter SYSNAME = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE
        @TargetDatabase SYSNAME,
        @WindowStartAt DATETIME2(0),
        @StopStartingAt DATETIME2(0),
        @Weekday INT,
        @ExpectedTable SYSNAME,
        @TaskID BIGINT,
        @SchemaName SYSNAME,
        @TableName SYSNAME,
        @IndexName SYSNAME,
        @PartitionNumber INT,
        @IsPartitioned BIT,
        @MetadataSql NVARCHAR(MAX),
        @Sql NVARCHAR(MAX),
        @StartedAt DATETIME2(0),
        @CompletedAt DATETIME2(0),
        @ErrorNumber INT,
        @ErrorMessage NVARCHAR(4000),
        @AppLockResult INT,
        @AppLockResource NVARCHAR(255);

    IF @SessionID IS NULL
    BEGIN
        IF @TargetDatabaseFilter IS NULL
            THROW 51420, N'Задайте @TargetDatabaseFilter для автоматического определения SessionID.', 1;

        SELECT TOP (1) @SessionID = SessionID
        FROM dbo.MaintenanceExecution
        WHERE TargetDatabase = @TargetDatabaseFilter
          AND Status IN (0, 1, 4)
        ORDER BY WindowStartAt DESC, SessionID DESC;
    END;

    SELECT
        @TargetDatabase = TargetDatabase,
        @WindowStartAt = WindowStartAt,
        @StopStartingAt = StopStartingAt
    FROM dbo.MaintenanceExecution
    WHERE SessionID = @SessionID;

    IF @TargetDatabase IS NULL
        THROW 51421, N'Не найдена V2 execution для специального worker.', 1;

    SET @Weekday = ((DATEDIFF(DAY, CONVERT(DATE, '19000101', 112),
                              CONVERT(DATE, @WindowStartAt)) % 7) + 7) % 7;

    SELECT TOP (1) @ExpectedTable = TableName
    FROM dbo.MaintenanceSpecialReorganizeRule
    WHERE IsActive = 1
      AND StartWeekdayOffset = @Weekday
    ORDER BY SchemaName, TableName;

    IF @ExpectedTable IS NULL
    BEGIN
        IF EXISTS (SELECT 1 FROM dbo.MaintenanceSpecialReorganizeQueue WHERE SessionID = @SessionID)
            THROW 51422, N'Для дня старта этого окна специальный REORGANIZE не предусмотрен, но очередь не пуста.', 1;
        EXEC dbo.usp_MaintenanceTryFinalizeV21 @SessionID = @SessionID;
        RETURN;
    END;

    IF EXISTS
    (
        SELECT 1
        FROM dbo.MaintenanceSpecialReorganizeQueue
        WHERE SessionID = @SessionID
          AND TableName <> @ExpectedTable
    )
        THROW 51423, N'Специальная очередь содержит таблицу, не соответствующую дню старта окна.', 1;

    /* A special queue is processed by exactly one worker per execution.
       Session-owned application lock is released automatically if the Agent
       connection is terminated (including by the watchdog). */
    SET @AppLockResource = N'MaintenanceSpecialReorganizeWorker:'
        + CONVERT(NVARCHAR(36), @SessionID);

    EXEC @AppLockResult = sys.sp_getapplock
        @Resource = @AppLockResource,
        @LockMode = 'Exclusive',
        @LockOwner = 'Session',
        @LockTimeout = 0,
        @DbPrincipal = 'public';

    IF @AppLockResult < 0
        THROW 51424, N'Для этой execution уже запущен другой специальный REORGANIZE worker.', 1;

    BEGIN TRY
        WHILE 1 = 1
        BEGIN
            SET @TaskID = NULL;

        IF SYSDATETIME() >= @StopStartingAt
        BEGIN
            UPDATE dbo.MaintenanceSpecialReorganizeQueue
            SET Status = 4,
                CompletedAt = SYSDATETIME(),
                SkipReason = N'Не запущено: достигнут StopStartingAt'
            WHERE SessionID = @SessionID AND Status = 0;
            BREAK;
        END;

        ;WITH NextTask AS
        (
            SELECT TOP (1) *
            FROM dbo.MaintenanceSpecialReorganizeQueue WITH (UPDLOCK, READPAST, ROWLOCK)
            WHERE SessionID = @SessionID AND Status = 0
            ORDER BY PageCount DESC, SpecialTaskID
        )
        UPDATE NextTask
        SET Status = 1,
            WorkerSPID = @@SPID,
            WorkerLoginTime = (SELECT login_time FROM sys.dm_exec_sessions WHERE session_id = @@SPID),
            StartedAt = SYSDATETIME(),
            CompletedAt = NULL,
            ActualDurationSeconds = NULL,
            ErrorNumber = NULL,
            ErrorMessage = NULL,
            SkipReason = NULL;

        SELECT TOP (1)
            @TaskID = SpecialTaskID,
            @SchemaName = SchemaName,
            @TableName = TableName,
            @IndexName = IndexName,
            @PartitionNumber = PartitionNumber,
            @StartedAt = StartedAt
        FROM dbo.MaintenanceSpecialReorganizeQueue
        WHERE SessionID = @SessionID
          AND Status = 1
          AND WorkerSPID = @@SPID
        ORDER BY StartedAt DESC, SpecialTaskID DESC;

        IF @TaskID IS NULL
            BREAK;

        IF EXISTS
        (
            SELECT 1
            FROM dbo.MaintenanceSpecialReorganizeQueue
            WHERE SpecialTaskID = @TaskID
              AND WorkerLoginTime IS NULL
        )
        BEGIN
            UPDATE dbo.MaintenanceSpecialReorganizeQueue
            SET Status = 0,
                WorkerSPID = NULL,
                WorkerLoginTime = NULL,
                StartedAt = NULL
            WHERE SpecialTaskID = @TaskID
              AND Status = 1
              AND WorkerSPID = @@SPID;

            THROW 51426, N'Не удалось записать login_time специального worker; запуск REORGANIZE отменён.', 1;
        END;

        /* Final admission check immediately before starting ALTER INDEX. */
        IF SYSDATETIME() >= @StopStartingAt
           OR EXISTS
           (
               SELECT 1
               FROM dbo.MaintenanceExecution
               WHERE SessionID = @SessionID AND Status = 4
           )
        BEGIN
            UPDATE dbo.MaintenanceSpecialReorganizeQueue
            SET Status = 4,
                CompletedAt = SYSDATETIME(),
                SkipReason = N'Не запущено: допуск закрыт до начала ALTER INDEX',
                WorkerSPID = NULL,
                WorkerLoginTime = NULL
            WHERE SpecialTaskID = @TaskID
              AND Status = 1
              AND WorkerSPID = @@SPID;

            CONTINUE;
        END;

        BEGIN TRY
            /* Determine whether this index belongs to a partition scheme.
               Nonpartitioned indexes must not receive a PARTITION clause. */
            SET @IsPartitioned = NULL;
            SET @MetadataSql = N'
                SELECT @pIsPartitioned = CASE WHEN ds.type = ''PS'' THEN 1 ELSE 0 END
                FROM ' + QUOTENAME(@TargetDatabase) + N'.sys.tables AS t
                INNER JOIN ' + QUOTENAME(@TargetDatabase) + N'.sys.schemas AS s
                    ON s.schema_id = t.schema_id
                INNER JOIN ' + QUOTENAME(@TargetDatabase) + N'.sys.indexes AS i
                    ON i.object_id = t.object_id
                INNER JOIN ' + QUOTENAME(@TargetDatabase) + N'.sys.data_spaces AS ds
                    ON ds.data_space_id = i.data_space_id
                WHERE s.name = @pSchema
                  AND t.name = @pTable
                  AND i.name = @pIndex;';

            EXEC sys.sp_executesql
                @MetadataSql,
                N'@pSchema SYSNAME, @pTable SYSNAME, @pIndex SYSNAME, @pIsPartitioned BIT OUTPUT',
                @pSchema = @SchemaName,
                @pTable = @TableName,
                @pIndex = @IndexName,
                @pIsPartitioned = @IsPartitioned OUTPUT;

            IF @IsPartitioned IS NULL
                THROW 51425, N'Не удалось определить тип схемы размещения индекса специальной очереди.', 1;

            SET @Sql = N'ALTER INDEX ' + QUOTENAME(@IndexName)
                + N' ON ' + QUOTENAME(@TargetDatabase) + N'.'
                + QUOTENAME(@SchemaName) + N'.' + QUOTENAME(@TableName)
                + N' REORGANIZE'
                + CASE WHEN @IsPartitioned = 1
                       THEN N' PARTITION = ' + CONVERT(NVARCHAR(12), @PartitionNumber)
                       ELSE N'' END
                + N';';

            EXEC sys.sp_executesql @Sql;

            SET @CompletedAt = SYSDATETIME();
            UPDATE dbo.MaintenanceSpecialReorganizeQueue
            SET Status = 2,
                CompletedAt = @CompletedAt,
                ActualDurationSeconds = DATEDIFF(SECOND, @StartedAt, @CompletedAt),
                WorkerSPID = NULL,
                WorkerLoginTime = NULL
            WHERE SpecialTaskID = @TaskID AND Status = 1;
        END TRY
        BEGIN CATCH
            SET @CompletedAt = SYSDATETIME();
            SET @ErrorNumber = ERROR_NUMBER();
            SET @ErrorMessage = ERROR_MESSAGE();

            UPDATE dbo.MaintenanceSpecialReorganizeQueue
            SET Status = 3,
                CompletedAt = @CompletedAt,
                ActualDurationSeconds = DATEDIFF(SECOND, @StartedAt, @CompletedAt),
                ErrorNumber = @ErrorNumber,
                ErrorMessage = @ErrorMessage,
                WorkerSPID = NULL,
                WorkerLoginTime = NULL
            WHERE SpecialTaskID = @TaskID AND Status = 1;
        END CATCH;
        END;
    END TRY
    BEGIN CATCH
        EXEC sys.sp_releaseapplock
            @Resource = @AppLockResource,
            @LockOwner = 'Session',
            @DbPrincipal = 'public';
        THROW;
    END CATCH;

    EXEC sys.sp_releaseapplock
        @Resource = @AppLockResource,
        @LockOwner = 'Session',
        @DbPrincipal = 'public';

    EXEC dbo.usp_MaintenanceTryFinalizeV21 @SessionID = @SessionID;
END;
GO

IF OBJECT_ID(N'dbo.usp_MaintenanceSpecialReorganize_Watchdog', N'P') IS NOT NULL
    DROP PROCEDURE dbo.usp_MaintenanceSpecialReorganize_Watchdog;
GO
CREATE PROCEDURE dbo.usp_MaintenanceSpecialReorganize_Watchdog
    @SessionID UNIQUEIDENTIFIER = NULL,
    @TargetDatabaseFilter SYSNAME = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE
        @StopStartingAt DATETIME2(0),
        @TaskID BIGINT,
        @SPID SMALLINT,
        @LoginTime DATETIME,
        @CurrentLoginTime DATETIME,
        @KillSql NVARCHAR(50),
        @HasRows INT,
        @ActiveCount INT;

    IF @SessionID IS NULL
    BEGIN
        IF @TargetDatabaseFilter IS NULL
            THROW 51430, N'Задайте @TargetDatabaseFilter для автоматического определения SessionID.', 1;

        SELECT TOP (1) @SessionID = SessionID
        FROM dbo.MaintenanceExecution
        WHERE TargetDatabase = @TargetDatabaseFilter
          AND Status IN (0, 1, 4)
        ORDER BY WindowStartAt DESC, SessionID DESC;
    END;

    SELECT @StopStartingAt = StopStartingAt
    FROM dbo.MaintenanceExecution
    WHERE SessionID = @SessionID;

    IF @StopStartingAt IS NULL
        THROW 51431, N'Не найдена V2 execution для watchdog.', 1;

    WHILE 1 = 1
    BEGIN
        SELECT
            @HasRows = COUNT(*),
            @ActiveCount = SUM(CASE WHEN Status = 1 THEN 1 ELSE 0 END)
        FROM dbo.MaintenanceSpecialReorganizeQueue
        WHERE SessionID = @SessionID;

        SET @HasRows = ISNULL(@HasRows, 0);
        SET @ActiveCount = ISNULL(@ActiveCount, 0);

        IF @HasRows = 0 OR (@ActiveCount = 0 AND NOT EXISTS
            (SELECT 1 FROM dbo.MaintenanceSpecialReorganizeQueue
             WHERE SessionID = @SessionID AND Status = 0))
            BREAK;

        IF SYSDATETIME() >= @StopStartingAt
        BEGIN
            /* The cutoff is global: close standard admission as well. */
            UPDATE dbo.MaintenanceTableTaskQueue
            SET Status = 4,
                CompletedAt = SYSDATETIME(),
                SkipReason = N'Не запущено: достигнут StopStartingAt'
            WHERE SessionID = @SessionID
              AND Status = 0;

            UPDATE dbo.MaintenanceExecution
            SET Status = 4
            WHERE SessionID = @SessionID
              AND Status IN (0, 1);

            UPDATE dbo.MaintenanceSpecialReorganizeQueue
            SET Status = 4,
                CompletedAt = SYSDATETIME(),
                SkipReason = N'Не запущено: достигнут StopStartingAt'
            WHERE SessionID = @SessionID
              AND Status = 0;

            IF @ActiveCount > 0
            BEGIN
                SET @TaskID = NULL;
                SET @SPID = NULL;
                SET @LoginTime = NULL;
                SET @CurrentLoginTime = NULL;

                /*
                   Recheck the task immediately before cancellation. Transition
                   Status=1 to Status=4 in autocommit mode; if the worker already
                   completed, no row is changed and its idle session is not killed.
                   Keep SPID/login_time until the exact session has disappeared.
                */
                SELECT TOP (1)
                    @TaskID = SpecialTaskID,
                    @SPID = WorkerSPID,
                    @LoginTime = WorkerLoginTime
                FROM dbo.MaintenanceSpecialReorganizeQueue
                WHERE SessionID = @SessionID AND Status = 1
                ORDER BY StartedAt;

                IF @TaskID IS NOT NULL
                BEGIN
                    IF @SPID IS NULL OR @LoginTime IS NULL
                        THROW 51432, N'Watchdog не может безопасно определить SPID специального worker.', 1;

                    IF EXISTS
                    (
                        SELECT 1
                        FROM dbo.MaintenanceSpecialReorganizeQueue
                        WHERE SpecialTaskID = @TaskID
                          AND SessionID = @SessionID
                          AND Status = 1
                          AND WorkerSPID = @SPID
                          AND WorkerLoginTime = @LoginTime
                    )
                    BEGIN
                        SELECT @CurrentLoginTime = login_time
                        FROM sys.dm_exec_sessions
                        WHERE session_id = @SPID;

                        /* A different login_time means the original session is gone. */
                        IF @CurrentLoginTime = @LoginTime
                        BEGIN
                            SET @KillSql = N'KILL ' + CONVERT(NVARCHAR(10), @SPID) + N';';
                            EXEC (@KillSql);

                            WHILE EXISTS
                            (
                                SELECT 1 FROM sys.dm_exec_sessions
                                WHERE session_id = @SPID AND login_time = @LoginTime
                            )
                                WAITFOR DELAY '00:00:02';
                        END;

                        /* Status=4 is written only after the original session is gone. */
                        UPDATE dbo.MaintenanceSpecialReorganizeQueue
                        SET Status = 4,
                            CompletedAt = SYSDATETIME(),
                            ActualDurationSeconds =
                                CASE WHEN StartedAt IS NULL THEN NULL
                                     ELSE DATEDIFF(SECOND, StartedAt, SYSDATETIME()) END,
                            SkipReason = N'Операция отменена watchdog по достижении StopStartingAt; результат REORGANIZE считается неопределённым',
                            WorkerSPID = NULL,
                            WorkerLoginTime = NULL
                        WHERE SpecialTaskID = @TaskID
                          AND Status = 1
                          AND WorkerSPID = @SPID
                          AND WorkerLoginTime = @LoginTime;
                    END;
                END;
            END;

            BREAK;
        END;

        WAITFOR DELAY '00:00:02';
    END;

    EXEC dbo.usp_MaintenanceTryFinalizeV21 @SessionID = @SessionID;
END;
GO

PRINT N'Special REORGANIZE worker and watchdog procedures created.';
GO
