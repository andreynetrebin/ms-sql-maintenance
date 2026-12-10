/*
    STAGE 2 V2.1 — TASK CLAIM INDEX
    SQL Server 2014 / Standard Edition
    Additive and safe to rerun. No queue data or legacy objects are changed.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO
USE [ForReglament_UT];
GO

IF OBJECT_ID(N'dbo.MaintenanceTableTaskQueue', N'U') IS NULL
    THROW 51701, N'Сначала установите схему Stage 2 V2.', 1;
GO

IF NOT EXISTS
(
    SELECT 1
    FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'dbo.MaintenanceTableTaskQueue')
      AND name = N'IX_MaintenanceTableTaskQueue_ClaimV21'
)
BEGIN
    CREATE NONCLUSTERED INDEX IX_MaintenanceTableTaskQueue_ClaimV21
        ON dbo.MaintenanceTableTaskQueue
        (
            SessionID,
            Status,
            TaskOrder,
            TableQueueID,
            EstimatedDurationSeconds DESC,
            TableTaskID
        )
        INCLUDE (TaskType, MaxDOP);
END;
GO

PRINT N'Stage 2 V2.1 task claim index is ready.';
GO
