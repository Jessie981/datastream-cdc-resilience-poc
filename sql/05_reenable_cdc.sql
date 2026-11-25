-- =============================================================
-- 05_reenable_cdc.sql：檢查 / 修復 CDC（層級 2 恢復的步驟 a）
-- 執行帳號：sqlserver
-- 參數（sqlcmd -v）：MODE = check | fix | rebuild
--   check  ：只列出問題，不做任何變更
--   fix    ：修復 DB 層 CDC、沒開 CDC 的表（F1 / F2 / G）。安全，不影響運作中的 stream
--   rebuild：⚠️ 停用並重建「欄位不一致」的 capture instance（F3）
--            實測（2026-11-25）：Datastream stream 會在約 36 秒內變成 FAILED_PERMANENTLY
--            （SQLSERVER_CDC_LOST_RECORDS），一般 resume 救不回來。執行後必須：
--              1. Datastream RunStream（console 的 Recover），CdcStrategy = 從最新位置開始
--              2. backfill 該表
--              3. 比對
-- 例：sqlcmd ... -v MODE=check -i sql/05_reenable_cdc.sql
--
-- fix 之後還要：
--   1. 若表是 DROP 後重建（F1）：先清掉 BigQuery 對應的表
--   2. 對受影響的 object 做 Datastream backfill
--   3. 比對 SQL Server 與 BigQuery
-- 情境 G（整個 DB 重建）請改跑 sql/02_enable_cdc.sql，再跑本檔 MODE=fix 處理其他表。
-- =============================================================
SET NOCOUNT ON;
USE pocdb;
GO

IF '$(MODE)' NOT IN ('check', 'fix', 'rebuild')
    RAISERROR('MODE 必須是 check、fix 或 rebuild', 16, 1);
GO

-- ---------- 1. DB 層 ----------
SELECT name, is_cdc_enabled FROM sys.databases WHERE name = N'pocdb';

IF '$(MODE)' IN ('fix', 'rebuild') AND (SELECT is_cdc_enabled FROM sys.databases WHERE name = N'pocdb') = 0
BEGIN
    EXEC msdb.dbo.gcloudsql_cdc_enable_db N'pocdb';
    PRINT 'FIXED: DB-level CDC enabled';
END
GO

-- ---------- 2. 沒開 CDC 的表（F1 / F2） ----------
-- 只處理有 primary key 的表（Datastream merge 模式需要）
SELECT t.name AS table_name,
       t.is_tracked_by_cdc,
       CASE WHEN EXISTS (SELECT 1 FROM sys.indexes i WHERE i.object_id = t.object_id AND i.is_primary_key = 1)
            THEN 1 ELSE 0 END AS has_pk
FROM sys.tables t
WHERE SCHEMA_NAME(t.schema_id) = N'dbo' AND t.is_ms_shipped = 0
ORDER BY t.is_tracked_by_cdc, t.name;

IF '$(MODE)' IN ('fix', 'rebuild')
BEGIN
    DECLARE @tbl SYSNAME;
    DECLARE c CURSOR LOCAL FAST_FORWARD FOR
        SELECT t.name
        FROM sys.tables t
        WHERE SCHEMA_NAME(t.schema_id) = N'dbo'
          AND t.is_ms_shipped = 0
          AND t.is_tracked_by_cdc = 0
          AND EXISTS (SELECT 1 FROM sys.indexes i WHERE i.object_id = t.object_id AND i.is_primary_key = 1);
    OPEN c;
    FETCH NEXT FROM c INTO @tbl;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        EXEC sys.sp_cdc_enable_table @source_schema = N'dbo', @source_name = @tbl, @role_name = NULL;
        PRINT CONCAT('FIXED: CDC enabled on dbo.', @tbl);
        FETCH NEXT FROM c INTO @tbl;
    END
    CLOSE c; DEALLOCATE c;
END
GO

-- ---------- 3. capture instance 欄位與實際表不一致（F3） ----------
-- 列出表上有、但 capture instance 沒有的欄位
SELECT ct.capture_instance,
       OBJECT_NAME(ct.source_object_id) AS table_name,
       c.name AS missing_column
FROM cdc.change_tables ct
JOIN sys.columns c ON c.object_id = ct.source_object_id
WHERE NOT EXISTS (
    SELECT 1 FROM cdc.captured_columns cc
    WHERE cc.object_id = ct.object_id AND cc.column_name = c.name
);

-- rebuild：停用舊 capture instance、用目前欄位重建。
-- ⚠️ 實測會讓 Datastream stream 變成 FAILED_PERMANENTLY，需 RunStream 恢復 + backfill（見檔頭）。
-- fix 模式不會執行這段，只會提示。
IF '$(MODE)' = 'fix' AND EXISTS (
    SELECT 1 FROM cdc.change_tables ct
    JOIN sys.columns c ON c.object_id = ct.source_object_id
    WHERE NOT EXISTS (SELECT 1 FROM cdc.captured_columns cc
                      WHERE cc.object_id = ct.object_id AND cc.column_name = c.name))
    PRINT 'WARNING: 有 capture instance 缺欄位（F3）。fix 模式不處理；要重建請用 MODE=rebuild，並先閱讀檔頭的警告與後續步驟。';

IF '$(MODE)' = 'rebuild'
BEGIN
    DECLARE @ci SYSNAME, @src SYSNAME;
    DECLARE c2 CURSOR LOCAL FAST_FORWARD FOR
        SELECT DISTINCT ct.capture_instance, OBJECT_NAME(ct.source_object_id)
        FROM cdc.change_tables ct
        JOIN sys.columns c ON c.object_id = ct.source_object_id
        WHERE NOT EXISTS (
            SELECT 1 FROM cdc.captured_columns cc
            WHERE cc.object_id = ct.object_id AND cc.column_name = c.name
        );
    OPEN c2;
    FETCH NEXT FROM c2 INTO @ci, @src;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        EXEC sys.sp_cdc_disable_table @source_schema = N'dbo', @source_name = @src, @capture_instance = @ci;
        EXEC sys.sp_cdc_enable_table  @source_schema = N'dbo', @source_name = @src, @role_name = NULL;
        PRINT CONCAT('REBUILT: capture instance for dbo.', @src, ' -> Datastream 會 FAILED_PERMANENTLY：請 RunStream（從最新位置）+ backfill');
        FETCH NEXT FROM c2 INTO @ci, @src;
    END
    CLOSE c2; DEALLOCATE c2;
END
GO

-- ---------- 4. 修完後狀態 ----------
SELECT capture_instance, OBJECT_NAME(source_object_id) AS source_table, create_date
FROM cdc.change_tables
ORDER BY source_table;
GO
