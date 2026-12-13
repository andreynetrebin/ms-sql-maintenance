/*
    STAGE 2 V2.1 — STANDARD WORKER WATCHDOG
    SQL Server 2014 / ForReglament_UT.

    At StopStartingAt:
      * queued tasks are closed (Status=4);
      * active REORGANIZE and UPDATE_STATS sessions are KILLed only after
        verifying (WorkerSPID, WorkerLoginTime), then awaited through rollback;
      * active REBUILD sessions are never killed and are allowed to finish.
    Idle workers have no active task row and are never killed.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO
USE [ForReglament_UT];
GO

IF OBJECT_ID(N'dbo.usp_MaintenanceWatchdogV21', N'P') IS NOT NULL
    DROP PROCEDURE dbo.usp_MaintenanceWatchdogV21;
GO
CREATE PROCEDURE dbo.usp_MaintenanceWatchdogV21
    @SessionID UNIQUEIDENTIFIER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @SessionID IS NULL
        THROW 51820, N'Не задан SessionID для standard watchdog V2.1.', 1;

    DECLARE
        @StopStartingAt DATETIME2(0),
        @ExecutionStatus TINYINT,
        @Now DATETIME2(0),
        @TaskID BIGINT,
        @SpecialTaskID BIGINT,
        @SpecialSPID SMALLINT,
        @SpecialLoginTime DATETIME,
        @SpecialCurrentLoginTime DATETIME,
        @SPID SMALLINT,
        @LoginTime DATETIME,
        @CurrentLoginTime DATETIME,
        @KillSql NVARCHAR(50),
        @ErrorNumber INT,
        @ErrorMessage NVARCHAR(4000);

    SELECT
        @StopStartingAt = StopStartingAt,
        @ExecutionStatus = Status
    FROM dbo.MaintenanceExecution
    WHERE SessionID = @SessionID;

    IF @StopStartingAt IS NULL
        THROW 51821, N'Исполнение V2.1 не найдено.', 1;

    /* Watch until cutoff, unless the standard queue has already drained. */
    WHILE 1 = 1
    BEGIN
        IF NOT EXISTS
        (
            SELECT 1 FROM dbo.MaintenanceTableTaskQueue
            WHERE SessionID = @SessionID AND Status IN (0, 1)
        )
        AND NOT EXISTS
        (
            SELECT 1 FROM dbo.MaintenanceSpecialReorganizeQueue
            WHERE SessionID = @SessionID AND Status IN (0, 1)
        )
        BEGIN
            EXEC dbo.usp_MaintenanceTryFinalizeV21 @SessionID = @SessionID;
            RETURN;
        END;

        /* Refresh execution state: a restarted watchdog must resume cutoff
           processing immediately when admission was already closed. */
        SELECT @ExecutionStatus = Status
        FROM dbo.MaintenanceExecution
        WHERE SessionID = @SessionID;

        SET @Now = SYSDATETIME();
        IF @Now >= @StopStartingAt OR @ExecutionStatus = 4
            BREAK;

        WAITFOR DELAY '00:00:02';
    END;

    /* Close admission before examining active sessions. */
    BEGIN TRANSACTION;

    UPDATE dbo.MaintenanceTableTaskQueue
    SET Status = 4,
        CompletedAt = SYSDATETIME(),
        SkipReason = N'Не запущено: достигнут StopStartingAt'
    WHERE SessionID = @SessionID
      AND Status = 0;

    UPDATE dbo.MaintenanceSpecialReorganizeQueue
    SET Status = 4,
        CompletedAt = SYSDATETIME(),
        SkipReason = N'Не запущено: достигнут StopStartingAt'
    WHERE SessionID = @SessionID
      AND Status = 0;

    UPDATE dbo.MaintenanceExecution
    SET Status = 4
    WHERE SessionID = @SessionID
      AND Status IN (0, 1);

    COMMIT TRANSACTION;

    /*
       One worker owns at most one task. Only active non-REBUILD tasks are
       selected. A missing identity is a hard error: do not guess an SPID.
    */
    DECLARE active_cursor CURSOR LOCAL FAST_FORWARD FOR
        SELECT TableTaskID
        FROM dbo.MaintenanceTableTaskQueue
        WHERE SessionID = @SessionID
          AND Status = 1
          AND TaskType IN ('REORGANIZE', 'UPDATE_STATS')
        ORDER BY TableTaskID;

    OPEN active_cursor;
    FETCH NEXT FROM active_cursor INTO @TaskID;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @SPID = NULL;
        SET @LoginTime = NULL;
        SET @CurrentLoginTime = NULL;

        /*
           Recheck the active row immediately before cancellation. First make
           the Status=4 transition in autocommit mode: if the worker already
           completed and changed Status to 2/3, this update affects no row and
           its now-idle session is not killed. Keep the identity fields until
           after the exact session has ended.
        */
        SELECT
            @SPID = WorkerSPID,
            @LoginTime = WorkerLoginTime
        FROM dbo.MaintenanceTableTaskQueue
        WHERE TableTaskID = @TaskID
          AND SessionID = @SessionID
          AND Status = 1
          AND TaskType IN ('REORGANIZE', 'UPDATE_STATS');

        IF @@ROWCOUNT = 1
        BEGIN
            IF @SPID IS NULL OR @LoginTime IS NULL
            BEGIN
                CLOSE active_cursor;
                DEALLOCATE active_cursor;
                THROW 51822, N'Невозможно безопасно отменить активную задачу: WorkerSPID или WorkerLoginTime не записан.', 1;
            END;

            IF EXISTS
            (
                SELECT 1
                FROM dbo.MaintenanceTableTaskQueue
                WHERE TableTaskID = @TaskID
                  AND SessionID = @SessionID
                  AND Status = 1
                  AND WorkerSPID = @SPID
                  AND WorkerLoginTime = @LoginTime
            )
            BEGIN
                SELECT @CurrentLoginTime = login_time
                FROM sys.dm_exec_sessions
                WHERE session_id = @SPID;

                /* Never KILL a different session that reused this SPID. */
                IF @CurrentLoginTime = @LoginTime
                BEGIN
                    /*
                       If the worker is between claim and command, its own
                       pre-command cutoff check will terminalize the task.
                       If the command has completed, the worker will record
                       Status=2/3. Do not KILL a session with no active request.
                    */
                    WHILE EXISTS
                    (
                        SELECT 1
                        FROM dbo.MaintenanceTableTaskQueue
                        WHERE TableTaskID = @TaskID
                          AND SessionID = @SessionID
                          AND Status = 1
                          AND WorkerSPID = @SPID
                          AND WorkerLoginTime = @LoginTime
                    )
                    AND EXISTS
                    (
                        SELECT 1 FROM sys.dm_exec_sessions
                        WHERE session_id = @SPID AND login_time = @LoginTime
                    )
                    AND NOT EXISTS
                    (
                        SELECT 1 FROM sys.dm_exec_requests
                        WHERE session_id = @SPID
                    )
                        WAITFOR DELAY '00:00:01';

                    IF EXISTS
                    (
                        SELECT 1
                        FROM dbo.MaintenanceTableTaskQueue
                        WHERE TableTaskID = @TaskID
                          AND SessionID = @SessionID
                          AND Status = 1
                          AND WorkerSPID = @SPID
                          AND WorkerLoginTime = @LoginTime
                    )
                    AND EXISTS
                    (
                        SELECT 1 FROM sys.dm_exec_requests
                        WHERE session_id = @SPID
                    )
                    BEGIN
                        SET @KillSql = N'KILL ' + CONVERT(NVARCHAR(10), @SPID) + N';';
                        EXEC (@KillSql);

                        /* Wait for the exact session to disappear, including rollback. */
                        WHILE EXISTS
                        (
                            SELECT 1
                            FROM sys.dm_exec_sessions
                            WHERE session_id = @SPID
                              AND login_time = @LoginTime
                        )
                            WAITFOR DELAY '00:00:02';
                    END;
                END;

                /* Only after the exact session/rollback is gone do we terminalize. */
                UPDATE dbo.MaintenanceTableTaskQueue
                SET Status = 4,
                    CompletedAt = SYSDATETIME(),
                    ActualDurationSeconds =
                        CASE WHEN StartedAt IS NULL THEN NULL
                             ELSE DATEDIFF(SECOND, StartedAt, SYSDATETIME()) END,
                    SkipReason = N'Операция отменена watchdog на StopStartingAt; результат неопределён, автоматический повтор запрещён',
                    WorkerSPID = NULL,
                    WorkerLoginTime = NULL
                WHERE TableTaskID = @TaskID
                  AND Status = 1
                  AND WorkerSPID = @SPID
                  AND WorkerLoginTime = @LoginTime;
            END;
        END;

        FETCH NEXT FROM active_cursor INTO @TaskID;
    END;

    CLOSE active_cursor;
    DEALLOCATE active_cursor;

    /*
       Cancel the single special worker, if it still owns an active task.
       Status=4 is written only after the exact SPID/login_time session and
       its rollback have disappeared. KILL is intentionally outside a
       user transaction (SQL Server error 6115 otherwise).
    */
    WHILE EXISTS
    (
        SELECT 1
        FROM dbo.MaintenanceSpecialReorganizeQueue
        WHERE SessionID = @SessionID AND Status = 1
    )
    BEGIN
        SET @SpecialTaskID = NULL;
        SET @SpecialSPID = NULL;
        SET @SpecialLoginTime = NULL;
        SET @SpecialCurrentLoginTime = NULL;

        SELECT TOP (1)
            @SpecialTaskID = SpecialTaskID,
            @SpecialSPID = WorkerSPID,
            @SpecialLoginTime = WorkerLoginTime
        FROM dbo.MaintenanceSpecialReorganizeQueue
        WHERE SessionID = @SessionID AND Status = 1
        ORDER BY StartedAt;

        IF @SpecialTaskID IS NULL
            BREAK;

        IF @SpecialSPID IS NULL OR @SpecialLoginTime IS NULL
            THROW 51823, N'Невозможно безопасно отменить special REORGANIZE: WorkerSPID или WorkerLoginTime не записан.', 1;

        SELECT @SpecialCurrentLoginTime = login_time
        FROM sys.dm_exec_sessions
        WHERE session_id = @SpecialSPID;

        IF @SpecialCurrentLoginTime = @SpecialLoginTime
        BEGIN
            /* Wait through the worker's pre-command/terminalization gap;
               KILL only while an actual SQL request is executing. */
            WHILE EXISTS
            (
                SELECT 1
                FROM dbo.MaintenanceSpecialReorganizeQueue
                WHERE SpecialTaskID = @SpecialTaskID
                  AND SessionID = @SessionID
                  AND Status = 1
                  AND WorkerSPID = @SpecialSPID
                  AND WorkerLoginTime = @SpecialLoginTime
            )
            AND EXISTS
            (
                SELECT 1 FROM sys.dm_exec_sessions
                WHERE session_id = @SpecialSPID AND login_time = @SpecialLoginTime
            )
            AND NOT EXISTS
            (
                SELECT 1 FROM sys.dm_exec_requests
                WHERE session_id = @SpecialSPID
            )
                WAITFOR DELAY '00:00:01';

            IF EXISTS
            (
                SELECT 1
                FROM dbo.MaintenanceSpecialReorganizeQueue
                WHERE SpecialTaskID = @SpecialTaskID
                  AND SessionID = @SessionID
                  AND Status = 1
                  AND WorkerSPID = @SpecialSPID
                  AND WorkerLoginTime = @SpecialLoginTime
            )
            AND EXISTS
            (
                SELECT 1 FROM sys.dm_exec_requests
                WHERE session_id = @SpecialSPID
            )
            BEGIN
                SET @KillSql = N'KILL ' + CONVERT(NVARCHAR(10), @SpecialSPID) + N';';
                EXEC (@KillSql);

                WHILE EXISTS
                (
                    SELECT 1
                    FROM sys.dm_exec_sessions
                    WHERE session_id = @SpecialSPID
                      AND login_time = @SpecialLoginTime
                )
                    WAITFOR DELAY '00:00:02';
            END;
        END;

        UPDATE dbo.MaintenanceSpecialReorganizeQueue
        SET Status = 4,
            CompletedAt = SYSDATETIME(),
            ActualDurationSeconds =
                CASE WHEN StartedAt IS NULL THEN NULL
                     ELSE DATEDIFF(SECOND, StartedAt, SYSDATETIME()) END,
            SkipReason = N'Операция отменена общим watchdog на StopStartingAt; результат REORGANIZE неопределён, автоматический повтор запрещён',
            WorkerSPID = NULL,
            WorkerLoginTime = NULL
        WHERE SpecialTaskID = @SpecialTaskID
          AND Status = 1
          AND WorkerSPID = @SpecialSPID
          AND WorkerLoginTime = @SpecialLoginTime;
    END;

    /*
       REBUILD is intentionally not cancelled. Wait for all standard active
       tasks to finish; non-REBUILD and special work should now be terminal.
    */
    WHILE EXISTS
    (
        SELECT 1
        FROM dbo.MaintenanceTableTaskQueue
        WHERE SessionID = @SessionID
          AND Status = 1
    )
        WAITFOR DELAY '00:00:02';

    UPDATE q
    SET Status =
            CASE
                WHEN EXISTS
                (
                    SELECT 1 FROM dbo.MaintenanceTableTaskQueue AS t
                    WHERE t.TableQueueID = q.TableQueueID AND t.Status = 3
                ) THEN 3
                WHEN EXISTS
                (
                    SELECT 1 FROM dbo.MaintenanceTableTaskQueue AS t
                    WHERE t.TableQueueID = q.TableQueueID AND t.Status = 4
                ) THEN 4
                ELSE 2
            END,
        CompletedAt = ISNULL(q.CompletedAt, SYSDATETIME()),
        ActualDurationSeconds =
            CASE WHEN q.StartedAt IS NULL THEN 0
                 ELSE DATEDIFF(SECOND, q.StartedAt, SYSDATETIME()) END,
        ErrorCount =
            (SELECT COUNT(*) FROM dbo.MaintenanceTableTaskQueue AS t
             WHERE t.TableQueueID = q.TableQueueID AND t.Status = 3)
    FROM dbo.MaintenanceTableQueue AS q
    WHERE q.SessionID = @SessionID
      AND q.Status IN (0, 1)
      AND NOT EXISTS
      (
          SELECT 1 FROM dbo.MaintenanceTableTaskQueue AS t
          WHERE t.TableQueueID = q.TableQueueID AND t.Status IN (0, 1)
      );

    EXEC dbo.usp_MaintenanceTryFinalizeV21 @SessionID = @SessionID;
END;
GO

PRINT N'dbo.usp_MaintenanceWatchdogV21 created.';
GO
