/*
    STAGE 2 V2.1 — SQL AGENT DISPATCH PROCEDURES
    SQL Server 2014 compatible.
    Service database: ForReglament_UT.

    These entry points resolve exactly one active execution automatically.
    If the execution has already finalized, late-starting child jobs exit cleanly.
    They do not create queues, start SQL Agent jobs, or execute maintenance by themselves.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO
USE [ForReglament_UT];
GO

/* Validate prerequisites before changing any existing dispatch procedure. */
IF OBJECT_ID(N'dbo.MaintenanceExecution', N'U') IS NULL
   OR OBJECT_ID(N'dbo.usp_MaintenanceSpecialReorganize_Prepare', N'P') IS NULL
   OR OBJECT_ID(N'dbo.usp_MaintenanceWorkerV21', N'P') IS NULL
   OR OBJECT_ID(N'dbo.usp_MaintenanceSpecialReorganize_Worker', N'P') IS NULL
   OR OBJECT_ID(N'dbo.usp_MaintenanceWatchdogV21', N'P') IS NULL
   OR OBJECT_ID(N'dbo.usp_MaintenanceTryFinalizeV21', N'P') IS NULL
    THROW 51907, N'Не установлены все обязательные объекты Stage 2 V2.1. Dispatch procedures не изменены.', 1;
GO

IF OBJECT_ID(N'dbo.usp_MaintenanceResolveExecutionV21', N'P') IS NOT NULL
    DROP PROCEDURE dbo.usp_MaintenanceResolveExecutionV21;
GO
CREATE PROCEDURE dbo.usp_MaintenanceResolveExecutionV21
    @TargetDatabase SYSNAME,
    @SessionID UNIQUEIDENTIFIER OUTPUT,
    @ExecutionStatus TINYINT OUTPUT,
    @AllowCompleted BIT = 0
AS
BEGIN
    SET NOCOUNT ON;

    SET @SessionID = NULL;
    SET @ExecutionStatus = NULL;

    IF @TargetDatabase IS NULL OR LTRIM(RTRIM(@TargetDatabase)) = N''
        THROW 51901, N'Не задана целевая база данных для разрешения V2.1 execution.', 1;

    DECLARE @ActiveCount INT;

    SELECT @ActiveCount = COUNT(*)
    FROM dbo.MaintenanceExecution
    WHERE TargetDatabase = @TargetDatabase
      AND Status IN (0, 1, 4);

    IF @ActiveCount > 1
        THROW 51903, N'Найдено несколько активных исполнений V2.1. Автоматический выбор запрещён.', 1;

    IF @ActiveCount = 1
    BEGIN
        SELECT
            @SessionID = SessionID,
            @ExecutionStatus = Status
        FROM dbo.MaintenanceExecution
        WHERE TargetDatabase = @TargetDatabase
          AND Status IN (0, 1, 4);

        RETURN;
    END;

    /* A child job may be scheduled by sp_start_job just after another
       worker/watchdog has already finalized an empty or very short queue.
       In that case it is a harmless no-op, not a stale-session fallback. */
    IF @AllowCompleted = 1
    BEGIN
        SELECT TOP (1)
            @SessionID = SessionID,
            @ExecutionStatus = Status
        FROM dbo.MaintenanceExecution
        WHERE TargetDatabase = @TargetDatabase
        ORDER BY WindowStartAt DESC, SessionID DESC;

        IF @SessionID IS NOT NULL AND @ExecutionStatus IN (2, 3)
            RETURN;
    END;

    THROW 51902, N'Не найдено активное исполнение V2.1 для целевой базы.', 1;
END;
GO

IF OBJECT_ID(N'dbo.usp_MaintenancePrepareSpecialQueueV21_Auto', N'P') IS NOT NULL
    DROP PROCEDURE dbo.usp_MaintenancePrepareSpecialQueueV21_Auto;
