/*
    STAGE 2 V2.1 — SHARED EXECUTION FINALIZER
    SQL Server 2014 / ForReglament_UT.

    Called by either queue's last worker. The transaction-owned application
    lock serializes competing finalizers and both queues are rechecked under it.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO
USE [ForReglament_UT];
GO

IF OBJECT_ID(N'dbo.usp_MaintenanceTryFinalizeV21', N'P') IS NOT NULL
    DROP PROCEDURE dbo.usp_MaintenanceTryFinalizeV21;
GO
CREATE PROCEDURE dbo.usp_MaintenanceTryFinalizeV21
    @SessionID UNIQUEIDENTIFIER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @SessionID IS NULL
        THROW 51810, N'Не задан SessionID для финализации V2.1.', 1;

    DECLARE @LockResult INT,
            @Resource NVARCHAR(255),
            @Now DATETIME2(0);

    SET @Resource = N'MaintenanceFinalizeV21:' + CONVERT(NVARCHAR(36), @SessionID);

    BEGIN TRY
        BEGIN TRANSACTION;

        EXEC @LockResult = sys.sp_getapplock
            @Resource = @Resource,
            @LockMode = 'Exclusive',
            @LockOwner = 'Transaction',
            @LockTimeout = 15000,
            @DbPrincipal = 'public';

        IF @LockResult < 0
            THROW 51811, N'Не удалось получить блокировку общего финализатора V2.1.', 1;

        SET @Now = SYSDATETIME();

        IF NOT EXISTS
        (
            SELECT 1
            FROM dbo.MaintenanceExecution WITH (UPDLOCK, HOLDLOCK)
            WHERE SessionID = @SessionID
              AND Status IN (0, 1, 4)
        )
        BEGIN
            COMMIT TRANSACTION;
            RETURN;
        END;

        /* Recheck both queues while holding the finalizer lock. */
        IF NOT EXISTS
        (
            SELECT 1
            FROM dbo.MaintenanceTableTaskQueue
            WHERE SessionID = @SessionID AND Status IN (0, 1)
        )
        AND NOT EXISTS
        (
            SELECT 1
            FROM dbo.MaintenanceSpecialReorganizeQueue
            WHERE SessionID = @SessionID AND Status IN (0, 1)
        )
        BEGIN
            UPDATE dbo.MaintenanceExecution
            SET Status =
                CASE
                    WHEN EXISTS
                    (
                        SELECT 1 FROM dbo.MaintenanceTableTaskQueue
                        WHERE SessionID = @SessionID AND Status = 3
                    )
                    OR EXISTS
                    (
                        SELECT 1 FROM dbo.MaintenanceSpecialReorganizeQueue
                        WHERE SessionID = @SessionID AND Status = 3
                    )
                    THEN 3 ELSE 2
                END,
                CompletedAt = ISNULL(CompletedAt, @Now)
            WHERE SessionID = @SessionID
              AND Status IN (0, 1, 4);
        END;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

PRINT N'dbo.usp_MaintenanceTryFinalizeV21 created.';
GO
