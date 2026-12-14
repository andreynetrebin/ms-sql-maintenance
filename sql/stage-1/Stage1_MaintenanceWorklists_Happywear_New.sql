/*
    ЭТАП 1. ФОРМИРОВАНИЕ СПИСКОВ ОБСЛУЖИВАНИЯ SQL SERVER
    Целевая БД: Happywear_New
    Служебная БД: ForReglament_UT
    Совместимость: SQL Server 2014

    Только формирование планов. ALTER INDEX и UPDATE STATISTICS не выполняются.

    Статусы MaintenanceSession:
      1 = выполняется
      2 = завершена (результат определяется по ErrorNumber)
    Ошибка дополнительно фиксируется в ErrorNumber / ErrorMessage.

    Старые записи и строки worklist не удаляются.
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

/*===========================================================================
  1. СЛУЖЕБНЫЕ ТАБЛИЦЫ И СОВМЕСТИМОСТЬ С ИХ ФАКТИЧЕСКОЙ СХЕМОЙ
===========================================================================*/
USE [ForReglament_UT];
GO

/* Список таблиц со специальным правилом REBUILD.
   Состав списка хранится в ForReglament_UT и не зашит в алгоритм. */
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

/* Idempotent seed: production Force REBUILD tables.
   Existing rows and operator-controlled IsActive values are preserved. */
INSERT INTO dbo.TableListForForceRebuild
    (SchemaName, TableName, IsActive, Description)
SELECT v.SchemaName, v.TableName, 1, v.Description
FROM
(
    VALUES
      (N'dbo', N'_InfoRg45052', N'РегистрСведений.HW_ПлатноеХранениеТовара'),
      (N'dbo', N'_InfoRg41838', N'РегистрСведений.HW_СтатусыЗаказовОзонFBO'),
      (N'dbo', N'_InfoRg44984', N'РегистрСведений.HW_КомментарииНаМП'),
      (N'dbo', N'_InfoRg45789', N'РегистрСведений.HW_ДанныеЛокализацииПоМП'),
      (N'dbo', N'_InfoRg46006', N'РегистрСведений.HW_ЦеныМП'),
      (N'dbo', N'_InfoRg28712', N'РегистрСведений.ЗамерыВремени'),
      (N'dbo', N'_InfoRg20744', N'РегистрСведений.СуммыДокументовВВалютеРегл'),
      (N'dbo', N'_InfoRg44735', N'РегистрСведений.HW_ВозвратыТоваровМаркетплейсов'),
      (N'dbo', N'_InfoRg43868', N'РегистрСведений.HW_ЗаказыWB'),
      (N'dbo', N'_InfoRg45213', N'РегистрСведений.HW_ДанныеПоставкиМП')
) AS v(SchemaName, TableName, Description)
WHERE NOT EXISTS
(
    SELECT 1
    FROM dbo.TableListForForceRebuild AS r
    WHERE r.SchemaName = v.SchemaName
      AND r.TableName = v.TableName
);
GO

