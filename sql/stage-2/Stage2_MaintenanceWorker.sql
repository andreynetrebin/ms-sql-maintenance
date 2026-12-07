/*
    ЭТАП 2. ИСПОЛНИТЕЛЬ ОБСЛУЖИВАНИЯ (WORKER)
    SQL Server 2014 / Standard Edition
    Служебная БД: ForReglament_UT

    Установка:
      Выполнить этот скрипт один раз в ForReglament_UT.

    Запуск:
      Открыть WorkersCount отдельных подключений к SQL Server.
      В каждом подключении выполнить:
        USE [ForReglament_UT];
        EXEC dbo.usp_MaintenanceWorker
             @SessionID = 'GUID-сессии Stage 1',
             @WorkerNo = 1; -- в остальных подключениях 2..WorkersCount

    Особенности:
      - один вызов процедуры = один независимый worker;
      - дублирующий запуск одного WorkerNo для одной сессии блокируется;
      - число worker-процессов должно соответствовать WorkersCount;
      - не более MaxConcurrentRebuild одновременных REBUILD;
      - каждый REBUILD выполняется с MAXDOP = 1;
      - перед каждым заданием проверяется StopStartingAt;
      - задание не стартует, если его оценка не помещается до StopStartingAt;
      - после StopStartingAt новые задания не выдаются;
      - выполняющиеся команды не прерываются;
      - ошибки сохраняются в MaintenanceTaskQueue;
      - повторного выполнения завершённых/ошибочных заданий нет.

    ВАЖНО:
      Сначала сформируйте очередь через Stage2_BuildTaskQueue.sql.
      Перед запуском заполните скорости в MaintenanceExecutionConfig.
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

USE [ForReglament_UT];
GO

IF OBJECT_ID(N'dbo.usp_MaintenanceWorker', N'P') IS NOT NULL
    DROP PROCEDURE dbo.usp_MaintenanceWorker;
GO

CREATE PROCEDURE dbo.usp_MaintenanceWorker
    @SessionID UNIQUEIDENTIFIER,
    @WorkerNo INT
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
        @Now DATETIME2(0),
        @RemainingSeconds INT,
        @RunningRebuilds INT,
        @RunningTasks INT,
        @QueuedTasks INT,
        @TaskID BIGINT,
        @TaskType VARCHAR(20),
        @SchemaName SYSNAME,
        @TableName SYSNAME,
        @IndexName SYSNAME,
        @StatsName SYSNAME,
        @EstimatedDurationSeconds INT,
        @StartedAt DATETIME2(0),
        @CompletedAt DATETIME2(0),
        @ActualDurationSeconds INT,
        @Sql NVARCHAR(MAX),
        @WorkerID NVARCHAR(128),
        @LockResult INT,
        @ClaimLockResource NVARCHAR(255),
        @WorkerLockResource NVARCHAR(255),
        @ErrorNumber INT,
        @ErrorMessage NVARCHAR(4000),
        @HasClaim BIT;

    DECLARE @Claimed TABLE
        (
            TaskID BIGINT,
            TaskType VARCHAR(20),
            SchemaName SYSNAME,
            TableName SYSNAME,
            IndexName SYSNAME NULL,
            StatsName SYSNAME NULL,
            EstimatedDurationSeconds INT
        );

    IF @SessionID IS NULL
        THROW 51101, N'Не указан @SessionID.', 1;

    IF @WorkerNo IS NULL OR @WorkerNo < 1
        THROW 51102, N'@WorkerNo должен быть положительным числом.', 1;

    SET @WorkerID = CONVERT(NVARCHAR(36), @SessionID)
                    + N':W' + CONVERT(NVARCHAR(10), @WorkerNo);
    SET @ClaimLockResource = N'MaintenanceClaim:' + CONVERT(NVARCHAR(36), @SessionID);
    SET @WorkerLockResource = N'MaintenanceWorker:' + CONVERT(NVARCHAR(36), @SessionID)
                              + N':' + CONVERT(NVARCHAR(10), @WorkerNo);

    SELECT
        @TargetDatabase = TargetDatabase,
        @ExecutionStatus = Status,
        @WorkersCount = WorkersCount,
        @MaxConcurrentRebuild = MaxConcurrentRebuild,
        @WindowStartAt = WindowStartAt,
        @StopStartingAt = StopStartingAt
    FROM dbo.MaintenanceExecution
    WHERE SessionID = @SessionID;

    IF @TargetDatabase IS NULL
        THROW 51103, N'Исполнение для указанного SessionID не найдено. Сначала сформируйте очередь.', 1;

    IF @ExecutionStatus IN (2, 3)
        THROW 51109, N'Исполнение уже завершено. Повторный запуск worker запрещён.', 1;

    IF @WorkersCount IS NULL OR @WorkersCount < 1
        THROW 51110, N'Некорректное WorkersCount в MaintenanceExecution.', 1;

    IF @MaxConcurrentRebuild IS NULL OR @MaxConcurrentRebuild < 1
        THROW 51111, N'Некорректное MaxConcurrentRebuild в MaintenanceExecution.', 1;

    IF @WindowStartAt IS NULL OR @StopStartingAt IS NULL
        THROW 51112, N'Не заданы границы окна обслуживания в MaintenanceExecution.', 1;

    IF @StopStartingAt <= @WindowStartAt
        THROW 51113, N'StopStartingAt должен быть позже WindowStartAt.', 1;

    IF @WorkerNo > @WorkersCount
        THROW 51104, N'Номер worker превышает WorkersCount в MaintenanceExecution.', 1;

    IF DB_ID(@TargetDatabase) IS NULL
        THROW 51105, N'Целевая база данных недоступна.', 1;

    EXEC @LockResult = sys.sp_getapplock
        @Resource = @WorkerLockResource,
        @LockMode = 'Exclusive',
        @LockOwner = 'Session',
        @LockTimeout = 0,
        @DbPrincipal = 'public';

    IF @LockResult < 0
        THROW 51106, N'Worker с таким номером уже запущен для этой сессии.', 1;

    PRINT N'Worker started: ' + @WorkerID;

    BEGIN TRY
        WHILE 1 = 1
        BEGIN
            SET @HasClaim = 0;
            SET @TaskID = NULL;
            SET @Now = SYSDATETIME();

            DELETE FROM @Claimed;

            BEGIN TRANSACTION;

            EXEC @LockResult = sys.sp_getapplock
                @Resource = @ClaimLockResource,
                @LockMode = 'Exclusive',
                @LockOwner = 'Transaction',
                @LockTimeout = 15000,
                @DbPrincipal = 'public';

            IF @LockResult < 0
                THROW 51107, N'Не удалось получить блокировку очереди заданий.', 1;

            SELECT
                @ExecutionStatus = Status,
                @WindowStartAt = WindowStartAt,
                @StopStartingAt = StopStartingAt,
                @MaxConcurrentRebuild = MaxConcurrentRebuild
            FROM dbo.MaintenanceExecution WITH (UPDLOCK, HOLDLOCK)
            WHERE SessionID = @SessionID;

            SET @Now = SYSDATETIME();

            /* Worker может быть запущен заранее: ждём фактического начала окна. */
            IF @Now < @WindowStartAt AND @ExecutionStatus <> 4
            BEGIN
                COMMIT TRANSACTION;
                WAITFOR DELAY '00:00:02';
                CONTINUE;
            END;

            /* Окно закрыто: больше не выдаём задания, текущие продолжаются. */
            IF @Now >= @StopStartingAt OR @ExecutionStatus = 4
            BEGIN
                UPDATE dbo.MaintenanceTaskQueue
                SET
                    Status = 4,
                    CompletedAt = @Now,
                    SkipReason = N'Резервное время: новые задания больше не запускаются'
                WHERE SessionID = @SessionID
                  AND Status = 0;

                UPDATE dbo.MaintenanceExecution
                SET Status = 4
                WHERE SessionID = @SessionID
                  AND Status IN (0, 1);

                SELECT @RunningTasks = COUNT(*)
                FROM dbo.MaintenanceTaskQueue
                WHERE SessionID = @SessionID
                  AND Status = 1;

                IF @RunningTasks = 0
                BEGIN
                    UPDATE dbo.MaintenanceExecution
                    SET CompletedAt = ISNULL(CompletedAt, @Now)
                    WHERE SessionID = @SessionID
                      AND Status = 4;
                END;

                COMMIT TRANSACTION;

                IF @RunningTasks = 0
                    BREAK;

                WAITFOR DELAY '00:00:02';
                CONTINUE;
            END;

            SET @RemainingSeconds = DATEDIFF(SECOND, @Now, @StopStartingAt);

            /* Задания, оценка которых уже не помещается в доступное время. */
            UPDATE dbo.MaintenanceTaskQueue
            SET
                Status = 4,
                CompletedAt = @Now,
                SkipReason = N'Оценка длительности превышает оставшееся время до StopStartingAt'
            WHERE SessionID = @SessionID
              AND Status = 0
              AND EstimatedDurationSeconds > @RemainingSeconds;

            SELECT @RunningRebuilds = COUNT(*)
            FROM dbo.MaintenanceTaskQueue
            WHERE SessionID = @SessionID
              AND Status = 1
              AND TaskType = 'REBUILD';

            /*
              Claim выполняется под общей короткой applock-блокировкой.
              Это исключает гонку при подсчёте одновременных REBUILD.
            */
            ;WITH NextTask AS
            (
                SELECT TOP (1) *
                FROM dbo.MaintenanceTaskQueue WITH (READPAST, UPDLOCK, ROWLOCK)
                WHERE SessionID = @SessionID
                  AND Status = 0
                  AND EstimatedDurationSeconds <= @RemainingSeconds
                  AND
                  (
                      TaskType <> 'REBUILD'
                      OR @RunningRebuilds < @MaxConcurrentRebuild
                  )
                ORDER BY
                    CASE TaskType
                        WHEN 'REBUILD' THEN 0
                        WHEN 'REORGANIZE' THEN 1
                        ELSE 2
                    END,
                    EstimatedDurationSeconds DESC,
                    TaskID
            )
            UPDATE NextTask
            SET
                Status = 1,
                WorkerID = @WorkerID,
                WorkerSPID = @@SPID,
                StartedAt = @Now,
                CompletedAt = NULL,
                ActualDurationSeconds = NULL,
                ErrorNumber = NULL,
                ErrorMessage = NULL,
                SkipReason = NULL
            OUTPUT
                inserted.TaskID,
                inserted.TaskType,
                inserted.SchemaName,
                inserted.TableName,
                inserted.IndexName,
                inserted.StatsName,
                inserted.EstimatedDurationSeconds
            INTO @Claimed;

            IF EXISTS (SELECT 1 FROM @Claimed)
            BEGIN
                SELECT TOP (1)
                    @TaskID = TaskID,
                    @TaskType = TaskType,
                    @SchemaName = SchemaName,
                    @TableName = TableName,
                    @IndexName = IndexName,
                    @StatsName = StatsName,
                    @EstimatedDurationSeconds = EstimatedDurationSeconds
                FROM @Claimed;

                SET @HasClaim = 1;

                UPDATE dbo.MaintenanceExecution
                SET
                    Status = 1,
                    StartedAt = ISNULL(StartedAt, @Now)
                WHERE SessionID = @SessionID
                  AND Status = 0;
            END
            ELSE
            BEGIN
                SELECT
                    @QueuedTasks = SUM(CASE WHEN Status = 0 THEN 1 ELSE 0 END),
                    @RunningTasks = SUM(CASE WHEN Status = 1 THEN 1 ELSE 0 END)
                FROM dbo.MaintenanceTaskQueue
                WHERE SessionID = @SessionID;

                SET @QueuedTasks = ISNULL(@QueuedTasks, 0);
                SET @RunningTasks = ISNULL(@RunningTasks, 0);

                IF @QueuedTasks = 0 AND @RunningTasks = 0
                BEGIN
                    UPDATE dbo.MaintenanceExecution
                    SET
                        Status =
                            CASE WHEN EXISTS
                            (
                                SELECT 1
                                FROM dbo.MaintenanceTaskQueue
                                WHERE SessionID = @SessionID
                                  AND Status = 3
                            )
                            THEN 3 ELSE 2 END,
                        CompletedAt = ISNULL(CompletedAt, @Now)
                    WHERE SessionID = @SessionID
                      AND Status IN (0, 1);
                END;
            END;

            COMMIT TRANSACTION;

            IF @HasClaim = 0
            BEGIN
                IF @QueuedTasks = 0 AND @RunningTasks = 0
                    BREAK;

                /* Другие workers могут выполнять REBUILD или остальные задания. */
                WAITFOR DELAY '00:00:02';
                CONTINUE;
            END;

            /*
              Повторная проверка непосредственно перед командой:
              время могло пройти между claim и фактическим запуском.
            */
            SET @Now = SYSDATETIME();
            SET @RemainingSeconds = DATEDIFF(SECOND, @Now, @StopStartingAt);

            IF @Now >= @StopStartingAt
               OR @EstimatedDurationSeconds > @RemainingSeconds
            BEGIN
                UPDATE dbo.MaintenanceTaskQueue
                SET
                    Status = 4,
                    CompletedAt = @Now,
                    SkipReason = N'Повторная проверка перед запуском: задание не помещается до StopStartingAt'
                WHERE TaskID = @TaskID
                  AND SessionID = @SessionID
                  AND Status = 1;

                CONTINUE;
            END;

            SET @StartedAt = SYSDATETIME();

            BEGIN TRY
                IF @SchemaName IS NULL OR @TableName IS NULL
                    THROW 51114, N'В задании не заполнены SchemaName или TableName.', 1;

                IF @TaskType = 'REBUILD'
                BEGIN
                    IF @IndexName IS NULL
                        THROW 51115, N'Для задания REBUILD не заполнен IndexName.', 1;

                    SET @Sql =
                        N'ALTER INDEX ' + QUOTENAME(@IndexName)
                        + N' ON ' + QUOTENAME(@TargetDatabase) + N'.'
                        + QUOTENAME(@SchemaName) + N'.' + QUOTENAME(@TableName)
                        + N' REBUILD WITH (MAXDOP = 1);';
                END
                ELSE IF @TaskType = 'REORGANIZE'
                BEGIN
                    IF @IndexName IS NULL
                        THROW 51116, N'Для задания REORGANIZE не заполнен IndexName.', 1;

                    SET @Sql =
                        N'ALTER INDEX ' + QUOTENAME(@IndexName)
                        + N' ON ' + QUOTENAME(@TargetDatabase) + N'.'
                        + QUOTENAME(@SchemaName) + N'.' + QUOTENAME(@TableName)
                        + N' REORGANIZE;';
                END
                ELSE IF @TaskType = 'UPDATE_STATS'
                BEGIN
                    IF @StatsName IS NULL
                        THROW 51117, N'Для задания UPDATE_STATS не заполнен StatsName.', 1;

                    SET @Sql =
                        N'UPDATE STATISTICS '
                        + QUOTENAME(@TargetDatabase) + N'.'
                        + QUOTENAME(@SchemaName) + N'.' + QUOTENAME(@TableName)
                        + N' ' + QUOTENAME(@StatsName)
                        + N' WITH FULLSCAN;';
                END
                ELSE
                    THROW 51108, N'Неизвестный тип задания в очереди.', 1;

                EXEC sys.sp_executesql @Sql;

                SET @CompletedAt = SYSDATETIME();
                SET @ActualDurationSeconds =
                    CASE
                        WHEN DATEDIFF(SECOND, @StartedAt, @CompletedAt) < 0 THEN 0
                        ELSE DATEDIFF(SECOND, @StartedAt, @CompletedAt)
                    END;

                UPDATE dbo.MaintenanceTaskQueue
                SET
                    Status = 2,
                    CompletedAt = @CompletedAt,
                    ActualDurationSeconds = @ActualDurationSeconds,
                    ErrorNumber = NULL,
                    ErrorMessage = NULL
                WHERE TaskID = @TaskID
                  AND SessionID = @SessionID
                  AND Status = 1;

                PRINT N'Worker ' + CONVERT(NVARCHAR(10), @WorkerNo)
                    + N' completed TaskID=' + CONVERT(NVARCHAR(20), @TaskID)
                    + N', type=' + @TaskType
                    + N', seconds=' + CONVERT(NVARCHAR(20), @ActualDurationSeconds);
            END TRY
            BEGIN CATCH
                SET @CompletedAt = SYSDATETIME();
                SET @ErrorNumber = ERROR_NUMBER();
                SET @ErrorMessage = ERROR_MESSAGE();
                SET @ActualDurationSeconds =
                    CASE
                        WHEN DATEDIFF(SECOND, @StartedAt, @CompletedAt) < 0 THEN 0
                        ELSE DATEDIFF(SECOND, @StartedAt, @CompletedAt)
                    END;

                UPDATE dbo.MaintenanceTaskQueue
                SET
                    Status = 3,
                    CompletedAt = @CompletedAt,
                    ActualDurationSeconds = @ActualDurationSeconds,
                    ErrorNumber = @ErrorNumber,
                    ErrorMessage = @ErrorMessage
                WHERE TaskID = @TaskID
                  AND SessionID = @SessionID
                  AND Status = 1;

                PRINT N'Worker ' + CONVERT(NVARCHAR(10), @WorkerNo)
                    + N' failed TaskID=' + CONVERT(NVARCHAR(20), @TaskID)
                    + N', error=' + CONVERT(NVARCHAR(20), @ErrorNumber)
                    + N': ' + @ErrorMessage;
            END CATCH;
        END;

        EXEC sys.sp_releaseapplock
            @Resource = @WorkerLockResource,
            @LockOwner = 'Session',
            @DbPrincipal = 'public';

        PRINT N'Worker finished: ' + @WorkerID;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0
            ROLLBACK TRANSACTION;

        SET @ErrorNumber = ERROR_NUMBER();
        SET @ErrorMessage = ERROR_MESSAGE();

        EXEC sys.sp_releaseapplock
            @Resource = @WorkerLockResource,
            @LockOwner = 'Session',
            @DbPrincipal = 'public';

        RAISERROR(N'Maintenance worker %s failed (%d): %s',
                  16, 1, @WorkerID, @ErrorNumber, @ErrorMessage);
        RETURN;
    END CATCH;
END;
GO

PRINT N'Процедура dbo.usp_MaintenanceWorker создана.';
GO
