/*
    STAGE 2 V2 — TABLE-AFFINITY QUEUE SCHEMA
    SQL Server 2014 / Standard Edition
    Service database: ForReglament_UT

    This is additive. Legacy MaintenanceTaskQueue and usp_MaintenanceWorker
    are intentionally preserved for history and rollback.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO
USE [ForReglament_UT];
GO

/* Parallelism policy: table size in MB selects MAXDOP.
   A global MAXDOP budget prevents 8 workers x MAXDOP 8 oversubscription. */
IF COL_LENGTH(N'dbo.MaintenanceExecutionConfig', N'StatsColumnsFullscanMBPerMinute') IS NULL
    ALTER TABLE dbo.MaintenanceExecutionConfig ADD
        StatsColumnsFullscanMBPerMinute DECIMAL(12,2) NOT NULL
            CONSTRAINT DF_MEC_StatsColumnsFullscanMBPerMinute DEFAULT (500);
GO

IF COL_LENGTH(N'dbo.MaintenanceExecutionConfig', N'MaxDop1MaxMB') IS NULL
    ALTER TABLE dbo.MaintenanceExecutionConfig ADD
        MaxDop1MaxMB DECIMAL(19,2) NOT NULL
            CONSTRAINT DF_MEC_MaxDop1MaxMB DEFAULT (1024),
        MaxDop2MaxMB DECIMAL(19,2) NOT NULL
            CONSTRAINT DF_MEC_MaxDop2MaxMB DEFAULT (10240),
        MaxDop4MaxMB DECIMAL(19,2) NOT NULL
            CONSTRAINT DF_MEC_MaxDop4MaxMB DEFAULT (51200),
        MaxDop8Value TINYINT NOT NULL
            CONSTRAINT DF_MEC_MaxDop8Value DEFAULT (8),
        MaxParallelDopBudget INT NOT NULL
            CONSTRAINT DF_MEC_MaxParallelDopBudget DEFAULT (48);
GO

IF NOT EXISTS
(
    SELECT 1 FROM sys.check_constraints
    WHERE parent_object_id = OBJECT_ID(N'dbo.MaintenanceExecutionConfig')
      AND name = N'CK_MEC_MaxDopPolicy'
)
    ALTER TABLE dbo.MaintenanceExecutionConfig WITH CHECK
    ADD CONSTRAINT CK_MEC_MaxDopPolicy CHECK
    (
        MaxDop1MaxMB > 0
        AND MaxDop2MaxMB > MaxDop1MaxMB
        AND MaxDop4MaxMB > MaxDop2MaxMB
        AND MaxDop8Value IN (1, 2, 4, 8)
        AND MaxParallelDopBudget BETWEEN 8 AND 64
        AND MaxDop8Value <= MaxParallelDopBudget
    );
GO

/* Snapshot the parallelism budget per execution; config changes won't alter a running session. */
IF COL_LENGTH(N'dbo.MaintenanceExecution', N'MaxParallelDopBudget') IS NULL
    ALTER TABLE dbo.MaintenanceExecution
    ADD MaxParallelDopBudget INT NOT NULL
        CONSTRAINT DF_ME_MaxParallelDopBudget DEFAULT (8);
GO

