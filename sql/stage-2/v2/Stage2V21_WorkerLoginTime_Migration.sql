/*
    STAGE 2 V2.1 — WORKER SESSION IDENTITY MIGRATION
    SQL Server 2014 / ForReglament_UT

    Adds login_time captured at task claim. The watchdog uses the pair
    (WorkerSPID, WorkerLoginTime) to protect against SPID reuse before KILL.
    Additive and safe to rerun.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO
USE [ForReglament_UT];
GO

IF OBJECT_ID(N'dbo.MaintenanceTableTaskQueue', N'U') IS NULL
    THROW 51801, N'Сначала установите схему Stage 2 V2.', 1;
GO

IF COL_LENGTH(N'dbo.MaintenanceTableTaskQueue', N'WorkerLoginTime') IS NULL
    ALTER TABLE dbo.MaintenanceTableTaskQueue
        ADD WorkerLoginTime DATETIME NULL;
GO

PRINT N'MaintenanceTableTaskQueue.WorkerLoginTime is ready.';
GO
