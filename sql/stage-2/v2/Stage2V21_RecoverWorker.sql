/*
    STAGE 2 V2.1 — MANUAL TASK WORKER RECOVERY
    SQL Server 2014 / Standard Edition
    Service database: ForReglament_UT

    One worker owns at most one task at a time.
    If its SQL session disappeared while a task was active, that task is marked
    failed/unknown and is never retried automatically. Other queued tasks remain
    eligible for other workers, subject to phase ordering and the global budget.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO
USE [ForReglament_UT];
GO

IF OBJECT_ID(N'dbo.usp_MaintenanceRecoverWorkerV21', N'P') IS NOT NULL
    DROP PROCEDURE dbo.usp_MaintenanceRecoverWorkerV21;
GO

CREATE PROCEDURE dbo.usp_MaintenanceRecoverWorkerV21
    @SessionID UNIQUEIDENTIFIER,
    @WorkerNo INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE
        @WorkerID NVARCHAR(128),
        @TaskID BIGINT,
        @TableQueueID BIGINT,
        @WorkerSPID SMALLINT,
        @Now DATETIME2(0) = SYSDATETIME(),
        @StopStartingAt DATETIME2(0),
        @ExecutionStatus TINYINT,
        @RunningTasks INT,
        @QueuedTasks INT,
        @Result NVARCHAR(300);

    IF @SessionID IS NULL OR @WorkerNo IS NULL OR @WorkerNo < 1
        THROW 51601, N'Укажите корректные @SessionID и @WorkerNo.', 1;

    SET @WorkerID = CONVERT(NVARCHAR(36), @SessionID)
                    + N':V21W' + CONVERT(NVARCHAR(10), @WorkerNo);

    BEGIN TRY
        BEGIN TRANSACTION;

        SELECT
            @TaskID = TableTaskID,
            @TableQueueID = TableQueueID,
            @WorkerSPID = WorkerSPID
        FROM dbo.MaintenanceTableTaskQueue WITH (UPDLOCK, HOLDLOCK)
        WHERE SessionID = @SessionID
          AND WorkerID = @WorkerID
          AND Status = 1;

        IF @TaskID IS NULL
            THROW 51602, N'Не найдена активная задача, закреплённая за этим worker.', 1;

        IF @WorkerSPID IS NULL
            THROW 51603, N'WorkerSPID не записан. Автоматическое восстановление запрещено; проверьте очередь вручную.', 1;

        /* Conservative: any live session with that SPID blocks recovery. */
        IF EXISTS
        (
            SELECT 1
            FROM sys.dm_exec_sessions
            WHERE session_id = @WorkerSPID
        )
            THROW 51604, N'WorkerSPID всё ещё существует. Восстановление запрещено; проверьте сессию вручную.', 1;

        SELECT
            @ExecutionStatus = Status,
            @StopStartingAt = StopStartingAt
        FROM dbo.MaintenanceExecution WITH (UPDLOCK, HOLDLOCK)
        WHERE SessionID = @SessionID;

        IF @ExecutionStatus IS NULL
            THROW 51605, N'Исполнение не найдено.', 1;

        /* Unknown outcome: never automatically retry this operation. */
        UPDATE dbo.MaintenanceTableTaskQueue
        SET Status = 3,
            CompletedAt = @Now,
            ErrorNumber = 51690,
            ErrorMessage = N'Worker connection was lost. Operation outcome is unknown; automatic retry is prohibited.'
        WHERE TableTaskID = @TaskID
          AND Status = 1
          AND WorkerID = @WorkerID;

        IF @@ROWCOUNT <> 1
            THROW 51606, N'Не удалось перевести активную задачу в статус ошибки.', 1;

        UPDATE dbo.MaintenanceTableQueue
        SET ErrorCount = ErrorCount + 1,
            ErrorMessage = LEFT(ISNULL(ErrorMessage + N'; ', N'')
                + N'Task ' + CONVERT(NVARCHAR(20), @TaskID)
                + N': worker connection lost; outcome unknown.', 4000)
        WHERE TableQueueID = @TableQueueID;

        /* At/after the admission cutoff, queued tasks are skipped; running tasks
           owned by other workers are allowed to finish naturally. */
        IF @Now >= @StopStartingAt OR @ExecutionStatus = 4
        BEGIN
            UPDATE dbo.MaintenanceTableTaskQueue
            SET Status = 4,
                CompletedAt = @Now,
                SkipReason = N'Окно допуска закрыто после потери worker-сессии'
            WHERE SessionID = @SessionID
              AND Status = 0;

            UPDATE dbo.MaintenanceExecution
            SET Status = 4
            WHERE SessionID = @SessionID AND Status IN (0, 1);
        END;

        /* Finalize the affected table only when no task remains queued/running. */
        SELECT
            @RunningTasks = SUM(CASE WHEN Status = 1 THEN 1 ELSE 0 END),
            @QueuedTasks = SUM(CASE WHEN Status = 0 THEN 1 ELSE 0 END)
        FROM dbo.MaintenanceTableTaskQueue
        WHERE TableQueueID = @TableQueueID;

        SET @RunningTasks = ISNULL(@RunningTasks, 0);
        SET @QueuedTasks = ISNULL(@QueuedTasks, 0);

        IF @RunningTasks = 0 AND @QueuedTasks = 0
        BEGIN
            UPDATE dbo.MaintenanceTableQueue
            SET Status =
                    CASE WHEN EXISTS
                    (
                        SELECT 1 FROM dbo.MaintenanceTableTaskQueue
                        WHERE TableQueueID = @TableQueueID AND Status = 3
                    ) THEN 3
                    WHEN EXISTS
                    (
                        SELECT 1 FROM dbo.MaintenanceTableTaskQueue
                        WHERE TableQueueID = @TableQueueID AND Status = 4
                    ) THEN 4
                    ELSE 2 END,
                CompletedAt = @Now,
                ActualDurationSeconds =
                    CASE WHEN StartedAt IS NULL THEN 0
                         ELSE DATEDIFF(SECOND, StartedAt, @Now) END
            WHERE TableQueueID = @TableQueueID
              AND Status = 1;
        END;

        SELECT
            @RunningTasks = ISNULL(SUM(CASE WHEN Status = 1 THEN 1 ELSE 0 END), 0),
            @QueuedTasks = ISNULL(SUM(CASE WHEN Status = 0 THEN 1 ELSE 0 END), 0)
        FROM dbo.MaintenanceTableTaskQueue
        WHERE SessionID = @SessionID;

        IF @RunningTasks = 0
           AND @QueuedTasks = 0
           AND NOT EXISTS
           (
               SELECT 1
               FROM dbo.MaintenanceSpecialReorganizeQueue
               WHERE SessionID = @SessionID
                 AND Status IN (0, 1)
           )
        BEGIN
            UPDATE dbo.MaintenanceExecution
            SET Status =
                CASE WHEN EXISTS
                (
                    SELECT 1 FROM dbo.MaintenanceTableTaskQueue
                    WHERE SessionID = @SessionID AND Status = 3
                )
                OR EXISTS
                (
                    SELECT 1 FROM dbo.MaintenanceSpecialReorganizeQueue
                    WHERE SessionID = @SessionID AND Status = 3
                )
                THEN 3 ELSE 2 END,
                CompletedAt = ISNULL(CompletedAt, @Now)
            WHERE SessionID = @SessionID
              AND Status IN (0, 1, 4);
        END;

        SET @Result = N'Активная задача помечена ошибкой с неизвестным результатом; остальные задачи сохранены для продолжения другими воркерами.';

        COMMIT TRANSACTION;

        SELECT
            @SessionID AS SessionID,
            @WorkerID AS WorkerID,
            @WorkerSPID AS FormerWorkerSPID,
            @TaskID AS RecoveredTaskID,
            @TableQueueID AS TableQueueID,
            @Result AS Result;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

PRINT N'dbo.usp_MaintenanceRecoverWorkerV21 created. Existing V2 recovery procedure was not changed.';
GO
