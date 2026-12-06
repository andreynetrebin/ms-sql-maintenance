/*
    STAGE 2 CONFIGURATION UPDATE
    SQL Server 2014 / Standard Edition
    Service database: ForReglament_UT

    Applies to an already-created Stage 2 schema:
      - 8 workers
      - maximum 3 concurrent REBUILD operations

    Queue builder separately filters statistics to FULLSCAN only.
    No maintenance operation is started by this script.
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

USE [ForReglament_UT];
GO

BEGIN TRY
    BEGIN TRANSACTION;

    IF OBJECT_ID(N'dbo.MaintenanceExecutionConfig', N'U') IS NULL
        THROW 51101, N'MaintenanceExecutionConfig не найдена. Сначала установите Stage 2 schema.', 1;

    IF OBJECT_ID(N'dbo.MaintenanceExecution', N'U') IS NULL
        THROW 51102, N'MaintenanceExecution не найдена. Сначала установите Stage 2 schema.', 1;

    /* Расширяем допустимый предел параллельных REBUILD с 2 до 3. */
    IF EXISTS
    (
        SELECT 1
        FROM sys.check_constraints
        WHERE parent_object_id = OBJECT_ID(N'dbo.MaintenanceExecutionConfig')
          AND name = N'CK_MaintenanceExecutionConfig_MaxConcurrentRebuild'
    )
        ALTER TABLE dbo.MaintenanceExecutionConfig
            DROP CONSTRAINT CK_MaintenanceExecutionConfig_MaxConcurrentRebuild;

    ALTER TABLE dbo.MaintenanceExecutionConfig
        WITH CHECK ADD CONSTRAINT CK_MaintenanceExecutionConfig_MaxConcurrentRebuild
        CHECK (MaxConcurrentRebuild BETWEEN 1 AND 3);

    IF EXISTS
    (
        SELECT 1
        FROM sys.check_constraints
        WHERE parent_object_id = OBJECT_ID(N'dbo.MaintenanceExecution')
          AND name = N'CK_MaintenanceExecution_RebuildLimit'
    )
        ALTER TABLE dbo.MaintenanceExecution
            DROP CONSTRAINT CK_MaintenanceExecution_RebuildLimit;

    ALTER TABLE dbo.MaintenanceExecution
        WITH CHECK ADD CONSTRAINT CK_MaintenanceExecution_RebuildLimit
        CHECK (MaxConcurrentRebuild BETWEEN 1 AND 3);

    UPDATE dbo.MaintenanceExecutionConfig
    SET
        WorkersCount = 8,
        MaxConcurrentRebuild = 3,
        UpdatedAt = SYSDATETIME()
    WHERE ConfigID = 1;

    IF @@ROWCOUNT = 0
        THROW 51103, N'Не найдена строка ConfigID = 1 в MaintenanceExecutionConfig.', 1;

    COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0
        ROLLBACK TRANSACTION;
    THROW;
END CATCH;
GO

SELECT
    ConfigID,
    WorkersCount,
    MaxConcurrentRebuild,
    ReserveSeconds,
    StartupOverheadSeconds,
    RebuildMBPerMinute,
    ReorganizeMBPerMinute,
    StatsFullscanMBPerMinute,
    StatsSampleMBPerMinute,
    UpdatedAt
FROM dbo.MaintenanceExecutionConfig
WHERE ConfigID = 1;
GO

PRINT N'Конфигурация Stage 2 обновлена: 8 workers, максимум 3 REBUILD.';
PRINT N'Исполнение обслуживания не запускалось.';
GO
