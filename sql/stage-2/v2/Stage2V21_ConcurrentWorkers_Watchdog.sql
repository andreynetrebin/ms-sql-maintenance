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
        BEGIN
            EXEC dbo.usp_MaintenanceTryFinalizeV21 @SessionID = @SessionID;
            RETURN;
        END;

        SET @Now = SYSDATETIME();
        IF @Now >= @StopStartingAt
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
           Recheck the task under an update lock. If the worker completed
           between cursor-open and fetch, do not kill its now-idle session.
           Hold the row lock until the worker session is gone and Status=4
           has been recorded, so completion cannot race the cancellation.
        */
        BEGIN TRY
            BEGIN TRANSACTION;

            SELECT
                @SPID = WorkerSPID,
                @LoginTime = WorkerLoginTime
            FROM dbo.MaintenanceTableTaskQueue WITH (UPDLOCK, HOLDLOCK)
            WHERE TableTaskID = @TaskID
              AND SessionID = @SessionID
              AND Status = 1
              AND TaskType IN ('REORGANIZE', 'UPDATE_STATS');

            IF @@ROWCOUNT = 0
            BEGIN
                COMMIT TRANSACTION;
            END
            ELSE
            BEGIN
                IF @SPID IS NULL OR @LoginTime IS NULL
                    THROW 51822, N'Невозможно безопасно отменить активную задачу: WorkerSPID или WorkerLoginTime не записан.', 1;

                SELECT @CurrentLoginTime = login_time
                FROM sys.dm_exec_sessions
                WHERE session_id = @SPID;

                /* If login_time differs, the original session is already gone;
                   never KILL a new session that reused the same SPID. */
                IF @CurrentLoginTime = @LoginTime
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

                COMMIT TRANSACTION;
            END;
        END TRY
        BEGIN CATCH
            IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
            CLOSE active_cursor;
            DEALLOCATE active_cursor;
            THROW;
        END CATCH;

        FETCH NEXT FROM active_cursor INTO @TaskID;
    END;

    CLOSE active_cursor;
    DEALLOCATE active_cursor;

    /*
       REBUILD is intentionally not cancelled. Wait for all standard active
       tasks to finish; non-REBUILD work should already be terminal above.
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