GO
CREATE PROCEDURE dbo.usp_MaintenancePrepareSpecialQueueV21_Auto
    @TargetDatabase SYSNAME
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @SessionID UNIQUEIDENTIFIER, @ExecutionStatus TINYINT;
    EXEC dbo.usp_MaintenanceResolveExecutionV21
        @TargetDatabase = @TargetDatabase,
        @SessionID = @SessionID OUTPUT,
        @ExecutionStatus = @ExecutionStatus OUTPUT,
        @AllowCompleted = 0;

    IF @ExecutionStatus <> 0
        THROW 51905, N'Подготовка специальной очереди разрешена только до запуска workers.', 1;

    EXEC dbo.usp_MaintenanceSpecialReorganize_Prepare
        @SessionID = @SessionID,
        @TargetDatabaseFilter = @TargetDatabase;
END;
GO

IF OBJECT_ID(N'dbo.usp_MaintenanceWorkerV21_Auto', N'P') IS NOT NULL
    DROP PROCEDURE dbo.usp_MaintenanceWorkerV21_Auto;
GO
CREATE PROCEDURE dbo.usp_MaintenanceWorkerV21_Auto
    @TargetDatabase SYSNAME,
    @WorkerNo INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @WorkerNo IS NULL OR @WorkerNo < 1
        THROW 51906, N'Задан некорректный номер стандартного worker.', 1;

    DECLARE @SessionID UNIQUEIDENTIFIER, @ExecutionStatus TINYINT;
    EXEC dbo.usp_MaintenanceResolveExecutionV21
        @TargetDatabase = @TargetDatabase,
        @SessionID = @SessionID OUTPUT,
        @ExecutionStatus = @ExecutionStatus OUTPUT,
        @AllowCompleted = 1;

    IF @ExecutionStatus IN (2, 3)
    BEGIN
        PRINT N'Worker skipped: V2.1 execution has already been finalized.';
        RETURN;
    END;

    EXEC dbo.usp_MaintenanceWorkerV21
        @SessionID = @SessionID,
        @WorkerNo = @WorkerNo;
END;
GO

IF OBJECT_ID(N'dbo.usp_MaintenanceSpecialReorganizeWorkerV21_Auto', N'P') IS NOT NULL
    DROP PROCEDURE dbo.usp_MaintenanceSpecialReorganizeWorkerV21_Auto;
GO
CREATE PROCEDURE dbo.usp_MaintenanceSpecialReorganizeWorkerV21_Auto
    @TargetDatabase SYSNAME
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @SessionID UNIQUEIDENTIFIER, @ExecutionStatus TINYINT;
    EXEC dbo.usp_MaintenanceResolveExecutionV21
        @TargetDatabase = @TargetDatabase,
        @SessionID = @SessionID OUTPUT,
        @ExecutionStatus = @ExecutionStatus OUTPUT,
        @AllowCompleted = 1;

    IF @ExecutionStatus IN (2, 3)
    BEGIN
        PRINT N'Special worker skipped: V2.1 execution has already been finalized.';
        RETURN;
    END;

    EXEC dbo.usp_MaintenanceSpecialReorganize_Worker
        @SessionID = @SessionID,
        @TargetDatabaseFilter = @TargetDatabase;
END;
GO

IF OBJECT_ID(N'dbo.usp_MaintenanceWatchdogV21_Auto', N'P') IS NOT NULL
    DROP PROCEDURE dbo.usp_MaintenanceWatchdogV21_Auto;
GO
CREATE PROCEDURE dbo.usp_MaintenanceWatchdogV21_Auto
    @TargetDatabase SYSNAME
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @SessionID UNIQUEIDENTIFIER, @ExecutionStatus TINYINT;
    EXEC dbo.usp_MaintenanceResolveExecutionV21
        @TargetDatabase = @TargetDatabase,
        @SessionID = @SessionID OUTPUT,
        @ExecutionStatus = @ExecutionStatus OUTPUT,
        @AllowCompleted = 1;

    IF @ExecutionStatus IN (2, 3)
    BEGIN
        PRINT N'Watchdog skipped: V2.1 execution has already been finalized.';
        RETURN;
    END;

    EXEC dbo.usp_MaintenanceWatchdogV21
        @SessionID = @SessionID;
END;
GO

PRINT N'Stage 2 V2.1 SQL Agent dispatch procedures installed. No SQL Agent jobs were created or started.';
GO
