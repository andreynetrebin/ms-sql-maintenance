/*
    STAGE 2 V2.1 — FORCE RUNSTAT TASK FLAG MIGRATION
    SQL Server 2014 / ForReglament_UT

    Prerequisite:
      1. Install Stage 2 V2 base schema:
         Stage2V2_TableAffinity_Schema.sql
      2. Run this migration before Stage2V21_BuildTableQueue.sql.

    Additive and safe to rerun. The base schema script may already have added
    MaintenanceTableTaskQueue.IsForced; this script checks before altering.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO
USE [ForReglament_UT];
GO

IF OBJECT_ID(N'dbo.MaintenanceTableTaskQueue', N'U') IS NULL
BEGIN
    ;THROW 51810, N'Сначала установите базовую схему Stage 2 V2: Stage2V2_TableAffinity_Schema.sql.', 1;
END;

IF OBJECT_ID(N'dbo.StatsWorklist', N'U') IS NOT NULL
   AND COL_LENGTH(N'dbo.StatsWorklist', N'IsForced') IS NULL
BEGIN
    ALTER TABLE dbo.StatsWorklist
        ADD IsForced BIT NOT NULL
            CONSTRAINT DF_StatsWorklist_IsForced_Migration DEFAULT (0);
END;

IF COL_LENGTH(N'dbo.MaintenanceTableTaskQueue', N'IsForced') IS NULL
BEGIN
    ALTER TABLE dbo.MaintenanceTableTaskQueue
        ADD IsForced BIT NOT NULL
            CONSTRAINT DF_MaintenanceTableTaskQueue_IsForced_Migration DEFAULT (0);
END;

PRINT N'Force RUNSTAT migration completed successfully.';
GO
