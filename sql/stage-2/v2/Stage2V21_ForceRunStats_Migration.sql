/*
    STAGE 2 V2.1 — FORCE RUNSTAT TASK FLAG MIGRATION
    SQL Server 2014 / ForReglament_UT
    Run before the updated Stage2V21_BuildTableQueue.sql.
    Additive and safe to rerun.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO
USE [ForReglament_UT];
GO

IF OBJECT_ID(N'dbo.StatsWorklist', N'U') IS NOT NULL
   AND COL_LENGTH(N'dbo.StatsWorklist', N'IsForced') IS NULL
BEGIN
    ALTER TABLE dbo.StatsWorklist
        ADD IsForced BIT NOT NULL
            CONSTRAINT DF_StatsWorklist_IsForced_Migration DEFAULT (0);
END;
GO

IF OBJECT_ID(N'dbo.MaintenanceTableTaskQueue', N'U') IS NULL
    THROW 51810, N'Сначала установите базовую схему Stage 2 V2.', 1;
GO

IF COL_LENGTH(N'dbo.MaintenanceTableTaskQueue', N'IsForced') IS NULL
BEGIN
    ALTER TABLE dbo.MaintenanceTableTaskQueue
        ADD IsForced BIT NOT NULL
            CONSTRAINT DF_MaintenanceTableTaskQueue_IsForced_Migration DEFAULT (0);
END;
GO

PRINT N'Force RUNSTAT IsForced markers are ready in StatsWorklist and MaintenanceTableTaskQueue.';
GO
