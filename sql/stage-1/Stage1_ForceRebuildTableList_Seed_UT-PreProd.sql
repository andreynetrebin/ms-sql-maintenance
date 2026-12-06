/*
    Конфигурация таблиц со специальным правилом REBUILD.
    База: ForReglament_UT

    Для перечисленных таблиц REBUILD предлагается при фрагментации строго > 15%,
    независимо от минимального размера индекса.
    Этот файл можно запускать повторно: существующие записи не дублируются
    и их IsActive/Description не перезаписываются.
*/

USE [ForReglament_UT];
GO

IF OBJECT_ID(N'dbo.TableListForForceRebuild', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.TableListForForceRebuild
    (
        SchemaName SYSNAME NOT NULL,
        TableName SYSNAME NOT NULL,
        IsActive BIT NOT NULL
            CONSTRAINT DF_TableListForForceRebuild_IsActive DEFAULT (1),
        Description NVARCHAR(500) NULL,
        CreatedAt DATETIME2(0) NOT NULL
            CONSTRAINT DF_TableListForForceRebuild_CreatedAt DEFAULT (SYSDATETIME()),
        CONSTRAINT PK_TableListForForceRebuild
            PRIMARY KEY CLUSTERED (SchemaName, TableName)
    );
END;
GO

INSERT INTO dbo.TableListForForceRebuild (SchemaName, TableName, Description)
SELECT v.SchemaName, v.TableName, v.Description
FROM
(
    VALUES
        (N'dbo', N'_InfoRg45052', N'Исходный список специального REBUILD'),
        (N'dbo', N'_InfoRg41838', N'Исходный список специального REBUILD'),
        (N'dbo', N'_InfoRg44984', N'Исходный список специального REBUILD'),
        (N'dbo', N'_InfoRg45789', N'Исходный список специального REBUILD'),
        (N'dbo', N'_InfoRg46006', N'Исходный список специального REBUILD'),
        (N'dbo', N'_InfoRg28712', N'Исходный список специального REBUILD'),
        (N'dbo', N'_InfoRg20744', N'Исходный список специального REBUILD')
) AS v(SchemaName, TableName, Description)
WHERE NOT EXISTS
(
    SELECT 1
    FROM dbo.TableListForForceRebuild AS dst
    WHERE dst.SchemaName = v.SchemaName
      AND dst.TableName = v.TableName
);
GO

SELECT SchemaName, TableName, IsActive, Description, CreatedAt
FROM dbo.TableListForForceRebuild
ORDER BY SchemaName, TableName;
GO
