/*
    STAGE 2 V2 — MANUAL WORKER RECOVERY
    SQL Server 2014 / Standard Edition
    Service database: ForReglament_UT

    Use only after a worker connection was lost or terminated unexpectedly.
    An active operation is never retried: its outcome is marked unknown.
    If no operation was active, ownership can safely be released and queued
    operations may resume, provided the execution window is still open.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO
USE [ForReglament_UT];
GO

IF OBJECT_ID(N'dbo.usp_MaintenanceRecoverWorkerV2', N'P') IS NOT NULL
    DROP PROCEDURE dbo.usp_MaintenanceRecoverWorkerV2;
GO

CREATE PROCEDURE dbo.usp_MaintenanceRecoverWorkerV2
    @SessionID UNIQUEIDENTIFIER,
    @WorkerNo INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE
        @WorkerID NVARCHAR(128),
        @TableQueueID BIGINT,
        @WorkerSPID SMALLINT,
        @RunningTasks INT,
        @QueuedTasks INT,
        @FailedTasks INT,
        @SkippedTasks INT = 0,
        @Now DATETIME2(0) = SYSDATETIME(),
        @StopStartingAt DATETIME2(0),
        @ExecutionStatus TINYINT,
        @Result NVARCHAR(200);

    IF @SessionID IS NULL OR @WorkerNo IS NULL OR @WorkerNo < 1
        THROW 51401, N'Укажите корректные @SessionID и @WorkerNo.', 1;

    SET @WorkerID = CONVERT(NVARCHAR(36), @SessionID)
                    + N':W' + CONVERT(NVARCHAR(10), @WorkerNo);

    BEGIN TRY
        BEGIN TRANSACTION;

        SELECT
            @TableQueueID = TableQueueID,
            @WorkerSPID = WorkerSPID
        FROM dbo.MaintenanceTableQueue WITH (UPDLOCK, HOLDLOCK)
        WHERE SessionID = @SessionID
          AND WorkerID = @WorkerID
          AND Status = 1;

        IF @TableQueueID IS NULL
            THROW 51402, N'Не найдена активная таблица, закреплённая за этим worker.', 1;

        /* A missing SPID is not proof that the worker session has ended. */
        IF @WorkerSPID IS NULL
            THROW 51403, N'WorkerSPID не записан. Автоматическое восстановление запрещено; проверьте очередь вручную.', 1;

        /* Conservative by design: if the SPID exists at all, refuse recovery.
           This also protects against SPID reuse; operator must inspect manually. */
        IF EXISTS
        (
            SELECT 1
            FROM sys.dm_exec_sessions
            WHERE session_id = @WorkerSPID
        )
            THROW 51404, N'WorkerSPID всё ещё существует. Восстановление запрещено; проверьте сессию вручную.', 1;

        SELECT
            @RunningTasks = SUM(CASE WHEN Status = 1 THEN 1 ELSE 0 END),
            @QueuedTasks = SUM(CASE WHEN Status = 0 THEN 1 ELSE 0 END),
            @FailedTasks = SUM(CASE WHEN Status = 3 THEN 1 ELSE 0 END)
        FROM dbo.MaintenanceTableTaskQueue WITH (UPDLOCK, HOLDLOCK)
        WHERE TableQueueID = @TableQueueID;

        SET @RunningTasks = ISNULL(@RunningTasks, 0);
        SET @QueuedTasks = ISNULL(@QueuedTasks, 0);
        SET @FailedTasks = ISNULL(@FailedTasks, 0);

        SELECT
            @ExecutionStatus = Status,
            @StopStartingAt = StopStartingAt
        FROM dbo.MaintenanceExecution WITH (UPDLOCK, HOLDLOCK)
        WHERE SessionID = @SessionID;

        IF @ExecutionStatus IS NULL
            THROW 51405, N'Исполнение не найдено.', 1;

        IF @RunningTasks > 0
        BEGIN
            /* The operation may have completed in the target DB while the
               worker failed before persisting its queue status. Never retry. */
            UPDATE dbo.MaintenanceTableTaskQueue
            SET Status = 3,
                CompletedAt = @Now,
                ErrorNumber = 51490,
                ErrorMessage = N'Worker connection was lost. Operation outcome is unknown; automatic retry is prohibited.'
            WHERE TableQueueID = @TableQueueID
              AND Status = 1;

            UPDATE dbo.MaintenanceTableTaskQueue
            SET Status = 4,
                CompletedAt = @Now,
                SkipReason = N'Пропущено после потери worker-сессии; результат предыдущей операции неизвестен'
            WHERE TableQueueID = @TableQueueID
              AND Status = 0;

            SET @SkippedTasks = @@ROWCOUNT;

            UPDATE dbo.MaintenanceTableQueue
            SET Status = 3,
                CompletedAt = @Now,
                ErrorCount = ErrorCount + @RunningTasks,
                ErrorMessage = LEFT(
                    ISNULL(ErrorMessage + N'; ', N'')
                    + N'Worker connection lost; active operation outcome is unknown.',
                    4000)
            WHERE TableQueueID = @TableQueueID
              AND Status = 1
              AND WorkerID = @WorkerID;

            SET @Result = N'Активная операция помечена как неизвестная; остальные операции пропущены';
        END
        ELSE IF @QueuedTasks > 0
             AND @Now < @StopStartingAt
             AND @ExecutionStatus IN (0, 1)
        BEGIN
            /* No command was running. Release table ownership; another worker
               may safely continue the still-queued operations in phase order. */
            UPDATE dbo.MaintenanceTableQueue
            SET Status = 0,
                WorkerID = NULL,
                WorkerSPID = NULL,
                StartedAt = NULL,
                CompletedAt = NULL,
                ActualDurationSeconds = NULL,
                SkipReason = NULL
            WHERE TableQueueID = @TableQueueID
              AND Status = 1
              AND WorkerID = @WorkerID;

            SET @Result = N'Активной операции не было; таблица безопасно возвращена в очередь';
        END
        ELSE
        BEGIN
            /* No active command, but there is no longer a valid opportunity
               to resume (window closed or no queued operations remain). */
            IF @QueuedTasks > 0
            BEGIN
                UPDATE dbo.MaintenanceTableTaskQueue
                SET Status = 4,
                    CompletedAt = @Now,
                    SkipReason = N'Worker connection lost; operation was not started before the maintenance window closed'
                WHERE TableQueueID = @TableQueueID
                  AND Status = 0;

                SET @SkippedTasks = @@ROWCOUNT;
            END;

            UPDATE dbo.MaintenanceTableQueue
            SET Status = CASE WHEN @FailedTasks > 0 THEN 3
                              WHEN @QueuedTasks > 0 THEN 4
                              ELSE 2 END,
                CompletedAt = @Now,
                ErrorCount = @FailedTasks
            WHERE TableQueueID = @TableQueueID
              AND Status = 1
              AND WorkerID = @WorkerID;

            SET @Result = N'Активной операции не было; таблица закрыта без повторного запуска';
        END;

        IF NOT EXISTS
        (
            SELECT 1
            FROM dbo.MaintenanceTableQueue
            WHERE SessionID = @SessionID
              AND Status IN (0, 1)
        )
        BEGIN
            UPDATE dbo.MaintenanceExecution
            SET Status =
                CASE WHEN EXISTS
                (
                    SELECT 1
                    FROM dbo.MaintenanceTableTaskQueue
                    WHERE SessionID = @SessionID
                      AND Status = 3
                )
                THEN 3 ELSE 2 END,
                CompletedAt = ISNULL(CompletedAt, @Now)
            WHERE SessionID = @SessionID
              AND Status IN (0, 1, 4);
        END;

        COMMIT TRANSACTION;

        SELECT
            @SessionID AS SessionID,
            @WorkerID AS WorkerID,
            @WorkerSPID AS FormerWorkerSPID,
            @TableQueueID AS RecoveredTableQueueID,
            @RunningTasks AS MarkedErrorUnknown,
            @SkippedTasks AS MarkedSkipped,
            @Result AS Result;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

PRINT N'dbo.usp_MaintenanceRecoverWorkerV2 created.';
GO
