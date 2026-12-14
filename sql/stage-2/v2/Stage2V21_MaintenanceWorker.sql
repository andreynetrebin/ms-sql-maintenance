/*
    STAGE 2 V2.1 — TASK-PARALLEL WORKER
    SQL Server 2014 / Standard Edition
    Service database: ForReglament_UT

    Workers claim independent tasks, not whole tables.
    REBUILD and REORGANIZE remain serial within one table.
    UPDATE_STATS tasks within one table may run concurrently after earlier
    phases are terminal. A single global MAXDOP budget and rebuild limit apply.
    Grouped column statistics are identified by StatsID/IndexID/StatsName = NULL.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO
USE [ForReglament_UT];
GO

IF OBJECT_ID(N'dbo.usp_MaintenanceWorkerV21', N'P') IS NOT NULL
    DROP PROCEDURE dbo.usp_MaintenanceWorkerV21;
GO

CREATE PROCEDURE dbo.usp_MaintenanceWorkerV21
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
        @MaxParallelDopBudget INT,
        @Now DATETIME2(0),
        @RemainingSeconds INT,
        @WorkerID NVARCHAR(128),
        @WorkerLockResource NVARCHAR(255),
        @ClaimLockResource NVARCHAR(255),
        @LockResult INT,
        @TableQueueID BIGINT,
        @TaskID BIGINT,
        @ObjectID INT,
        @SchemaName SYSNAME,
        @TableName SYSNAME,
        @TaskType VARCHAR(20),
        @IndexID INT,
        @StatsID INT,
        @IndexName SYSNAME,
        @StatsName SYSNAME,
        @IsForced BIT,
        @TaskMaxDOP INT,
        @EstimatedDurationSeconds INT,
        @RunningDop INT,
        @RunningRebuilds INT,
        @QueuedTasks INT,
        @RunningTasks INT,
        @Sql NVARCHAR(MAX),
        @TaskStartedAt DATETIME2(0),
        @TaskCompletedAt DATETIME2(0),
        @ActualDurationSeconds INT,
        @ErrorNumber INT,
        @ErrorMessage NVARCHAR(4000),
        @TableErrorCount INT,
        @TableSkippedCount INT,
        @ParallelStatsSameTable BIT = 0;

    /* TF 7471 is required by SQL Server 2014 to update different statistics
       on the same table concurrently. Without it, safely serialize stats
       tasks per table while still allowing different tables to run in parallel. */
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

    IF @SessionID IS NULL OR @WorkerNo IS NULL OR @WorkerNo < 1
        THROW 51501, N'Укажите корректные @SessionID и @WorkerNo.', 1;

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
        THROW 51502, N'Исполнение не найдено. Сначала сформируйте очередь V2.', 1;
    IF @ExecutionStatus IN (2, 3)
        THROW 51503, N'Исполнение уже завершено. Повторный запуск запрещён.', 1;
    IF @WorkerNo > @WorkersCount
        THROW 51504, N'WorkerNo превышает WorkersCount.', 1;
    IF DB_ID(@TargetDatabase) IS NULL
        THROW 51505, N'Целевая база данных недоступна.', 1;
    IF @MaxParallelDopBudget IS NULL OR @MaxParallelDopBudget < 8
        THROW 51506, N'MaxParallelDopBudget должен быть не меньше 8 для используемых уровней MAXDOP.', 1;

    SET @WorkerID = CONVERT(NVARCHAR(36), @SessionID)
                    + N':V21W' + CONVERT(NVARCHAR(10), @WorkerNo);
    /* Reuse V2 lock resources so accidental mixed-version workers cannot
       oversubscribe the global MAXDOP budget or reuse the same worker slot. */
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
        THROW 51507, N'Worker с таким номером уже запущен для этой сессии.', 1;

    IF EXISTS
    (
        SELECT 1
        FROM dbo.MaintenanceTableTaskQueue
        WHERE SessionID = @SessionID
          AND WorkerID = @WorkerID
          AND Status = 1
    )
    BEGIN
        EXEC sys.sp_releaseapplock
            @Resource = @WorkerLockResource,
            @LockOwner = 'Session',
            @DbPrincipal = 'public';
        THROW 51508, N'У этого worker уже есть незавершённая задача. Сначала выполните ручное восстановление V2.1.', 1;
    END;

    IF EXISTS
    (
        SELECT 1
        FROM dbo.MaintenanceTableQueue
        WHERE SessionID = @SessionID
          AND Status = 1
          AND WorkerID IS NOT NULL
    )
    BEGIN
        EXEC sys.sp_releaseapplock
            @Resource = @WorkerLockResource,
            @LockOwner = 'Session',
            @DbPrincipal = 'public';
        THROW 51513, N'Обнаружен владелец таблицы от старого V2 Worker. Не смешивайте V2 и V2.1 в одном исполнении.', 1;
    END;

    PRINT N'Stage 2 V2.1 worker started: ' + @WorkerID;

    IF @ParallelStatsSameTable = 1
        PRINT N'TF 7471 is enabled globally: parallel UPDATE_STATS within one table is allowed.';
    ELSE
        PRINT N'TF 7471 is not enabled globally: UPDATE_STATS within one table will be serialized.';

    BEGIN TRY
        WHILE 1 = 1
        BEGIN
            SET @TaskID = NULL;
            SET @Now = SYSDATETIME();

            IF @Now < @WindowStartAt
            BEGIN
                WAITFOR DELAY '00:00:02';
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
                THROW 51509, N'Не удалось получить глобальную блокировку допуска задач V2.1.', 1;

            SELECT
                @ExecutionStatus = Status,
                @StopStartingAt = StopStartingAt,
                @MaxParallelDopBudget = MaxParallelDopBudget
            FROM dbo.MaintenanceExecution WITH (UPDLOCK, HOLDLOCK)
            WHERE SessionID = @SessionID;

            IF @MaxParallelDopBudget IS NULL OR @MaxParallelDopBudget < 8
                THROW 51514, N'MaxParallelDopBudget стал меньше 8; допуск новых задач остановлен.', 1;

            SET @Now = SYSDATETIME();

            /* Close admission at the reserve boundary. Running commands finish naturally. */
            IF @Now >= @StopStartingAt OR @ExecutionStatus = 4
            BEGIN
                UPDATE dbo.MaintenanceTableTaskQueue
                SET Status = 4,
                    CompletedAt = @Now,
                    SkipReason = N'Резервное время: новые операции больше не запускаются'
                WHERE SessionID = @SessionID AND Status = 0;

                UPDATE tq
                SET Status = 4,
                    CompletedAt = @Now,
                    SkipReason = N'Нет незавершённых команд; окно допуска закрыто'
                FROM dbo.MaintenanceTableQueue AS tq
                WHERE tq.SessionID = @SessionID
                  AND tq.Status = 0
                  AND NOT EXISTS
                  (
                      SELECT 1
                      FROM dbo.MaintenanceTableTaskQueue AS t
                      WHERE t.TableQueueID = tq.TableQueueID
                        AND t.Status = 1
                  );

                /*
                   The standard worker closes only its own task admission.
                   The unified watchdog owns the execution-level Status=4
                   transition and closes both standard and special queues
                   atomically. Do not set MaintenanceExecution.Status here.
                */
            END
            ELSE IF @ExecutionStatus IN (2, 3)
            BEGIN
                COMMIT TRANSACTION;
                BREAK;
            END
            ELSE
            BEGIN
                SET @RemainingSeconds = DATEDIFF(SECOND, @Now, @StopStartingAt);

                /* Read global resource consumption while holding the admission lock. */
                SELECT
                    @RunningDop = ISNULL(SUM(CONVERT(INT, MaxDOP)), 0),
                    @RunningRebuilds = ISNULL(SUM(CASE WHEN TaskType = 'REBUILD' THEN 1 ELSE 0 END), 0)
                FROM dbo.MaintenanceTableTaskQueue
                WHERE SessionID = @SessionID AND Status = 1;

                /* Task-level admission:
                   - REBUILD/REORGANIZE: exclusive within their table.
                   - UPDATE_STATS: parallel with other UPDATE_STATS in the same table,
                     but only after all REBUILD/REORGANIZE tasks for that table are terminal.
                   - Earlier task phases must have no queued or running tasks. */
                SELECT TOP (1)
                    @TaskID = t.TableTaskID,
                    @TableQueueID = t.TableQueueID,
                    @ObjectID = t.ObjectID,
                    @SchemaName = t.SchemaName,
                    @TableName = t.TableName,
                    @TaskType = t.TaskType,
                    @IndexID = t.IndexID,
                    @StatsID = t.StatsID,
                    @IndexName = t.IndexName,
                    @StatsName = t.StatsName,
                    @IsForced = t.IsForced,
                    @TaskMaxDOP = t.MaxDOP,
                    @EstimatedDurationSeconds = t.EstimatedDurationSeconds
                FROM dbo.MaintenanceTableTaskQueue AS t WITH (UPDLOCK, ROWLOCK)
                INNER JOIN dbo.MaintenanceTableQueue AS q
                    ON q.TableQueueID = t.TableQueueID
                WHERE t.SessionID = @SessionID
                  AND t.Status = 0
                  AND q.Status IN (0, 1)
                  AND q.WorkerID IS NULL
                  AND (t.TaskType <> 'UPDATE_STATS' OR NOT EXISTS
                  (
                      SELECT 1
                      FROM dbo.MaintenanceSpecialReorganizeQueue AS sq
                      WHERE sq.SessionID = t.SessionID
                        AND sq.SchemaName = t.SchemaName
                        AND sq.TableName = t.TableName
                        AND sq.Status IN (0, 1)
                  ))
                  AND @RunningDop + CONVERT(INT, t.MaxDOP) <= @MaxParallelDopBudget
                  AND (t.TaskType <> 'REBUILD' OR @RunningRebuilds < @MaxConcurrentRebuild)
                  AND
                  (
                      (
                          t.TaskOrder IN (1, 2)
                          AND NOT EXISTS
                          (
                              SELECT 1
                              FROM dbo.MaintenanceTableTaskQueue AS same_table
                              WHERE same_table.TableQueueID = t.TableQueueID
                                AND same_table.Status = 1
                          )
                          AND NOT EXISTS
                          (
                              SELECT 1
                              FROM dbo.MaintenanceTableTaskQueue AS earlier
                              WHERE earlier.TableQueueID = t.TableQueueID
                                AND earlier.TaskOrder < t.TaskOrder
                                AND earlier.Status IN (0, 1)
                          )
                      )
                      OR
                      (
                          t.TaskOrder = 3
                          AND NOT EXISTS
                          (
                              SELECT 1
                              FROM dbo.MaintenanceTableTaskQueue AS earlier
                              WHERE earlier.TableQueueID = t.TableQueueID
                                AND earlier.TaskOrder < 3
                                AND earlier.Status IN (0, 1)
                          )
                          AND
                          (
                              @ParallelStatsSameTable = 1
                              OR NOT EXISTS
                              (
                                  SELECT 1
                                  FROM dbo.MaintenanceTableTaskQueue AS active_stats
                                  WHERE active_stats.TableQueueID = t.TableQueueID
                                    AND active_stats.TaskOrder = 3
                                    AND active_stats.Status = 1
                              )
                          )
                      )
                  )
                ORDER BY
                    q.EstimatedDurationSeconds DESC,
                    t.TaskOrder,
                    t.EstimatedDurationSeconds DESC,
                    t.TableTaskID;

                IF @TaskID IS NOT NULL
                   AND @EstimatedDurationSeconds > @RemainingSeconds
                BEGIN
                    UPDATE dbo.MaintenanceTableTaskQueue
                    SET Status = 4,
                        CompletedAt = @Now,
                        SkipReason = N'Оценка отдельной операции не помещается до StopStartingAt'
                    WHERE TableTaskID = @TaskID AND Status = 0;

                    SET @TaskID = NULL;
                END
                ELSE IF @TaskID IS NOT NULL
                     AND @RunningDop + @TaskMaxDOP <= @MaxParallelDopBudget
                     AND (@TaskType <> 'REBUILD' OR @RunningRebuilds < @MaxConcurrentRebuild)
                BEGIN
                    UPDATE dbo.MaintenanceTableTaskQueue
                    SET Status = 1,
                        WorkerID = @WorkerID,
                        WorkerSPID = @@SPID,
                        WorkerLoginTime = (SELECT login_time FROM sys.dm_exec_sessions WHERE session_id = @@SPID),
                        StartedAt = @Now,
                        CompletedAt = NULL,
                        ActualDurationSeconds = NULL,
                        ErrorNumber = NULL,
                        ErrorMessage = NULL,
                        SkipReason = NULL
                    WHERE TableTaskID = @TaskID AND Status = 0;

                    IF @@ROWCOUNT <> 1
                        SET @TaskID = NULL;
                    ELSE
                    BEGIN
                        IF NOT EXISTS
                        (
                            SELECT 1
                            FROM dbo.MaintenanceTableTaskQueue
                            WHERE TableTaskID = @TaskID
                              AND WorkerSPID = @@SPID
                              AND WorkerLoginTime IS NOT NULL
                        )
                            THROW 51515, N'Не удалось записать login_time SQL-сессии worker; запуск задачи отменён.', 1;

                        UPDATE dbo.MaintenanceTableQueue
                        SET Status = 1,
                            StartedAt = ISNULL(StartedAt, @Now),
                            WorkerID = NULL,
                            WorkerSPID = NULL,
                            CompletedAt = NULL
                        WHERE TableQueueID = @TableQueueID
                          AND Status IN (0, 1);

                        UPDATE dbo.MaintenanceExecution
                        SET Status = 1,
                            StartedAt = ISNULL(StartedAt, @Now)
                        WHERE SessionID = @SessionID AND Status = 0;
                    END;
                END
                ELSE
                    SET @TaskID = NULL;
            END;

            /* Close tables whose tasks have all reached terminal states. */
            UPDATE q
            SET Status =
                    CASE
                        WHEN EXISTS
                        (
                            SELECT 1 FROM dbo.MaintenanceTableTaskQueue AS x
                            WHERE x.TableQueueID = q.TableQueueID AND x.Status = 3
                        ) THEN 3
                        WHEN EXISTS
                        (
                            SELECT 1 FROM dbo.MaintenanceTableTaskQueue AS x
                            WHERE x.TableQueueID = q.TableQueueID AND x.Status = 4
                        ) THEN 4
                        ELSE 2
                    END,
                CompletedAt = @Now,
                ActualDurationSeconds =
                    CASE WHEN q.StartedAt IS NULL THEN 0
                         ELSE DATEDIFF(SECOND, q.StartedAt, @Now) END,
                ErrorCount =
                    (SELECT COUNT(*) FROM dbo.MaintenanceTableTaskQueue AS x
                     WHERE x.TableQueueID = q.TableQueueID AND x.Status = 3)
            FROM dbo.MaintenanceTableQueue AS q
            WHERE q.SessionID = @SessionID
              AND q.Status = 1
              AND NOT EXISTS
              (
                  SELECT 1
                  FROM dbo.MaintenanceTableTaskQueue AS x
                  WHERE x.TableQueueID = q.TableQueueID
                    AND x.Status IN (0, 1)
              );

            SELECT
                @QueuedTasks = ISNULL(SUM(CASE WHEN Status = 0 THEN 1 ELSE 0 END), 0),
                @RunningTasks = ISNULL(SUM(CASE WHEN Status = 1 THEN 1 ELSE 0 END), 0)
            FROM dbo.MaintenanceTableTaskQueue
            WHERE SessionID = @SessionID;



            COMMIT TRANSACTION;

            IF @TaskID IS NULL
            BEGIN
                IF @QueuedTasks = 0 AND @RunningTasks = 0
                BEGIN
                    EXEC dbo.usp_MaintenanceTryFinalizeV21 @SessionID = @SessionID;
                    BREAK;
                END;
                WAITFOR DELAY '00:00:02';
                CONTINUE;
            END;

            /*
               The task may have been claimed just before the cutoff. Recheck
               admission immediately before issuing the maintenance command.
               If the watchdog already changed the task to Status=4, or the
               execution is admission-closed, never start the SQL operation.
            */
            IF NOT EXISTS
            (
                SELECT 1
                FROM dbo.MaintenanceTableTaskQueue
                WHERE TableTaskID = @TaskID
                  AND Status = 1
                  AND WorkerID = @WorkerID
                  AND WorkerSPID = @@SPID
            )
                CONTINUE;

            IF SYSDATETIME() >= @StopStartingAt
               OR EXISTS
               (
                   SELECT 1
                   FROM dbo.MaintenanceExecution
                   WHERE SessionID = @SessionID AND Status = 4
               )
            BEGIN
                UPDATE dbo.MaintenanceTableTaskQueue
                SET Status = 4,
                    CompletedAt = SYSDATETIME(),
                    SkipReason = N'Не запущено: допуск закрыт до начала SQL-команды',
                    WorkerSPID = NULL,
                    WorkerLoginTime = NULL
                WHERE TableTaskID = @TaskID
                  AND Status = 1
                  AND WorkerID = @WorkerID
                  AND WorkerSPID = @@SPID;

                CONTINUE;
            END;

            SET @TaskStartedAt = SYSDATETIME();
            SET @ErrorNumber = NULL;
            SET @ErrorMessage = NULL;

            BEGIN TRY
                IF @TaskType IN ('REBUILD', 'REORGANIZE') AND @IndexName IS NULL
                    THROW 51510, N'Для индексной операции не заполнен IndexName.', 1;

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
                ELSE IF @TaskType = 'UPDATE_STATS'
                     AND @StatsID IS NULL AND @StatsName IS NULL AND @IndexID IS NULL
                    SET @Sql = N'UPDATE STATISTICS '
                        + QUOTENAME(@TargetDatabase) + N'.'
                        + QUOTENAME(@SchemaName) + N'.' + QUOTENAME(@TableName)
                        + N' WITH FULLSCAN, COLUMNS, MAXDOP = '
                        + CONVERT(NVARCHAR(10), @TaskMaxDOP) + N';';
                ELSE IF @TaskType = 'UPDATE_STATS' AND @StatsName IS NOT NULL
                    SET @Sql = N'UPDATE STATISTICS '
                        + QUOTENAME(@TargetDatabase) + N'.'
                        + QUOTENAME(@SchemaName) + N'.' + QUOTENAME(@TableName)
                        + N' ' + QUOTENAME(@StatsName)
                        + N' WITH FULLSCAN, MAXDOP = '
                        + CONVERT(NVARCHAR(10), @TaskMaxDOP) + N';';
                ELSE IF @TaskType = 'UPDATE_STATS'
                    THROW 51511, N'Некорректные ключи UPDATE_STATS: ожидалась индивидуальная статистика либо групповая COLUMNS-задача.', 1;
                ELSE
                    THROW 51512, N'Неизвестный TaskType.', 1;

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
                    ErrorMessage = NULL,
                    WorkerSPID = NULL,
                    WorkerLoginTime = NULL
                WHERE TableTaskID = @TaskID
                  AND Status = 1
                  AND WorkerID = @WorkerID;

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
                      AND IsForced = 0
                      AND Status = 0;
                END;

                PRINT N'Worker ' + CONVERT(NVARCHAR(10), @WorkerNo)
                    + N' completed ' + @TaskType + N' on '
                    + QUOTENAME(@SchemaName) + N'.' + QUOTENAME(@TableName)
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
                    ErrorMessage = @ErrorMessage,
                    WorkerSPID = NULL,
                    WorkerLoginTime = NULL
                WHERE TableTaskID = @TaskID
                  AND Status = 1
                  AND WorkerID = @WorkerID;

                UPDATE dbo.MaintenanceTableQueue
                SET ErrorCount = ErrorCount + 1,
                    ErrorMessage = LEFT(ISNULL(ErrorMessage + N'; ', N'')
                        + N'Task ' + CONVERT(NVARCHAR(20), @TaskID)
                        + N': ' + @ErrorMessage, 4000)
                WHERE TableQueueID = @TableQueueID;

                PRINT N'Worker ' + CONVERT(NVARCHAR(10), @WorkerNo)
                    + N' failed ' + @TaskType + N' on '
                    + QUOTENAME(@SchemaName) + N'.' + QUOTENAME(@TableName)
                    + N', error=' + CONVERT(NVARCHAR(20), @ErrorNumber)
                    + N': ' + @ErrorMessage;
            END CATCH;
        END;

        EXEC sys.sp_releaseapplock
            @Resource = @WorkerLockResource,
            @LockOwner = 'Session',
            @DbPrincipal = 'public';

        PRINT N'Stage 2 V2.1 worker finished: ' + @WorkerID;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;

        SET @ErrorNumber = ERROR_NUMBER();
        SET @ErrorMessage = ERROR_MESSAGE();

        EXEC sys.sp_releaseapplock
            @Resource = @WorkerLockResource,
            @LockOwner = 'Session',
            @DbPrincipal = 'public';

        RAISERROR(N'Maintenance worker V2.1 %s failed (%d): %s',
                  16, 1, @WorkerID, @ErrorNumber, @ErrorMessage);
        RETURN;
    END CATCH;
END;
GO

PRINT N'dbo.usp_MaintenanceWorkerV21 created. Existing V2 worker was not changed.';
GO
