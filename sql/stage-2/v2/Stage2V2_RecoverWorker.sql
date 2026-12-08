/*
    STAGE 2 V2 — MANUAL WORKER RECOVERY
    SQL Server 2014 / Standard Edition
    Service database: ForReglament_UT

    Use only after a worker connection was lost or terminated unexpectedly.
    This procedure NEVER retries an uncertain operation. It marks the active
    operation as failed/unknown, skips the remaining operations for that table,
    and releases the table for accounting purposes.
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
        @SkippedTasks INT,
        @Now DATETIME2(0) = SYSDATETIME(),
        @ExecutionStatus TINYINT;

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

        /* Conservative by design: if the SPID exists at all, refuse recovery.
           This also protects against SPID reuse; operator must inspect manually. */
        IF @WorkerSPID IS NOT NULL
           AND EXISTS
           (
               SELECT 1
               FROM sys.dm_exec_sessions
               WHERE session_id = @WorkerSPID
           )
            THROW 51403, N'WorkerSPID всё ещё существует. Восстановление запрещено; проверьте сессию вручную.', 1;

        SELECT @RunningTasks = COUNT(*)
        FROM dbo.MaintenanceTableTaskQueue WITH (UPDLOCK, HOLDLOCK)
        WHERE TableQueueID = @TableQueueID
          AND Status = 1;

        IF @RunningTasks = 0
            THROW 51404, N'У таблицы нет задачи со статусом Running. Нужна ручная диагностика.', 1;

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

        SELECT @ExecutionStatus = Status
        FROM dbo.MaintenanceExecution WITH (UPDLOCK, HOLDLOCK)
        WHERE SessionID = @SessionID;

        IF @ExecutionStatus IS NULL
            THROW 51405, N'Исполнение не найдено.', 1;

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
            N'Восстановление выполнено; операции не повторялись' AS Result;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

PRINT N'dbo.usp_MaintenanceRecoverWorkerV2 created.';
GO
