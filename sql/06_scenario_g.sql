-- =============================================================
-- 06_scenario_g.sql：製造情境 G（整個 DB 刪除後重建，客戶實際做法）
-- 執行帳號：sqlserver
-- 必須在 repo 根目錄執行（用 :r 引用 sql/01_schema.sql）
-- 例：sql -i sql/06_scenario_g.sql
--
-- 流程：資料備份到 pocdb_g_backup → 關閉 CDC → DROP DATABASE → CREATE DATABASE → 建表 → 灌回資料
-- 結果：DB 層 CDC、所有 capture instance、cdc schema、CDC jobs、DB 使用者全部消失
--
-- Cloud SQL 與客戶地端的差異（2026-11-24 實測）：
--   - Cloud SQL 的 sqlserver 不是 sysadmin，CDC 開著時 DROP DATABASE 會被 CDC 的 DDL trigger 擋下
--     （Msg 22902: Sysadmin privileges are required），所以要先 gcloudsql_cdc_disable_db。
--     客戶地端以 sysadmin 執行可直接 DROP；對 Datastream 而言結果相同（CDC 全部消失）。
--   - Cloud SQL 的 tempdb 不允許 SELECT 自建的表（Msg 229），所以備份改放獨立的 DB。
--
-- 恢復（層級 3）：
--   1. sql/02_enable_cdc.sql（DB / 表 CDC + 帳號權限）
--   2. sql/05_reenable_cdc.sql MODE=fix（其他表）
--   3. 清 BigQuery dataset 中的表 → Datastream 全部 backfill → 比對
-- 注意：DB 用同名重建，Terraform 的 google_sql_database 預期不會 drift（需 plan 確認）
-- =============================================================
:on error exit
SET NOCOUNT ON;
USE master;
GO

-- ---------- 1. 備份資料到獨立 DB ----------
IF DB_ID(N'pocdb_g_backup') IS NOT NULL DROP DATABASE pocdb_g_backup;
CREATE DATABASE pocdb_g_backup;
GO
SELECT * INTO pocdb_g_backup.dbo.orders FROM pocdb.dbo.orders;
SELECT COUNT(*) AS backup_rows FROM pocdb_g_backup.dbo.orders;
GO

-- ---------- 2. 關閉 CDC（Cloud SQL 才需要；地端 sysadmin 可略過） ----------
EXEC msdb.dbo.gcloudsql_cdc_disable_db N'pocdb';
PRINT CONCAT('[', CONVERT(NVARCHAR(30), SYSUTCDATETIME(), 126), '] CDC disabled on pocdb');
GO

-- ---------- 3. DROP DATABASE ----------
-- 失敗時把 DB 切回 MULTI_USER，避免卡在單一使用者模式
BEGIN TRY
    ALTER DATABASE pocdb SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE pocdb;
    PRINT CONCAT('[', CONVERT(NVARCHAR(30), SYSUTCDATETIME(), 126), '] pocdb dropped');
END TRY
BEGIN CATCH
    IF DB_ID(N'pocdb') IS NOT NULL
        ALTER DATABASE pocdb SET MULTI_USER WITH ROLLBACK IMMEDIATE;
    THROW;
END CATCH
GO

-- ---------- 4. CREATE DATABASE + 建表 ----------
CREATE DATABASE pocdb;
PRINT CONCAT('[', CONVERT(NVARCHAR(30), SYSUTCDATETIME(), 126), '] pocdb created');
GO

:r sql/01_schema.sql

-- ---------- 5. 灌回資料 ----------
USE pocdb;
GO
SET IDENTITY_INSERT dbo.orders ON;
INSERT INTO dbo.orders (order_id, customer_id, amount, status, created_at, updated_at)
SELECT order_id, customer_id, amount, status, created_at, updated_at
FROM pocdb_g_backup.dbo.orders;
SET IDENTITY_INSERT dbo.orders OFF;
GO

SELECT COUNT(*) AS restored_rows, MAX(order_id) AS max_order_id FROM dbo.orders;
SELECT name, is_cdc_enabled, user_access_desc FROM sys.databases WHERE name = N'pocdb';
GO

-- ---------- 6. 清掉備份 DB ----------
USE master;
GO
DROP DATABASE pocdb_g_backup;
PRINT CONCAT('[', CONVERT(NVARCHAR(30), SYSUTCDATETIME(), 126), '] G done: pocdb recreated WITHOUT CDC (and without datastream / monitor users)');
GO
