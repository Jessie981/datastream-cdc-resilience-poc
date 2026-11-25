-- =============================================================
-- 02_enable_cdc.sql：開啟 CDC、設定 datastream / monitor 帳號的 DB 權限
-- 執行帳號：sqlserver
-- 可重複執行；情境 G（整個 DB 重建）恢復時也是跑這支
-- =============================================================
SET NOCOUNT ON;
USE pocdb;
GO

-- ---------- 1. DB 層 CDC ----------
-- Cloud SQL 必須用 gcloudsql_cdc_enable_db（地端是 sys.sp_cdc_enable_db）
IF (SELECT is_cdc_enabled FROM sys.databases WHERE name = N'pocdb') = 0
BEGIN
    EXEC msdb.dbo.gcloudsql_cdc_enable_db N'pocdb';
    PRINT 'DB-level CDC enabled';
END
ELSE PRINT 'DB-level CDC already enabled';
GO

-- ---------- 2. Table 層 CDC ----------
IF NOT EXISTS (SELECT 1 FROM sys.tables WHERE object_id = OBJECT_ID(N'dbo.orders') AND is_tracked_by_cdc = 1)
BEGIN
    EXEC sys.sp_cdc_enable_table
        @source_schema = N'dbo',
        @source_name   = N'orders',
        @role_name     = NULL;
    PRINT 'CDC enabled on dbo.orders';
END
ELSE PRINT 'dbo.orders already tracked by CDC';
GO

IF NOT EXISTS (SELECT 1 FROM sys.tables WHERE object_id = OBJECT_ID(N'dbo.heartbeat') AND is_tracked_by_cdc = 1)
BEGIN
    EXEC sys.sp_cdc_enable_table
        @source_schema = N'dbo',
        @source_name   = N'heartbeat',
        @role_name     = NULL;
    PRINT 'CDC enabled on dbo.heartbeat';
END
ELSE PRINT 'dbo.heartbeat already tracked by CDC';
GO

-- ---------- 3. datastream 帳號（Datastream 讀取用） ----------
-- db_owner 讀 CDC，db_denydatawriter 防止誤寫。
IF USER_ID(N'datastream') IS NULL
    CREATE USER datastream FOR LOGIN datastream;
ALTER ROLE db_owner ADD MEMBER datastream;
ALTER ROLE db_denydatawriter ADD MEMBER datastream;
PRINT 'datastream user configured in pocdb';
GO

-- 以下兩項是「自建 SQL Server」（客戶地端）才需要 / 才授權得了的權限。
-- Cloud SQL 的 sqlserver 帳號沒有權限授予（已實測：Msg 15151、Msg 4613），會印 WARNING 後略過。
-- Cloud SQL 上 Datastream 是否需要，以啟動 stream 時的驗證結果為準。
USE msdb;
GO
BEGIN TRY
    IF USER_ID(N'datastream') IS NULL
        CREATE USER datastream FOR LOGIN datastream;
    GRANT SELECT ON dbo.sysjobs TO datastream;
    PRINT 'datastream: SELECT on msdb.dbo.sysjobs granted';
END TRY
BEGIN CATCH
    PRINT CONCAT('WARNING (skipped, expected on Cloud SQL): msdb sysjobs grant failed: ', ERROR_MESSAGE());
END CATCH
GO

USE master;
GO
BEGIN TRY
    GRANT VIEW SERVER STATE TO datastream;
    PRINT 'datastream: VIEW SERVER STATE granted';
END TRY
BEGIN CATCH
    PRINT CONCAT('WARNING (skipped, expected on Cloud SQL): VIEW SERVER STATE grant failed: ', ERROR_MESSAGE());
END CATCH
GO

-- ---------- 4. monitor 帳號（Cloud Run 監控程式用） ----------
-- 只給：寫 / 讀 heartbeat、讀 dbo 所有表（比對筆數，含之後新增的表）、讀 CDC metadata。不給開 CDC 的權限（設計決策 8）。
USE pocdb;
GO
IF USER_ID(N'monitor') IS NULL
    CREATE USER monitor FOR LOGIN monitor;
GRANT SELECT, INSERT ON dbo.heartbeat TO monitor;
GRANT SELECT ON SCHEMA::dbo TO monitor;  -- 唯讀，新表（情境 F2）與重建的表（F1）也適用
GRANT VIEW DEFINITION TO monitor;          -- 看 sys.tables / sys.columns（is_tracked_by_cdc、欄位比對）
GRANT SELECT ON SCHEMA::cdc TO monitor;    -- 看 cdc.change_tables / cdc.captured_columns
PRINT 'monitor user configured in pocdb';
GO

-- ---------- 5. 確認結果 ----------
SELECT name, is_cdc_enabled FROM sys.databases WHERE name = N'pocdb';
SELECT s.name AS schema_name, t.name AS table_name, t.is_tracked_by_cdc
FROM sys.tables t JOIN sys.schemas s ON s.schema_id = t.schema_id
WHERE s.name = N'dbo'
ORDER BY t.name;
SELECT capture_instance, OBJECT_NAME(source_object_id) AS source_table, create_date
FROM cdc.change_tables;
GO