/* One row per table and maintenance session. */
IF OBJECT_ID(N'dbo.MaintenanceTableQueue', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.MaintenanceTableQueue
    (
        TableQueueID BIGINT IDENTITY(1,1) NOT NULL
            CONSTRAINT PK_MaintenanceTableQueue PRIMARY KEY CLUSTERED,
        SessionID UNIQUEIDENTIFIER NOT NULL,
        ObjectID INT NOT NULL,
        SchemaName SYSNAME NOT NULL,
        TableName SYSNAME NOT NULL,
        TableSizeMB DECIMAL(19,2) NOT NULL,
        MaxDOP TINYINT NOT NULL,
        EstimatedDurationSeconds INT NOT NULL,
        Status TINYINT NOT NULL
            CONSTRAINT DF_MaintenanceTableQueue_Status DEFAULT (0),
        WorkerID NVARCHAR(128) NULL,
        WorkerSPID SMALLINT NULL,
        CreatedAt DATETIME2(0) NOT NULL
            CONSTRAINT DF_MaintenanceTableQueue_CreatedAt DEFAULT (SYSDATETIME()),
        StartedAt DATETIME2(0) NULL,
        CompletedAt DATETIME2(0) NULL,
        ActualDurationSeconds INT NULL,
        ErrorCount INT NOT NULL
            CONSTRAINT DF_MaintenanceTableQueue_ErrorCount DEFAULT (0),
        ErrorMessage NVARCHAR(4000) NULL,
        SkipReason NVARCHAR(1000) NULL,

        CONSTRAINT FK_MaintenanceTableQueue_Execution
            FOREIGN KEY (SessionID)
            REFERENCES dbo.MaintenanceExecution(SessionID),
        CONSTRAINT UQ_MaintenanceTableQueue_Session_Object
            UNIQUE (SessionID, ObjectID),
        CONSTRAINT CK_MaintenanceTableQueue_Status
            CHECK (Status BETWEEN 0 AND 4),
        CONSTRAINT CK_MaintenanceTableQueue_Size
            CHECK (TableSizeMB >= 0),
        CONSTRAINT CK_MaintenanceTableQueue_MaxDOP
            CHECK (MaxDOP IN (1, 2, 4, 8)),
        CONSTRAINT CK_MaintenanceTableQueue_Duration
            CHECK (EstimatedDurationSeconds >= 0)
    );

    CREATE INDEX IX_MaintenanceTableQueue_Claim
        ON dbo.MaintenanceTableQueue
           (SessionID, Status, EstimatedDurationSeconds DESC, TableQueueID)
        INCLUDE (ObjectID, MaxDOP, TableSizeMB);

    CREATE INDEX IX_MaintenanceTableQueue_Worker
        ON dbo.MaintenanceTableQueue
           (SessionID, WorkerID, Status)
        INCLUDE (ObjectID, StartedAt, CompletedAt);
END;
GO

/* Ordered operations belonging to exactly one table. */
IF OBJECT_ID(N'dbo.MaintenanceTableTaskQueue', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.MaintenanceTableTaskQueue
    (
        TableTaskID BIGINT IDENTITY(1,1) NOT NULL
            CONSTRAINT PK_MaintenanceTableTaskQueue PRIMARY KEY CLUSTERED,
        TableQueueID BIGINT NOT NULL,
        SessionID UNIQUEIDENTIFIER NOT NULL,
        TaskOrder TINYINT NOT NULL,
        TaskType VARCHAR(20) NOT NULL,
        Status TINYINT NOT NULL
            CONSTRAINT DF_MaintenanceTableTaskQueue_Status DEFAULT (0),
        ObjectID INT NOT NULL,
        IndexID INT NULL,
        StatsID INT NULL,
        IsForced BIT NOT NULL CONSTRAINT DF_MaintenanceTableTaskQueue_IsForced DEFAULT (0),
        SchemaName SYSNAME NOT NULL,
        TableName SYSNAME NOT NULL,
        IndexName SYSNAME NULL,
        StatsName SYSNAME NULL,
        EstimatedWorkMB DECIMAL(19,2) NOT NULL,
        EstimatedDurationSeconds INT NOT NULL,
        MaxDOP TINYINT NOT NULL,
        WorkerID NVARCHAR(128) NULL,
        WorkerSPID SMALLINT NULL,
        CreatedAt DATETIME2(0) NOT NULL
            CONSTRAINT DF_MaintenanceTableTaskQueue_CreatedAt DEFAULT (SYSDATETIME()),
        StartedAt DATETIME2(0) NULL,
        CompletedAt DATETIME2(0) NULL,
        ActualDurationSeconds INT NULL,
        ErrorNumber INT NULL,
        ErrorMessage NVARCHAR(4000) NULL,
        SkipReason NVARCHAR(1000) NULL,

        CONSTRAINT FK_MaintenanceTableTaskQueue_Table
            FOREIGN KEY (TableQueueID)
            REFERENCES dbo.MaintenanceTableQueue(TableQueueID),
        CONSTRAINT FK_MaintenanceTableTaskQueue_Execution
            FOREIGN KEY (SessionID)
            REFERENCES dbo.MaintenanceExecution(SessionID),
        CONSTRAINT CK_MaintenanceTableTaskQueue_Order
            CHECK (TaskOrder IN (1, 2, 3)),
        CONSTRAINT CK_MaintenanceTableTaskQueue_Type
            CHECK
            (
                (TaskOrder = 1 AND TaskType = 'REBUILD')
                OR (TaskOrder = 2 AND TaskType = 'REORGANIZE')
                OR (TaskOrder = 3 AND TaskType = 'UPDATE_STATS')
            ),
        CONSTRAINT CK_MaintenanceTableTaskQueue_Status
            CHECK (Status BETWEEN 0 AND 4),
        CONSTRAINT CK_MaintenanceTableTaskQueue_Dop
            CHECK (MaxDOP IN (1, 2, 4, 8)),
        CONSTRAINT CK_MaintenanceTableTaskQueue_Work
            CHECK (EstimatedWorkMB >= 0 AND EstimatedDurationSeconds >= 0),
        CONSTRAINT CK_MaintenanceTableTaskQueue_Keys
            CHECK
            (
                (TaskType IN ('REBUILD', 'REORGANIZE')
                    AND IndexID IS NOT NULL AND StatsID IS NULL
                    AND IndexName IS NOT NULL)
                OR
                (TaskType = 'UPDATE_STATS'
                    AND StatsID IS NOT NULL AND StatsName IS NOT NULL)
            )
    );

    CREATE INDEX IX_MaintenanceTableTaskQueue_TableOrder
        ON dbo.MaintenanceTableTaskQueue
           (TableQueueID, Status, TaskOrder, TableTaskID)
        INCLUDE (TaskType, MaxDOP, EstimatedDurationSeconds);

    CREATE INDEX IX_MaintenanceTableTaskQueue_ActiveDop
        ON dbo.MaintenanceTableTaskQueue
           (SessionID, Status, MaxDOP)
        INCLUDE (TaskType, TableQueueID);
END;
GO

IF COL_LENGTH(N'dbo.MaintenanceTableTaskQueue', N'IsForced') IS NULL
    ALTER TABLE dbo.MaintenanceTableTaskQueue
        ADD IsForced BIT NOT NULL
            CONSTRAINT DF_MaintenanceTableTaskQueue_IsForced_Migration DEFAULT (0);
GO

/* Allow one grouped column-statistics task: both StatsID and StatsName are NULL.
   Individual index-statistics tasks continue to require both values. */
IF EXISTS
(
    SELECT 1
    FROM sys.check_constraints
    WHERE parent_object_id = OBJECT_ID(N'dbo.MaintenanceTableTaskQueue')
      AND name = N'CK_MaintenanceTableTaskQueue_Keys'
)
    ALTER TABLE dbo.MaintenanceTableTaskQueue
        DROP CONSTRAINT CK_MaintenanceTableTaskQueue_Keys;
GO

ALTER TABLE dbo.MaintenanceTableTaskQueue WITH CHECK
ADD CONSTRAINT CK_MaintenanceTableTaskQueue_Keys CHECK
(
    (TaskType IN ('REBUILD', 'REORGANIZE')
        AND IndexID IS NOT NULL AND StatsID IS NULL
        AND IndexName IS NOT NULL)
    OR
    (TaskType = 'UPDATE_STATS'
        AND
        (
            (StatsID IS NOT NULL AND StatsName IS NOT NULL)
            OR
            (StatsID IS NULL AND StatsName IS NULL AND IndexID IS NULL)
        )
    )
);
GO

PRINT N'Stage 2 V2 schema installed. Legacy queue and worker were not changed.';
GO