/* Force RUNSTAT list: all statistics (column and index) are updated every run. */
IF OBJECT_ID(N'dbo.TableListForForceRunStats', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.TableListForForceRunStats
    (
        SchemaName SYSNAME NOT NULL,
        TableName SYSNAME NOT NULL,
        IsActive BIT NOT NULL
            CONSTRAINT DF_TableListForForceRunStats_IsActive DEFAULT (1),
        Description NVARCHAR(500) NULL,
        CreatedAt DATETIME2(0) NOT NULL
            CONSTRAINT DF_TableListForForceRunStats_CreatedAt DEFAULT (SYSDATETIME()),
        CONSTRAINT PK_TableListForForceRunStats
            PRIMARY KEY CLUSTERED (SchemaName, TableName)
    );
END;
GO

/* Idempotent seed: preserve the active flag and operator metadata of existing rows. */
INSERT INTO dbo.TableListForForceRunStats
    (SchemaName, TableName, IsActive, Description)
SELECT v.SchemaName, v.TableName, 1, v.Description
FROM
(
    VALUES
      (N'dbo', N'_AccumRg23032', N'Force RUNSTAT: all table statistics'),
      (N'dbo', N'_Document363', N'Force RUNSTAT: all table statistics'),
      (N'dbo', N'_Document44776', N'Force RUNSTAT: all table statistics'),
      (N'dbo', N'_Reference169X1', N'Force RUNSTAT: all table statistics')
) AS v(SchemaName, TableName, Description)
WHERE NOT EXISTS
(
    SELECT 1
    FROM dbo.TableListForForceRunStats AS r
    WHERE r.SchemaName = v.SchemaName
      AND r.TableName = v.TableName
);
GO

IF OBJECT_ID(N'dbo.MaintenanceSession', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.MaintenanceSession
    (
        SessionID UNIQUEIDENTIFIER NOT NULL
            CONSTRAINT PK_MaintenanceSession PRIMARY KEY
            CONSTRAINT DF_MaintenanceSession_SessionID DEFAULT NEWID(),
        TargetDatabase SYSNAME NOT NULL,
        StartedAt DATETIME2(0) NOT NULL
            CONSTRAINT DF_MaintenanceSession_StartedAt DEFAULT SYSDATETIME(),
        CompletedAt DATETIME2(0) NULL,
        Status TINYINT NOT NULL,
        FragReorganize DECIMAL(9,2) NOT NULL,
        FragRebuild DECIMAL(9,2) NOT NULL,
        MinIndexPages BIGINT NOT NULL,
        MinSamplePct DECIMAL(9,2) NOT NULL,
        ErrorNumber INT NULL,
        ErrorMessage NVARCHAR(4000) NULL,
        WindowStartTime TIME(0) NULL,
        WindowEndTime TIME(0) NULL,
        ReorganizeThreshold DECIMAL(9,4) NULL,
        RebuildThreshold DECIMAL(9,4) NULL,
        MinIndexPageCount BIGINT NULL,
        MinStatsSamplePercent DECIMAL(9,4) NULL,
        StatsModificationPct DECIMAL(9,4) NULL,
        SmallTableRows BIGINT NULL,
        FormulaMultiplier BIGINT NULL
    );
END;
GO

IF OBJECT_ID(N'dbo.IndexWorklist', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.IndexWorklist
    (
        SessionID UNIQUEIDENTIFIER NOT NULL,
        ObjectID INT NOT NULL,
        IndexID INT NOT NULL,
        SchemaName SYSNAME NOT NULL,
        TableName SYSNAME NOT NULL,
        IndexName SYSNAME NOT NULL,
        IndexType NVARCHAR(60) NOT NULL,
        TableRows BIGINT NOT NULL,
        PartitionCount INT NOT NULL,
        PageCount BIGINT NULL,
        SizeMB DECIMAL(19,2) NULL,
        AvgFragmentation DECIMAL(9,4) NULL,
        AvgPageSpaceUsed DECIMAL(9,4) NULL,
        AllowPageLocks BIT NOT NULL,
        IsDisabled BIT NOT NULL,
        IsHypothetical BIT NOT NULL,
        ProposedAction VARCHAR(20) NOT NULL,
        DecisionReason NVARCHAR(500) NOT NULL,
        CreatedAt DATETIME2(0) NOT NULL
            CONSTRAINT DF_IndexWorklist_CreatedAt DEFAULT SYSDATETIME(),
        CONSTRAINT PK_IndexWorklist PRIMARY KEY CLUSTERED
            (SessionID, ObjectID, IndexID)
    );
    CREATE INDEX IX_IndexWorklist_Session_Action
        ON dbo.IndexWorklist(SessionID, ProposedAction);
END;
GO

IF OBJECT_ID(N'dbo.StatsWorklist', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.StatsWorklist
    (
        SessionID UNIQUEIDENTIFIER NOT NULL,
        ObjectID INT NOT NULL,
        StatsID INT NOT NULL,
        SchemaName SYSNAME NOT NULL,
        TableName SYSNAME NOT NULL,
        StatsName SYSNAME NOT NULL,
        IsIndexStatistics BIT NOT NULL,
        IsAutoCreated BIT NOT NULL,
        IsUserCreated BIT NOT NULL,
        HasFilter BIT NOT NULL,
        IsIncremental BIT NOT NULL,
        NoRecompute BIT NOT NULL,
        TableRows BIGINT NOT NULL,
        StatsRows BIGINT NULL,
        RowsSampled BIGINT NULL,
        ModificationCounter BIGINT NULL,
        LastUpdated DATETIME NULL,
        SamplePercent DECIMAL(9,4) NULL,
        PercentRowsModified DECIMAL(19,4) NULL,
        FormulaThreshold FLOAT NULL,
        IsForced BIT NOT NULL CONSTRAINT DF_StatsWorklist_IsForced DEFAULT (0),
        ProposedAction VARCHAR(20) NOT NULL,
        DecisionReason NVARCHAR(500) NOT NULL,
        CreatedAt DATETIME2(0) NOT NULL
            CONSTRAINT DF_StatsWorklist_CreatedAt DEFAULT SYSDATETIME(),
        IndexID INT NULL,
        ScanMode VARCHAR(20) NOT NULL
            CONSTRAINT DF_StatsWorklist_ScanMode DEFAULT ('FULLSCAN'),
        SamplePercentToUse DECIMAL(9,4) NULL,
        CONSTRAINT PK_StatsWorklist PRIMARY KEY CLUSTERED
            (SessionID, ObjectID, StatsID)
    );
    CREATE INDEX IX_StatsWorklist_Session_Action
        ON dbo.StatsWorklist(SessionID, ProposedAction);
END;
GO

/* Добавляем только отсутствующие параметры сессии. */
IF COL_LENGTH(N'dbo.MaintenanceSession', N'WindowStartTime') IS NULL
    ALTER TABLE dbo.MaintenanceSession ADD WindowStartTime TIME(0) NULL;
IF COL_LENGTH(N'dbo.MaintenanceSession', N'WindowEndTime') IS NULL
    ALTER TABLE dbo.MaintenanceSession ADD WindowEndTime TIME(0) NULL;
IF COL_LENGTH(N'dbo.MaintenanceSession', N'ReorganizeThreshold') IS NULL
    ALTER TABLE dbo.MaintenanceSession ADD ReorganizeThreshold DECIMAL(9,4) NULL;
IF COL_LENGTH(N'dbo.MaintenanceSession', N'RebuildThreshold') IS NULL
    ALTER TABLE dbo.MaintenanceSession ADD RebuildThreshold DECIMAL(9,4) NULL;
IF COL_LENGTH(N'dbo.MaintenanceSession', N'MinIndexPageCount') IS NULL
    ALTER TABLE dbo.MaintenanceSession ADD MinIndexPageCount BIGINT NULL;
IF COL_LENGTH(N'dbo.MaintenanceSession', N'MinStatsSamplePercent') IS NULL
    ALTER TABLE dbo.MaintenanceSession ADD MinStatsSamplePercent DECIMAL(9,4) NULL;
IF COL_LENGTH(N'dbo.MaintenanceSession', N'StatsModificationPct') IS NULL
    ALTER TABLE dbo.MaintenanceSession ADD StatsModificationPct DECIMAL(9,4) NULL;
IF COL_LENGTH(N'dbo.MaintenanceSession', N'SmallTableRows') IS NULL
    ALTER TABLE dbo.MaintenanceSession ADD SmallTableRows BIGINT NULL;
IF COL_LENGTH(N'dbo.MaintenanceSession', N'FormulaMultiplier') IS NULL
    ALTER TABLE dbo.MaintenanceSession ADD FormulaMultiplier BIGINT NULL;
GO

/* StatsWorklist: поля, появившиеся в последующих версиях этапа 1. */
IF COL_LENGTH(N'dbo.StatsWorklist', N'IndexID') IS NULL
    ALTER TABLE dbo.StatsWorklist ADD IndexID INT NULL;
IF COL_LENGTH(N'dbo.StatsWorklist', N'ScanMode') IS NULL
    ALTER TABLE dbo.StatsWorklist ADD ScanMode VARCHAR(20) NOT NULL
        CONSTRAINT DF_StatsWorklist_ScanMode_Migration DEFAULT ('FULLSCAN');
IF COL_LENGTH(N'dbo.StatsWorklist', N'SamplePercentToUse') IS NULL
    ALTER TABLE dbo.StatsWorklist ADD SamplePercentToUse DECIMAL(9,4) NULL;
IF COL_LENGTH(N'dbo.StatsWorklist', N'IsForced') IS NULL
    ALTER TABLE dbo.StatsWorklist ADD IsForced BIT NOT NULL
        CONSTRAINT DF_StatsWorklist_IsForced_Migration DEFAULT (0);
IF COL_LENGTH(N'dbo.StatsWorklist', N'PercentRowsModified') IS NULL
    ALTER TABLE dbo.StatsWorklist ADD PercentRowsModified DECIMAL(19,4) NULL;
GO

/* В существующей таблице FormulaThreshold должен быть FLOAT. */
IF EXISTS
(
    SELECT 1
    FROM sys.columns c
    WHERE c.object_id = OBJECT_ID(N'dbo.StatsWorklist')
      AND c.name = N'FormulaThreshold'
      AND TYPE_NAME(c.user_type_id) <> N'float'
)
BEGIN
    ALTER TABLE dbo.StatsWorklist ALTER COLUMN FormulaThreshold FLOAT NULL;
END;
GO

/* PercentRowsModified хранит проценты выше 100; точность — DECIMAL(19,4). */
IF EXISTS
(
    SELECT 1
    FROM sys.columns c
    WHERE c.object_id = OBJECT_ID(N'dbo.StatsWorklist')
      AND c.name = N'PercentRowsModified'
      AND (TYPE_NAME(c.user_type_id) <> N'decimal'
           OR c.precision <> 19 OR c.scale <> 4)
)
BEGIN
    ALTER TABLE dbo.StatsWorklist
        ALTER COLUMN PercentRowsModified DECIMAL(19,4) NULL;
END;
GO

/* Контроль критически важных типов и обязательных legacy-колонок. */
IF EXISTS
(
    SELECT 1
    FROM sys.columns c
    WHERE c.object_id = OBJECT_ID(N'dbo.MaintenanceSession')
      AND c.name = N'SessionID'
      AND TYPE_NAME(c.user_type_id) <> N'uniqueidentifier'
)
    THROW 50001, N'MaintenanceSession.SessionID должен иметь тип UNIQUEIDENTIFIER.', 1;

IF EXISTS
(
    SELECT 1
    FROM sys.columns c
    WHERE c.object_id = OBJECT_ID(N'dbo.MaintenanceSession')
      AND c.name = N'Status'
      AND TYPE_NAME(c.user_type_id) <> N'tinyint'
)
    THROW 50002, N'MaintenanceSession.Status должен иметь тип TINYINT.', 1;

IF EXISTS
(
    SELECT 1
    FROM sys.columns c
    WHERE c.object_id IN
        (OBJECT_ID(N'dbo.IndexWorklist'), OBJECT_ID(N'dbo.StatsWorklist'))
      AND c.name = N'SessionID'
      AND TYPE_NAME(c.user_type_id) <> N'uniqueidentifier'
)
    THROW 50003, N'SessionID в worklist должен иметь тип UNIQUEIDENTIFIER.', 1;

IF COL_LENGTH(N'dbo.MaintenanceSession', N'FragReorganize') IS NULL
 OR COL_LENGTH(N'dbo.MaintenanceSession', N'FragRebuild') IS NULL
 OR COL_LENGTH(N'dbo.MaintenanceSession', N'MinIndexPages') IS NULL
 OR COL_LENGTH(N'dbo.MaintenanceSession', N'MinSamplePct') IS NULL
    THROW 50004, N'В MaintenanceSession отсутствуют обязательные legacy-колонки параметров.', 1;
GO

/*===========================================================================
  2. ПОСТРОЕНИЕ СПИСКОВ В Happywear_New
===========================================================================*/
USE [Happywear_New];
GO

IF OBJECT_ID(N'ForReglament_UT.dbo.MaintenanceSpecialReorganizeRule', N'U') IS NULL
    THROW 50005, N'Не найдена конфигурация MaintenanceSpecialReorganizeRule. Сначала примените sql/config/MaintenanceSpecialReorganizeRule_Seed.sql.', 1;
GO

DECLARE
    @SessionID UNIQUEIDENTIFIER = NEWID(),
    @StartedAt DATETIME2(0) = SYSDATETIME(),
    @Stage NVARCHAR(200) = N'Инициализация',
    @ErrorNumber INT,
    @ErrorMessage NVARCHAR(4000);

DECLARE
    @ReorganizeThreshold DECIMAL(9,4) = 15.0,
    @RebuildThreshold DECIMAL(9,4) = 30.0,
    @MinIndexPageCount BIGINT = 1000,
    @MinStatsSamplePercent DECIMAL(9,4) = 50.0,
    @StatsModificationPct DECIMAL(9,4) = 2.0,
    @SmallTableRows BIGINT = 500,
    @FormulaMultiplier BIGINT = 1000;

BEGIN TRY
    SET @Stage = N'Создание записи MaintenanceSession';

    INSERT INTO [ForReglament_UT].dbo.MaintenanceSession
    (
        SessionID, TargetDatabase, StartedAt, CompletedAt, Status,
        FragReorganize, FragRebuild, MinIndexPages, MinSamplePct,
        WindowStartTime, WindowEndTime,
        ReorganizeThreshold, RebuildThreshold, MinIndexPageCount,
        MinStatsSamplePercent, StatsModificationPct, SmallTableRows,
        FormulaMultiplier, ErrorNumber, ErrorMessage
    )
    VALUES
    (
        @SessionID, DB_NAME(), @StartedAt, NULL, 1,
        @ReorganizeThreshold, @RebuildThreshold,
        @MinIndexPageCount, @MinStatsSamplePercent,
        '21:40', '05:40',
        @ReorganizeThreshold, @RebuildThreshold, @MinIndexPageCount,
        @MinStatsSamplePercent, @StatsModificationPct, @SmallTableRows,
        @FormulaMultiplier, NULL, NULL
    );

    BEGIN TRANSACTION;

    SET @Stage = N'Подсчёт строк таблиц';
    IF OBJECT_ID('tempdb..#ObjectRows') IS NOT NULL DROP TABLE #ObjectRows;

    SELECT
        p.object_id,
        SUM(CONVERT(BIGINT, p.row_count)) AS TableRows,
        COUNT(DISTINCT p.partition_number) AS PartitionCount
    INTO #ObjectRows
    FROM sys.dm_db_partition_stats AS p
    INNER JOIN sys.tables AS t ON t.object_id = p.object_id
    WHERE p.index_id IN (0, 1)
    GROUP BY p.object_id;

    SET @Stage = N'Сбор физической статистики индексов';
    IF OBJECT_ID('tempdb..#IndexPhysical') IS NOT NULL DROP TABLE #IndexPhysical;

    SELECT
        ips.object_id,
        ips.index_id,
        SUM(CONVERT(BIGINT, ips.page_count)) AS PageCount,
        CONVERT(DECIMAL(9,4),
            SUM(CONVERT(FLOAT, ips.avg_fragmentation_in_percent)
                * CONVERT(FLOAT, ips.page_count))
            / NULLIF(SUM(CONVERT(FLOAT, ips.page_count)), 0.0)
        ) AS AvgFragmentation,
        CONVERT(DECIMAL(9,4),
            SUM(CONVERT(FLOAT, ips.avg_page_space_used_in_percent)
                * CONVERT(FLOAT, ips.page_count))
            / NULLIF(SUM(CONVERT(FLOAT, ips.page_count)), 0.0)
        ) AS AvgPageSpaceUsed
    INTO #IndexPhysical
    FROM sys.dm_db_index_physical_stats(DB_ID(), NULL, NULL, NULL, 'LIMITED') AS ips
    INNER JOIN sys.tables AS t ON t.object_id = ips.object_id
    WHERE ips.index_level = 0
      AND ips.alloc_unit_type_desc = 'IN_ROW_DATA'
      AND ips.index_id > 0
      AND ips.page_count > 0
      AND ips.avg_fragmentation_in_percent IS NOT NULL
    GROUP BY ips.object_id, ips.index_id;

    SET @Stage = N'Заполнение IndexWorklist';
    INSERT INTO [ForReglament_UT].dbo.IndexWorklist
    (
        SessionID, ObjectID, IndexID, SchemaName, TableName, IndexName,
        IndexType, TableRows, PartitionCount, PageCount, SizeMB,
        AvgFragmentation, AvgPageSpaceUsed, AllowPageLocks,
        IsDisabled, IsHypothetical, ProposedAction, DecisionReason
    )
    SELECT
        @SessionID,
        i.object_id,
        i.index_id,
        s.name,
        t.name,
        i.name,
        i.type_desc,
        ISNULL(r.TableRows, 0),
        ISNULL(r.PartitionCount, 0),
        ISNULL(p.PageCount, 0),
        CONVERT(DECIMAL(19,2),
            CONVERT(FLOAT, ISNULL(p.PageCount, 0)) * 8.0 / 1024.0),
        p.AvgFragmentation,
        p.AvgPageSpaceUsed,
        i.allow_page_locks,
        i.is_disabled,
        i.is_hypothetical,
        CASE
            WHEN i.is_disabled = 1 OR i.is_hypothetical = 1 THEN 'SKIP'
            WHEN sr.TableName IS NOT NULL THEN 'SKIP'
            /* Force REBUILD сохраняет стандартный минимум 1000 страниц,
               но использует отдельный порог фрагментации строго > 15%. */
            WHEN fr.TableName IS NOT NULL
                 AND ISNULL(p.PageCount, 0) >= @MinIndexPageCount
                 AND p.AvgFragmentation > 15.0
                THEN 'REBUILD'
            WHEN fr.TableName IS NOT NULL
                THEN 'SKIP'
            WHEN ISNULL(p.PageCount, 0) < @MinIndexPageCount THEN 'SKIP'
            WHEN p.AvgFragmentation >= @RebuildThreshold THEN 'REBUILD'
            WHEN p.AvgFragmentation >= @ReorganizeThreshold THEN 'REORGANIZE'
            ELSE 'SKIP'
        END,
        CASE
            WHEN i.is_disabled = 1 THEN N'Индекс отключён'
            WHEN i.is_hypothetical = 1 THEN N'Гипотетический индекс'
            WHEN sr.TableName IS NOT NULL
                THEN N'Таблица зарезервирована для специального REORGANIZE; стандартные REBUILD/REORGANIZE запрещены'
            WHEN fr.TableName IS NOT NULL
                 AND ISNULL(p.PageCount, 0) < @MinIndexPageCount
                THEN N'Force REBUILD: размер индекса меньше стандартного минимума 1000 страниц'
            WHEN fr.TableName IS NOT NULL AND p.AvgFragmentation > 15.0
                THEN N'Force REBUILD: индекс не менее 1000 страниц, фрагментация строго выше 15%'
            WHEN fr.TableName IS NOT NULL AND p.object_id IS NULL
                THEN N'Force REBUILD: отсутствует физическая статистика индекса'
            WHEN fr.TableName IS NOT NULL
                THEN N'Force REBUILD: фрагментация не выше 15%'
            WHEN ISNULL(p.PageCount, 0) < @MinIndexPageCount
                THEN N'Размер меньше минимального порога 1000 страниц'
            WHEN p.AvgFragmentation >= @RebuildThreshold
                THEN N'Фрагментация достигла порога REBUILD'
            WHEN p.AvgFragmentation >= @ReorganizeThreshold
                THEN N'Фрагментация достигла порога REORGANIZE'
            WHEN p.object_id IS NULL
                THEN N'Нет физической статистики для оценки'
            ELSE N'Фрагментация ниже порога обслуживания'
        END
    FROM sys.indexes AS i
    INNER JOIN sys.tables AS t ON t.object_id = i.object_id
    INNER JOIN sys.schemas AS s ON s.schema_id = t.schema_id
    LEFT JOIN #ObjectRows AS r ON r.object_id = i.object_id
    LEFT JOIN #IndexPhysical AS p
        ON p.object_id = i.object_id AND p.index_id = i.index_id
    LEFT JOIN [ForReglament_UT].dbo.MaintenanceSpecialReorganizeRule AS sr
        ON sr.SchemaName = s.name
       AND sr.TableName = t.name
       AND sr.IsActive = 1
    LEFT JOIN [ForReglament_UT].dbo.TableListForForceRebuild AS fr
        ON fr.SchemaName = s.name
       AND fr.TableName = t.name
       AND fr.IsActive = 1
    WHERE i.index_id > 0
      AND i.type IN (1, 2)
      AND i.name IS NOT NULL
      AND t.name NOT IN (N'_AccumRg22821', N'_InfoRg47009');

    SET @Stage = N'Заполнение StatsWorklist';
    ;WITH StatsData AS
    (
        SELECT
            st.object_id,
            st.stats_id,
            ix.index_id,
            sc.name AS SchemaName,
            tb.name AS TableName,
            st.name AS StatsName,
            CONVERT(BIT, CASE WHEN ix.index_id IS NOT NULL THEN 1 ELSE 0 END)
                AS IsIndexStatistics,
            CONVERT(BIT, CASE WHEN frs.TableName IS NOT NULL THEN 1 ELSE 0 END)
                AS IsForced,
            st.auto_created,
            st.user_created,
            st.has_filter,
            st.is_incremental,
            st.no_recompute,
            ISNULL(orows.TableRows, 0) AS TableRows,
            sp.rows AS StatsRows,
            sp.rows_sampled AS RowsSampled,
            sp.modification_counter AS ModificationCounter,
            sp.last_updated AS LastUpdated,
            CONVERT(DECIMAL(9,4),
                CASE WHEN ISNULL(sp.rows, 0) > 0
                    THEN CONVERT(FLOAT, sp.rows_sampled) * 100.0
                         / NULLIF(CONVERT(FLOAT, sp.rows), 0.0)
                END) AS SamplePercent,
            CONVERT(DECIMAL(19,4),
                CASE WHEN ISNULL(sp.rows, 0) > 0
                    THEN CONVERT(FLOAT, sp.modification_counter) * 100.0
                         / NULLIF(CONVERT(FLOAT, sp.rows), 0.0)
                END) AS PercentRowsModified,
            CASE WHEN ISNULL(orows.TableRows, 0) > 0
                THEN SQRT(CONVERT(FLOAT, @FormulaMultiplier)
                          * CONVERT(FLOAT, orows.TableRows))
                ELSE NULL
            END AS FormulaThreshold
        FROM sys.stats AS st
        INNER JOIN sys.tables AS tb ON tb.object_id = st.object_id
        INNER JOIN sys.schemas AS sc ON sc.schema_id = tb.schema_id
        LEFT JOIN sys.indexes AS ix
            ON ix.object_id = st.object_id
           AND ix.index_id = st.stats_id
           AND ix.index_id > 0
        LEFT JOIN #ObjectRows AS orows ON orows.object_id = st.object_id
        LEFT JOIN [ForReglament_UT].dbo.TableListForForceRunStats AS frs
            ON frs.SchemaName = sc.name
           AND frs.TableName = tb.name
           AND frs.IsActive = 1
        OUTER APPLY sys.dm_db_stats_properties(st.object_id, st.stats_id) AS sp
        WHERE tb.name NOT IN (N'_AccumRg22821', N'_InfoRg47009')
    )
    INSERT INTO [ForReglament_UT].dbo.StatsWorklist
    (
        SessionID, ObjectID, StatsID, IndexID,
        SchemaName, TableName, StatsName,
        IsIndexStatistics, IsAutoCreated, IsUserCreated,
        HasFilter, IsIncremental, NoRecompute,
        TableRows, StatsRows, RowsSampled, ModificationCounter,
        LastUpdated, SamplePercent, PercentRowsModified,
        FormulaThreshold, IsForced, ScanMode, SamplePercentToUse,
        ProposedAction, DecisionReason
    )
    SELECT
        @SessionID, d.object_id, d.stats_id, d.index_id,
        d.SchemaName, d.TableName, d.StatsName,
        d.IsIndexStatistics, d.auto_created, d.user_created,
        d.has_filter, d.is_incremental, d.no_recompute,
        d.TableRows, d.StatsRows, d.RowsSampled, d.ModificationCounter,
        d.LastUpdated, d.SamplePercent, d.PercentRowsModified,
        d.FormulaThreshold, d.IsForced,
        CASE WHEN d.IsForced = 1 OR d.TableRows <= 100000 THEN 'FULLSCAN' ELSE 'SAMPLE' END,
        CASE
            WHEN d.IsForced = 1 OR d.TableRows <= 100000 THEN NULL
            WHEN d.TableRows <= 1000000 THEN 50.0
            ELSE 20.0
        END,
        CASE
            WHEN d.IsForced = 1 THEN 'UPDATE'
            WHEN d.LastUpdated IS NULL AND d.TableRows <= @SmallTableRows
                THEN 'SKIP'
            WHEN d.LastUpdated IS NULL AND d.TableRows > @SmallTableRows
                THEN 'UPDATE'
            WHEN d.TableRows > @SmallTableRows
                 AND d.StatsRows > 0
                 AND d.SamplePercent < @MinStatsSamplePercent
                THEN 'UPDATE'
            WHEN d.StatsRows > 0
                 AND d.PercentRowsModified >= @StatsModificationPct
                THEN 'UPDATE'
            WHEN d.ModificationCounter IS NOT NULL
                 AND d.FormulaThreshold IS NOT NULL
                 AND CONVERT(FLOAT, d.ModificationCounter) >= d.FormulaThreshold
                THEN 'UPDATE'
            ELSE 'SKIP'
        END,
        CASE
            WHEN d.IsForced = 1 THEN N'Force RUNSTAT: обновить все статистики таблицы независимо от критериев отбора'
            WHEN d.LastUpdated IS NULL AND d.TableRows <= @SmallTableRows
                THEN N'Нет LastUpdated, таблица не более 500 строк: пропуск'
            WHEN d.LastUpdated IS NULL AND d.TableRows > @SmallTableRows
                THEN N'Статистика не обновлялась, таблица более 500 строк'
            WHEN d.TableRows > @SmallTableRows
                 AND d.StatsRows > 0
                 AND d.SamplePercent < @MinStatsSamplePercent
                THEN N'Выборка статистики ниже 50%'
            WHEN d.StatsRows > 0
                 AND d.PercentRowsModified >= @StatsModificationPct
                THEN N'Количество модификаций достигло 2% от StatsRows'
            WHEN d.ModificationCounter IS NOT NULL
                 AND d.FormulaThreshold IS NOT NULL
                 AND CONVERT(FLOAT, d.ModificationCounter) >= d.FormulaThreshold
                THEN N'Превышен формульный порог SQRT(1000 * TableRows)'
            WHEN d.LastUpdated IS NULL
                THEN N'Нет данных свойств статистики; требуется диагностика'
            ELSE N'Критерии обновления не выполнены'
        END
    FROM StatsData AS d;

    SET @Stage = N'Фиксация завершения сессии';
    COMMIT TRANSACTION;

    UPDATE [ForReglament_UT].dbo.MaintenanceSession
    SET CompletedAt = SYSDATETIME(),
        Status = 2,
        ErrorNumber = NULL,
        ErrorMessage = NULL
    WHERE SessionID = @SessionID;

    SET @Stage = N'Вывод результатов';
    SELECT *
    FROM [ForReglament_UT].dbo.MaintenanceSession
    WHERE SessionID = @SessionID;

    SELECT ProposedAction, COUNT(*) AS IndexCount,
           SUM(ISNULL(PageCount, 0)) AS TotalPages,
           CONVERT(DECIMAL(19,2), SUM(ISNULL(SizeMB, 0))) AS TotalSizeMB
    FROM [ForReglament_UT].dbo.IndexWorklist
    WHERE SessionID = @SessionID
    GROUP BY ProposedAction
    ORDER BY ProposedAction;

    SELECT ProposedAction, ScanMode, SamplePercentToUse,
           COUNT(*) AS StatsCount
    FROM [ForReglament_UT].dbo.StatsWorklist
    WHERE SessionID = @SessionID
    GROUP BY ProposedAction, ScanMode, SamplePercentToUse
    ORDER BY ProposedAction, ScanMode, SamplePercentToUse;

    SELECT COUNT(*) AS TotalStats,
           SUM(CASE WHEN ProposedAction = 'UPDATE' THEN 1 ELSE 0 END)
               AS UpdateCandidates,
           SUM(CASE WHEN ProposedAction = 'SKIP' THEN 1 ELSE 0 END)
               AS Skipped
    FROM [ForReglament_UT].dbo.StatsWorklist
    WHERE SessionID = @SessionID;

    PRINT N'Этап 1 завершён. SessionID = ' + CONVERT(NVARCHAR(36), @SessionID);
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;

    SET @ErrorNumber = ERROR_NUMBER();
    SET @ErrorMessage = ERROR_MESSAGE();

    IF @SessionID IS NOT NULL
    BEGIN
        UPDATE [ForReglament_UT].dbo.MaintenanceSession
        SET CompletedAt = SYSDATETIME(),
            Status = 2,
            ErrorNumber = @ErrorNumber,
            ErrorMessage = LEFT(
                N'Этап: ' + ISNULL(@Stage, N'не определён')
                + N'. Ошибка: ' + ISNULL(@ErrorMessage, N''),
                4000
            )
        WHERE SessionID = @SessionID;
    END;

    RAISERROR(
        N'Ошибка этапа 1. Этап: %s. Номер %d: %s',
        16, 1, @Stage, @ErrorNumber, @ErrorMessage
    );
END CATCH;
GO