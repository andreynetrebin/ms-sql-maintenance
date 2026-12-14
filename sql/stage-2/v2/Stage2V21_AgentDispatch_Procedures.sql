/*
    STAGE 2 V2.1 — SQL AGENT DISPATCH PROCEDURES
    SQL Server 2014 compatible.
    Service database: ForReglament_UT.

    These entry points resolve the one active execution automatically.
    They do not create queues, start jobs, or execute maintenance by themselves.
    Install only after the V2.1 worker/watchdog/special-worker procedures exist.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO
USE [ForReglament_UT];
GO

IF OBJECT_ID(N'dbo.usp_MaintenanceResolveExecutionV21', N'P') IS NOT NULL
    DROP PROCEDURE dbo.usp_MaintenanceResolveExecutionV21;
GO
CREATE PROCEDURE dbo.usp_MaintenanceResolveExecutionV21
    @TargetDatabase SYSNAME,
    @SessionID UNIQUEIDENTIFIER OUTPUT
AS
BEGIN
    SET NOCOUNT ON;

    IF @TargetDatabase IS NULL OR LTRIM(RTRIM(@TargetDatabase)) = N''
        THROW 51901, N'Не задана целевая база данных для разрешения V2.1 execution.', 1;

    DECLARE @ActiveCount INT;

    SELECT @ActiveCount = COUNT(*)
    FROM dbo.MaintenanceExecution
    WHERE TargetDatabase = @TargetDatabase
      AND Status IN (0, 1, 4);

    IF @ActiveCount = 0
        THROW 51902, N'Не найдено активное исполнение V2.1 для целевой базы.', 1;

    IF @ActiveCount <> 1
        THROW 51903, N'Найдено несколько активных исполнений V2.1. Автоматический выбор запрещён.', 1;

    SELECT @SessionID = SessionID
    FROM dbo.MaintenanceExecution
    WHERE TargetDatabase = @TargetDatabase
      AND Status IN (0, 1, 4);

    IF @SessionID IS NULL
        THROW 51904, N'Не удалось определить SessionID активного исполнения V2.1.', 1;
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

    DECLARE @SessionID UNIQUEIDENTIFIER;
    EXEC dbo.usp_MaintenanceResolveExecutionV21
        @TargetDatabase = @TargetDatabase,
        @SessionID = @SessionID OUTPUT;

    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.MaintenanceExecution
        WHERE SessionID = @SessionID
          AND Status = 0
    )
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

    DECLARE @SessionID UNIQUEIDENTIFIER;
    EXEC dbo.usp_MaintenanceResolveExecutionV21
        @TargetDatabase = @TargetDatabase,
        @SessionID = @SessionID OUTPUT;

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

    DECLARE @SessionID UNIQUEIDENTIFIER;
    EXEC dbo.usp_MaintenanceResolveExecutionV21
        @TargetDatabase = @TargetDatabase,
        @SessionID = @SessionID OUTPUT;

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

    DECLARE @SessionID UNIQUEIDENTIFIER;
    EXEC dbo.usp_MaintenanceResolveExecutionV21
        @TargetDatabase = @TargetDatabase,
        @SessionID = @SessionID OUTPUT;

    EXEC dbo.usp_MaintenanceWatchdogV21
        @SessionID = @SessionID;
END;
GO

/* Fail installation if any expected V2.1 target procedure is missing. */
IF OBJECT_ID(N'dbo.usp_MaintenanceSpecialReorganize_Prepare', N'P') IS NULL
   OR OBJECT_ID(N'dbo.usp_MaintenanceWorkerV21', N'P') IS NULL
   OR OBJECT_ID(N'dbo.usp_MaintenanceSpecialReorganize_Worker', N'P') IS NULL
   OR OBJECT_ID(N'dbo.usp_MaintenanceWatchdogV21', N'P') IS NULL
   OR OBJECT_ID(N'dbo.usp_MaintenanceTryFinalizeV21', N'P') IS NULL
    THROW 51907, N'Не установлены все обязательные процедуры Stage 2 V2.1. Dispatch procedures не готовы.', 1;
GO

PRINT N'Stage 2 V2.1 SQL Agent dispatch procedures installed. No SQL Agent jobs were created or started.';
GO
