/*
    Применение предварительных скоростей по результатам калибровки UT-PreProd.
    SQL Server 2014 / ForReglament_UT.

    Значения консервативны и могут быть уточнены после полного тестового запуска.
*/
USE [ForReglament_UT];
GO

UPDATE dbo.MaintenanceExecutionConfig
SET
    WorkersCount = 8,
    MaxConcurrentRebuild = 3,
    ReserveSeconds = 600,
    StartupOverheadSeconds = 60,
    RebuildMBPerMinute = 4000,
    ReorganizeMBPerMinute = 1200,
    StatsFullscanMBPerMinute = 15000,
    StatsSampleMBPerMinute = NULL,
    UpdatedAt = SYSDATETIME()
WHERE ConfigID = 1;

IF @@ROWCOUNT <> 1
    THROW 51201, N'Не найдена единственная строка ConfigID = 1.', 1;

SELECT *
FROM dbo.MaintenanceExecutionConfig
WHERE ConfigID = 1;
GO
