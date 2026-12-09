/*
    STAGE 2 V2 — TABLE-AFFINITY WORKER
    SQL Server 2014 / Standard Edition
    Service database: ForReglament_UT

    One worker owns one table at a time.
    Operations for a table are sequential: REBUILD -> REORGANIZE -> UPDATE_STATS.
    A global MAXDOP budget and MaxConcurrentRebuild are enforced at task start.
    The MAXDOP budget is reread from MaintenanceExecution before every admission.
    Running commands are never killed when the maintenance window closes.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO
USE [ForReglament_UT];
GO

IF OBJECT_ID(N'dbo.usp_MaintenanceWorkerV2', N'P') IS NOT NULL
    DROP PROCEDURE dbo.usp_MaintenanceWorkerV2;
GO

CREATE PROCEDURE dbo.usp_MaintenanceWorkerV2
    @SessionID UNIQUEIDENTIFIER = NULL,
    @WorkerNo INT = NULL,
    @TargetDatabaseFilter SYSNAME = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE
        @TargetDatabase SYSNAME,
        @ExecutionStatus TINYINT,
        @WorkersCount INT,
        @MaxConcurrentRebuild INT,
        @WindowStartAt DATETIME2(0),
        @StopStartingAt DATETIME2(0),
        @MaxParallelDopBudget INT,
        @Now DATETIME2(0),
        @RemainingSeconds INT,
        @WorkerID NVARCHAR(128),
        @WorkerLockResource NVARCHAR(255),
        @ClaimLockResource NVARCHAR(255),
        @LockResult INT,
        @TableQueueID BIGINT,
        @ObjectID INT,
        @SchemaName SYSNAME,
        @TableName SYSNAME,
        @TableMaxDOP INT,
        @TableStartedAt DATETIME2(0),
        @TaskID BIGINT,
        @TaskType VARCHAR(20),
        @IndexID INT,
        @IndexName SYSNAME,
        @StatsName SYSNAME,
        @TaskMaxDOP INT,
        @EstimatedDurationSeconds INT,
        @RunningDop INT,
        @RunningRebuilds INT,
        @RunningTables INT,
        @QueuedTables INT,
        @RunningTasks INT,
        @Sql NVARCHAR(MAX),
        @TaskStartedAt DATETIME2(0),
        @TaskCompletedAt DATETIME2(0),
        @ActualDurationSeconds INT,
        @ErrorNumber INT,
        @ErrorMessage NVARCHAR(4000),
        @HasTable BIT,
        @HasTask BIT,
        @TableErrorCount INT;

    IF @WorkerNo IS NULL OR @WorkerNo < 1
        THROW 51302, N'@WorkerNo должен быть положительным числом.', 1;

    IF @SessionID IS NULL
    BEGIN
        DECLARE @ActiveExecutionCount INT;

        SELECT @ActiveExecutionCount = COUNT(*)
        FROM dbo.MaintenanceExecution AS me
        WHERE me.Status IN (0, 1, 4)
          AND (@TargetDatabaseFilter IS NULL OR me.TargetDatabase = @TargetDatabaseFilter);

        IF @ActiveExecutionCount <> 1
            THROW 51301, N'Автоматический выбор SessionID невозможен: должно быть ровно одно активное исполнение. Укажите SessionID явно или задайте TargetDatabaseFilter.', 1;

        SELECT TOP (1) @SessionID = me.SessionID
        FROM dbo.MaintenanceExecution AS me
        WHERE me.Status IN (0, 1, 4)
          AND (@TargetDatabaseFilter IS NULL OR me.TargetDatabase = @TargetDatabaseFilter);
    END;

    SELECT
        @TargetDatabase = TargetDatabase,
        @ExecutionStatus = Status,
        @WorkersCount = WorkersCount,
        @MaxConcurrentRebuild = MaxConcurrentRebuild,
        @WindowStartAt = WindowStartAt,
        @StopStartingAt = StopStartingAt,
        @MaxParallelDopBudget = MaxParallelDopBudget
    FROM dbo.MaintenanceExecution
    WHERE SessionID = @SessionID;

    IF @TargetDatabase IS NULL
        THROW 51303, N'Исполнение не найдено. Сначала сформируйте очередь V2.', 1;
    IF @ExecutionStatus IN (2, 3)
        THROW 51304, N'Исполнение уже завершено. Повторный запуск запрещён.', 1;
    IF @WorkerNo > @WorkersCount
        THROW 51305, N'WorkerNo превышает WorkersCount.', 1;
    IF DB_ID(@TargetDatabase) IS NULL
        THROW 51306, N'Целевая база данных недоступна.', 1;

    IF @MaxParallelDopBudget IS NULL OR @MaxParallelDopBudget < 1
        THROW 51307, N'Некорректен MaxParallelDopBudget.', 1;

    SET @WorkerID = CONVERT(NVARCHAR(36), @SessionID)
                    + N':W' + CONVERT(NVARCHAR(10), @WorkerNo);
    SET @WorkerLockResource = N'MaintenanceWorkerV2:'
                    + CONVERT(NVARCHAR(36), @SessionID)
                    + N':' + CONVERT(NVARCHAR(10), @WorkerNo);
    SET @ClaimLockResource = N'MaintenanceClaimV2:'
                    + CONVERT(NVARCHAR(36), @SessionID);

    EXEC @LockResult = sys.sp_getapplock
        @Resource = @WorkerLockResource,
        @LockMode = 'Exclusive',
        @LockOwner = 'Session',
        @LockTimeout = 0,
        @DbPrincipal = 'public';

    IF @LockResult < 0
        THROW 51308, N'Worker с таким номером уже запущен для этой сессии.', 1;

    PRINT N'Stage 2 V2 worker started: ' + @WorkerID;

    /* Never silently resume a table after a lost connection. A task may have
       completed in SQL Server while its completion status was not persisted.
       Resolve such ownership explicitly with Stage2V2_RecoverWorker.sql. */
    IF EXISTS
    (
        SELECT 1
        FROM dbo.MaintenanceTableQueue
        WHERE SessionID = @SessionID
          AND Status = 1
          AND WorkerID = @WorkerID
    )
    OR EXISTS
    (
        SELECT 1
        FROM dbo.MaintenanceTableTaskQueue
        WHERE SessionID = @SessionID
          AND Status = 1
          AND WorkerID = @WorkerID
    )
    BEGIN
        EXEC sys.sp_releaseapplock
            @Resource = @WorkerLockResource,
            @LockOwner = 'Session',
            @DbPrincipal = 'public';
        THROW 51315, N'Обнаружена незавершённая работа этого worker. Сначала выполните ручное восстановление через Stage2V2_RecoverWorker.sql.', 1;
    END;

    BEGIN TRY
        WHILE 1 = 1
        BEGIN
            SET @Now = SYSDATETIME();

            /* Wait until the scheduled start. */
            IF @Now < @WindowStartAt
            BEGIN
                WAITFOR DELAY '00:00:02';
                CONTINUE;
            END;

            /* Stop assigning new tables/tasks; already running commands finish. */
            IF @Now >= @StopStartingAt
            BEGIN
                BEGIN TRANSACTION;

                EXEC @LockResult = sys.sp_getapplock
                    @Resource = @ClaimLockResource,
                    @LockMode = 'Exclusive',
                    @LockOwner = 'Transaction',
                    @LockTimeout = 15000,
                    @DbPrincipal = 'public';

                IF @LockResult < 0
                    THROW 51309, N'Не удалось получить блокировку очереди V2.', 1;

                UPDATE dbo.MaintenanceTableQueue
                SET Status = 4,
                    CompletedAt = @Now,
                    SkipReason = N'Резервное время: новые таблицы больше не запускаются'
                WHERE SessionID = @SessionID AND Status = 0;

                UPDATE dbo.MaintenanceTableTaskQueue
                SET Status = 4,
                    CompletedAt = @Now,
                    SkipReason = N'Резервное время: новые операции больше не запускаются'
                WHERE SessionID = @SessionID AND Status = 0;

                UPDATE dbo.MaintenanceExecution
                SET Status = 4
                WHERE SessionID = @SessionID AND Status IN (0, 1);

                /* This worker has no command running now. Release its table
                   after marking any remaining operations skipped. Other workers'
                   currently running commands keep their table ownership. */
                UPDATE mtq
                SET Status = 4,
                    CompletedAt = @Now,
                    SkipReason = N'Оставшиеся операции таблицы не запускаются после StopStartingAt'
                FROM dbo.MaintenanceTableQueue AS mtq
                WHERE mtq.SessionID = @SessionID
                  AND mtq.Status = 1
                  AND mtq.WorkerID = @WorkerID
                  AND NOT EXISTS
                  (
                      SELECT 1
                      FROM dbo.MaintenanceTableTaskQueue AS active_task
                      WHERE active_task.TableQueueID = mtq.TableQueueID
                        AND active_task.Status = 1
                  );

                SELECT @RunningTables = COUNT(*)
                FROM dbo.MaintenanceTableQueue
                WHERE SessionID = @SessionID AND Status = 1;

                IF @RunningTables = 0
                BEGIN
                    UPDATE dbo.MaintenanceExecution
                    SET Status =
                        CASE WHEN EXISTS
                        (
                            SELECT 1 FROM dbo.MaintenanceTableTaskQueue
                            WHERE SessionID = @SessionID AND Status = 3
                        )
                        THEN 3 ELSE 2 END,
                        CompletedAt = ISNULL(CompletedAt, @Now)
                    WHERE SessionID = @SessionID;
                END;

                COMMIT TRANSACTION;

                IF @RunningTables = 0
                    BREAK;

                /* If this worker owns a table, its current command is outside
                   this branch and will finish before the next loop. */
                WAITFOR DELAY '00:00:02';
                CONTINUE;
            END;

            /* If a table is already owned by this worker, continue it. */
            SELECT TOP (1)
                @TableQueueID = TableQueueID,
                @ObjectID = ObjectID,
                @SchemaName = SchemaName,
                @TableName = TableName,
                @TableMaxDOP = MaxDOP,
                @TableStartedAt = StartedAt
            FROM dbo.MaintenanceTableQueue
            WHERE SessionID = @SessionID
              AND Status = 1
              AND WorkerID = @WorkerID
            ORDER BY TableQueueID;

            SET @HasTable = CASE WHEN @TableQueueID IS NULL THEN 0 ELSE 1 END;

            /* Claim a whole table. Longest estimated tables are assigned first
               (LPT list scheduling); each worker then processes its table serially. */
            IF @HasTable = 0
            BEGIN
                SET @TableQueueID = NULL;

                BEGIN TRANSACTION;

                EXEC @LockResult = sys.sp_getapplock
                    @Resource = @ClaimLockResource,
                    @LockMode = 'Exclusive',
                    @LockOwner = 'Transaction',
                    @LockTimeout = 15000,
                    @DbPrincipal = 'public';

                IF @LockResult < 0
                    THROW 51310, N'Не удалось получить блокировку захвата таблицы.', 1;

                SELECT
                    @ExecutionStatus = Status,
                    @WindowStartAt = WindowStartAt,
                    @StopStartingAt = StopStartingAt
                FROM dbo.MaintenanceExecution WITH (UPDLOCK, HOLDLOCK)
                WHERE SessionID = @SessionID;

                SET @Now = SYSDATETIME();

                IF @Now < @StopStartingAt AND @ExecutionStatus <> 4
                BEGIN
                    ;WITH NextTable AS
                    (
                        SELECT TOP (1) *
                        FROM dbo.MaintenanceTableQueue WITH (UPDLOCK, ROWLOCK)
                        WHERE SessionID = @SessionID AND Status = 0
                        ORDER BY EstimatedDurationSeconds DESC, TableQueueID
                    )
                    UPDATE NextTable
                    SET Status = 1,
                        WorkerID = @WorkerID,
                        WorkerSPID = @@SPID,
                        StartedAt = @Now,
                        CompletedAt = NULL,
                        ActualDurationSeconds = NULL,
                        ErrorCount = 0,
                        ErrorMessage = NULL,
                        SkipReason = NULL;

                    SELECT TOP (1)
                        @TableQueueID = TableQueueID,
                        @ObjectID = ObjectID,
                        @SchemaName = SchemaName,
                        @TableName = TableName,
                        @TableMaxDOP = MaxDOP,
                        @TableStartedAt = StartedAt
                    FROM dbo.MaintenanceTableQueue
                    WHERE SessionID = @SessionID
                      AND Status = 1
                      AND WorkerID = @WorkerID
                    ORDER BY StartedAt DESC, TableQueueID DESC;
                END;

                IF @TableQueueID IS NOT NULL
                BEGIN
                    UPDATE dbo.MaintenanceExecution
                    SET Status = 1, StartedAt = ISNULL(StartedAt, @Now)
                    WHERE SessionID = @SessionID AND Status = 0;
                END;

                SELECT
                    @QueuedTables = SUM(CASE WHEN Status = 0 THEN 1 ELSE 0 END),
                    @RunningTables = SUM(CASE WHEN Status = 1 THEN 1 ELSE 0 END)
                FROM dbo.MaintenanceTableQueue
                WHERE SessionID = @SessionID;

                SET @QueuedTables = ISNULL(@QueuedTables, 0);
                SET @RunningTables = ISNULL(@RunningTables, 0);

                IF @QueuedTables = 0 AND @RunningTables = 0
                BEGIN
                    UPDATE dbo.MaintenanceExecution
                    SET Status =
                        CASE WHEN EXISTS
                        (
                            SELECT 1 FROM dbo.MaintenanceTableTaskQueue
                            WHERE SessionID = @SessionID AND Status = 3
                        )
                        THEN 3 ELSE 2 END,
                        CompletedAt = ISNULL(CompletedAt, @Now)
                    WHERE SessionID = @SessionID AND Status IN (0, 1, 4);
                END;

                COMMIT TRANSACTION;

                IF @TableQueueID IS NULL
                BEGIN
                    IF @QueuedTables = 0 AND @RunningTables = 0
                        BREAK;
                    WAITFOR DELAY '00:00:02';
                    CONTINUE;
                END;
            END;

            /* Get the next operation for the owned table in strict phase order. */
            SET @TaskID = NULL;
            SELECT TOP (1)
                @TaskID = TableTaskID,
                @TaskType = TaskType,
                @IndexID = IndexID,
                @IndexName = IndexName,
                @StatsName = StatsName,
                @TaskMaxDOP = MaxDOP,
                @EstimatedDurationSeconds = EstimatedDurationSeconds
            FROM dbo.MaintenanceTableTaskQueue
            WHERE TableQueueID = @TableQueueID
              AND Status = 0
            ORDER BY TaskOrder, TableTaskID;

            SET @HasTask = CASE WHEN @TaskID IS NULL THEN 0 ELSE 1 END;

            IF @HasTask = 0
            BEGIN
                SELECT @TableErrorCount = COUNT(*)
                FROM dbo.MaintenanceTableTaskQueue
                WHERE TableQueueID = @TableQueueID AND Status = 3;

                SET @Now = SYSDATETIME();

                UPDATE dbo.MaintenanceTableQueue
                SET Status = CASE WHEN @TableErrorCount > 0 THEN 3 ELSE 2 END,
                    ErrorCount = @TableErrorCount,
                    CompletedAt = @Now,
                    ActualDurationSeconds =
                        CASE WHEN StartedAt IS NULL THEN 0
                             ELSE DATEDIFF(SECOND, StartedAt, @Now) END
                WHERE TableQueueID = @TableQueueID
                  AND Status = 1
                  AND WorkerID = @WorkerID;

                PRINT N'Worker ' + CONVERT(NVARCHAR(10), @WorkerNo)
                    + N' finished table ' + QUOTENAME(@SchemaName) + N'.' + QUOTENAME(@TableName);

                SET @TableQueueID = NULL;
                CONTINUE;
            END;

            /* Check window and global parallelism atomically before task start. */
            SET @Now = SYSDATETIME();
            SET @RemainingSeconds = DATEDIFF(SECOND, @Now, @StopStartingAt);

            IF @Now >= @StopStartingAt
               OR @EstimatedDurationSeconds > @RemainingSeconds
            BEGIN
                UPDATE dbo.MaintenanceTableTaskQueue
                SET Status = 4,
                    CompletedAt = @Now,
                    SkipReason = N'Операция не помещается до StopStartingAt'
                WHERE TableQueueID = @TableQueueID AND Status = 0;

                UPDATE dbo.MaintenanceTableQueue
                SET Status = 4,
                    CompletedAt = @Now,
                    SkipReason = N'Не все операции таблицы помещаются в оставшееся окно'
                WHERE TableQueueID = @TableQueueID AND Status = 1
                  AND WorkerID = @WorkerID;

                SET @TableQueueID = NULL;
                CONTINUE;
            END;

            BEGIN TRANSACTION;

            EXEC @LockResult = sys.sp_getapplock
                @Resource = @ClaimLockResource,
                @LockMode = 'Exclusive',
                @LockOwner = 'Transaction',
                @LockTimeout = 15000,
                @DbPrincipal = 'public';

            IF @LockResult < 0
                THROW 51311, N'Не удалось получить блокировку проверки параллелизма.', 1;

            /* Read the current budget while holding the same transaction-scoped
               application lock used by every worker for admission. Updating
               MaintenanceExecution.MaxParallelDopBudget therefore affects the
               next admission check without restarting workers. A budget decrease
               does not interrupt tasks that are already running. */
            SELECT @MaxParallelDopBudget = MaxParallelDopBudget
            FROM dbo.MaintenanceExecution
            WHERE SessionID = @SessionID;

            IF @MaxParallelDopBudget IS NULL OR @MaxParallelDopBudget < 1
                THROW 51316, N'Некорректен текущий MaxParallelDopBudget в MaintenanceExecution.', 1;

            SELECT
                @RunningDop = ISNULL(SUM(CONVERT(INT, MaxDOP)), 0),
                @RunningRebuilds = SUM(CASE WHEN TaskType = 'REBUILD' THEN 1 ELSE 0 END)
            FROM dbo.MaintenanceTableTaskQueue
            WHERE SessionID = @SessionID AND Status = 1;

            SET @RunningDop = ISNULL(@RunningDop, 0);
            SET @RunningRebuilds = ISNULL(@RunningRebuilds, 0);

            IF @RunningDop + @TaskMaxDOP <= @MaxParallelDopBudget
               AND (@TaskType <> 'REBUILD' OR @RunningRebuilds < @MaxConcurrentRebuild)
            BEGIN
                UPDATE dbo.MaintenanceTableTaskQueue
                SET Status = 1,
                    WorkerID = @WorkerID,
                    WorkerSPID = @@SPID,
                    StartedAt = @Now,
                    CompletedAt = NULL,
                    ActualDurationSeconds = NULL,
                    ErrorNumber = NULL,
                    ErrorMessage = NULL,
                    SkipReason = NULL
                WHERE TableTaskID = @TaskID
                  AND TableQueueID = @TableQueueID
                  AND Status = 0;
            END
            ELSE
                SET @TaskID = NULL;

            COMMIT TRANSACTION;

            IF @TaskID IS NULL
            BEGIN
                WAITFOR DELAY '00:00:02';
                CONTINUE;
            END;

            /* Recheck after the parallelism lock wait and immediately before execution. */
            SET @Now = SYSDATETIME();
            SET @RemainingSeconds = DATEDIFF(SECOND, @Now, @StopStartingAt);

            IF @Now >= @StopStartingAt
               OR @EstimatedDurationSeconds > @RemainingSeconds
            BEGIN
                UPDATE dbo.MaintenanceTableTaskQueue
                SET Status = 4,
                    CompletedAt = @Now,
                    SkipReason = N'Повторная проверка перед командой: операция не помещается до StopStartingAt'
                WHERE TableTaskID = @TaskID AND Status = 1;

                UPDATE dbo.MaintenanceTableTaskQueue
                SET Status = 4,
                    CompletedAt = @Now,
                    SkipReason = N'Оставшиеся операции таблицы не запускаются'
                WHERE TableQueueID = @TableQueueID AND Status = 0;

                UPDATE dbo.MaintenanceTableQueue
                SET Status = 4,
                    CompletedAt = @Now,
                    SkipReason = N'Операция не была запущена до StopStartingAt'
                WHERE TableQueueID = @TableQueueID AND Status = 1
                  AND WorkerID = @WorkerID;

                SET @TableQueueID = NULL;
                CONTINUE;
            END;

            SET @TaskStartedAt = SYSDATETIME();

            BEGIN TRY
                IF @TaskType IN ('REBUILD', 'REORGANIZE') AND @IndexName IS NULL
                    THROW 51312, N'Для индексной операции не заполнен IndexName.', 1;
                IF @TaskType = 'UPDATE_STATS' AND @StatsName IS NOT NULL
                    SET @Sql = N'UPDATE STATISTICS '
                        + QUOTENAME(@TargetDatabase) + N'.'
                        + QUOTENAME(@SchemaName) + N'.' + QUOTENAME(@TableName)
                        + N' ' + QUOTENAME(@StatsName)
                        + N' WITH FULLSCAN, MAXDOP = '
                        + CONVERT(NVARCHAR(10), @TaskMaxDOP) + N';';

                IF @TaskType = 'REBUILD'
                    SET @Sql = N'ALTER INDEX ' + QUOTENAME(@IndexName)
                        + N' ON ' + QUOTENAME(@TargetDatabase) + N'.'
                        + QUOTENAME(@SchemaName) + N'.' + QUOTENAME(@TableName)
                        + N' REBUILD WITH (MAXDOP = ' + CONVERT(NVARCHAR(10), @TaskMaxDOP) + N');';
                ELSE IF @TaskType = 'REORGANIZE'
                    SET @Sql = N'ALTER INDEX ' + QUOTENAME(@IndexName)
                        + N' ON ' + QUOTENAME(@TargetDatabase) + N'.'
                        + QUOTENAME(@SchemaName) + N'.' + QUOTENAME(@TableName)
                        + N' REORGANIZE;';
                ELSE IF @TaskType = 'UPDATE_STATS' AND @StatsName IS NOT NULL
                    SET @Sql = N'UPDATE STATISTICS '
                        + QUOTENAME(@TargetDatabase) + N'.'
                        + QUOTENAME(@SchemaName) + N'.' + QUOTENAME(@TableName)
                        + N' ' + QUOTENAME(@StatsName)
                        + N' WITH FULLSCAN, MAXDOP = '
                        + CONVERT(NVARCHAR(10), @TaskMaxDOP) + N';';
                ELSE IF @TaskType = 'UPDATE_STATS' AND @StatsName IS NULL
                    SET @Sql = N'UPDATE STATISTICS '
                        + QUOTENAME(@TargetDatabase) + N'.'
                        + QUOTENAME(@SchemaName) + N'.' + QUOTENAME(@TableName)
                        + N' WITH FULLSCAN, COLUMNS, MAXDOP = '
                        + CONVERT(NVARCHAR(10), @TaskMaxDOP) + N';';
                ELSE
                    THROW 51314, N'Неизвестный TaskType.', 1;

                EXEC sys.sp_executesql @Sql;

                SET @TaskCompletedAt = SYSDATETIME();
                SET @ActualDurationSeconds =
                    CASE WHEN DATEDIFF(SECOND, @TaskStartedAt, @TaskCompletedAt) < 0
                         THEN 0 ELSE DATEDIFF(SECOND, @TaskStartedAt, @TaskCompletedAt) END;

                UPDATE dbo.MaintenanceTableTaskQueue
                SET Status = 2,
                    CompletedAt = @TaskCompletedAt,
                    ActualDurationSeconds = @ActualDurationSeconds,
                    ErrorNumber = NULL,
                    ErrorMessage = NULL
                WHERE TableTaskID = @TaskID AND Status = 1;

                /* Successful REBUILD refreshes that index's statistics.
                   If REBUILD fails, the queued UPDATE_STATS task remains eligible. */
                IF @TaskType = 'REBUILD' AND @IndexID IS NOT NULL
                BEGIN
                    UPDATE dbo.MaintenanceTableTaskQueue
                    SET Status = 4,
                        CompletedAt = @TaskCompletedAt,
                        SkipReason = N'Индексная статистика обновлена успешным REBUILD'
                    WHERE TableQueueID = @TableQueueID
                      AND ObjectID = @ObjectID
                      AND IndexID = @IndexID
                      AND TaskType = 'UPDATE_STATS'
                      AND Status = 0;
                END;

                PRINT N'Worker ' + CONVERT(NVARCHAR(10), @WorkerNo)
                    + N' completed ' + @TaskType
                    + N' on ' + QUOTENAME(@SchemaName) + N'.' + QUOTENAME(@TableName)
                    + N', seconds=' + CONVERT(NVARCHAR(20), @ActualDurationSeconds);
            END TRY
            BEGIN CATCH
                SET @TaskCompletedAt = SYSDATETIME();
                SET @ErrorNumber = ERROR_NUMBER();
                SET @ErrorMessage = ERROR_MESSAGE();
                SET @ActualDurationSeconds =
                    CASE WHEN DATEDIFF(SECOND, @TaskStartedAt, @TaskCompletedAt) < 0
                         THEN 0 ELSE DATEDIFF(SECOND, @TaskStartedAt, @TaskCompletedAt) END;

                UPDATE dbo.MaintenanceTableTaskQueue
                SET Status = 3,
                    CompletedAt = @TaskCompletedAt,
                    ActualDurationSeconds = @ActualDurationSeconds,
                    ErrorNumber = @ErrorNumber,
                    ErrorMessage = @ErrorMessage
                WHERE TableTaskID = @TaskID AND Status = 1;

                UPDATE dbo.MaintenanceTableQueue
                SET ErrorCount = ErrorCount + 1,
                    ErrorMessage = LEFT(ISNULL(ErrorMessage + N'; ', N'')
                        + N'Task ' + CONVERT(NVARCHAR(20), @TaskID)
                        + N': ' + @ErrorMessage, 4000)
                WHERE TableQueueID = @TableQueueID AND Status = 1;

                PRINT N'Worker ' + CONVERT(NVARCHAR(10), @WorkerNo)
                    + N' failed ' + @TaskType
                    + N' on ' + QUOTENAME(@SchemaName) + N'.' + QUOTENAME(@TableName)
                    + N', error=' + CONVERT(NVARCHAR(20), @ErrorNumber)
                    + N': ' + @ErrorMessage;
            END CATCH;
        END;

        EXEC sys.sp_releaseapplock
            @Resource = @WorkerLockResource,
            @LockOwner = 'Session',
            @DbPrincipal = 'public';

        PRINT N'Stage 2 V2 worker finished: ' + @WorkerID;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;

        SET @ErrorNumber = ERROR_NUMBER();
        SET @ErrorMessage = ERROR_MESSAGE();

        EXEC sys.sp_releaseapplock
            @Resource = @WorkerLockResource,
            @LockOwner = 'Session',
            @DbPrincipal = 'public';

        RAISERROR(N'Maintenance worker V2 %s failed (%d): %s',
                  16, 1, @WorkerID, @ErrorNumber, @ErrorMessage);
        RETURN;
    END CATCH;
END;
GO

PRINT N'dbo.usp_MaintenanceWorkerV2 created.';
GO
