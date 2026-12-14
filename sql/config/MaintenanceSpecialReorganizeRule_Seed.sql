/*
    Configuration for special-table REORGANIZE scheduling.
    SQL Server 2014. Run in ForReglament_UT before Stage 1 and Stage 2 V2.
    Weekday offset: Monday=0, Tuesday=1, ... Friday=4, Saturday=5, Sunday=6.
*/
USE [ForReglament_UT];
GO

IF OBJECT_ID(N'dbo.MaintenanceSpecialReorganizeRule', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.MaintenanceSpecialReorganizeRule
    (
        SchemaName SYSNAME NOT NULL,
        TableName SYSNAME NOT NULL,
        StartWeekdayOffset TINYINT NOT NULL,
        MinPageCount BIGINT NOT NULL
            CONSTRAINT DF_MSRR_MinPageCount DEFAULT (1000),
        MinFragmentationPct DECIMAL(9,4) NOT NULL
            CONSTRAINT DF_MSRR_MinFrag DEFAULT (1.0),
        MaxFragmentationPct DECIMAL(9,4) NOT NULL
            CONSTRAINT DF_MSRR_MaxFrag DEFAULT (30.0),
        IsActive BIT NOT NULL
            CONSTRAINT DF_MSRR_IsActive DEFAULT (1),
        Description NVARCHAR(500) NULL,
        CreatedAt DATETIME2(0) NOT NULL
            CONSTRAINT DF_MSRR_CreatedAt DEFAULT (SYSDATETIME()),
        CONSTRAINT PK_MaintenanceSpecialReorganizeRule
            PRIMARY KEY CLUSTERED (SchemaName, TableName),
        CONSTRAINT CK_MSRR_Weekday CHECK (StartWeekdayOffset BETWEEN 0 AND 6),
        CONSTRAINT CK_MSRR_Pages CHECK (MinPageCount >= 1),
        CONSTRAINT CK_MSRR_Fragmentation CHECK
            (MinFragmentationPct >= 0 AND MaxFragmentationPct <= 100
             AND MinFragmentationPct <= MaxFragmentationPct)
    );
END;
GO

/* Explicit requested schedule change: move _AccumRgTn44629 from Sunday to Saturday. */
UPDATE dbo.MaintenanceSpecialReorganizeRule
SET StartWeekdayOffset = 5,
    Description = N'Saturday maintenance-window start: special REORGANIZE'
WHERE SchemaName = N'dbo'
  AND TableName = N'_AccumRgTn44629'
  AND StartWeekdayOffset <> 5;
GO

/* Idempotent seed: do not overwrite operator changes to existing rows. */
INSERT INTO dbo.MaintenanceSpecialReorganizeRule
(
    SchemaName, TableName, StartWeekdayOffset,
    MinPageCount, MinFragmentationPct, MaxFragmentationPct,
    IsActive, Description
)
SELECT v.SchemaName, v.TableName, v.StartWeekdayOffset,
       1000, 1.0, 30.0, 1, v.Description
FROM
(
    VALUES
      (N'dbo', N'_AccumRg44591', CONVERT(TINYINT, 4),
       N'Friday maintenance-window start: special REORGANIZE'),
      (N'dbo', N'_AccumRgTn44629', CONVERT(TINYINT, 5),
       N'Saturday maintenance-window start: special REORGANIZE')
) AS v(SchemaName, TableName, StartWeekdayOffset, Description)
WHERE NOT EXISTS
(
    SELECT 1
    FROM dbo.MaintenanceSpecialReorganizeRule AS r
    WHERE r.SchemaName = v.SchemaName
      AND r.TableName = v.TableName
);
GO

SELECT SchemaName, TableName, StartWeekdayOffset,
       MinPageCount, MinFragmentationPct, MaxFragmentationPct, IsActive
FROM dbo.MaintenanceSpecialReorganizeRule
ORDER BY StartWeekdayOffset, SchemaName, TableName;
GO
