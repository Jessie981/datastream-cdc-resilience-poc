-- =============================================================
-- 07_scenario_f4.sql：情境 F4（沒有 primary key 的表）
-- 執行帳號：sqlserver
-- 參數（sqlcmd -v）：STEP = setup | dml
--   setup：建立沒有 PK 的表 events_nopk，開 CDC（SQL Server CDC 本身不需要 PK），寫入 10 筆
--   dml  ：UPDATE 3 筆、DELETE 2 筆、再 INSERT 2 筆（含一筆與既有資料完全相同的重複列）
-- 例：sql -v STEP=setup -i sql/07_scenario_f4.sql
--
-- 要觀察：
--   1. Datastream 會不會把無 PK 的表納入同步？有沒有錯誤？
--   2. BigQuery 的表長什麼樣子：merge（最新狀態）還是 append-only（每次變更一筆）？
--   3. UPDATE / DELETE / 重複列在 BigQuery 的結果
--   4. 監控程式怎麼判定（筆數比對會跳過無 PK 的表）
-- =============================================================
:on error exit
SET NOCOUNT ON;
USE pocdb;
GO

IF '$(STEP)' NOT IN ('setup', 'dml')
    RAISERROR('STEP 必須是 setup 或 dml', 16, 1);
GO

-- ---------- setup ----------
IF '$(STEP)' = 'setup'
BEGIN
    IF OBJECT_ID(N'dbo.events_nopk', N'U') IS NULL
        CREATE TABLE dbo.events_nopk (
            event_id   INT           NOT NULL,   -- 刻意不設 PK、也沒有唯一索引
            event_type NVARCHAR(20)  NOT NULL,
            amount     DECIMAL(12,2) NOT NULL,
            updated_at DATETIME2(3)  NOT NULL CONSTRAINT df_events_nopk_updated_at DEFAULT SYSUTCDATETIME()
        );

    IF NOT EXISTS (SELECT 1 FROM sys.tables WHERE object_id = OBJECT_ID(N'dbo.events_nopk') AND is_tracked_by_cdc = 1)
        EXEC sys.sp_cdc_enable_table
            @source_schema = N'dbo',
            @source_name   = N'events_nopk',
            @role_name     = NULL;   -- @supports_net_changes 預設 0，無 PK 也可開

    ;WITH n AS (SELECT TOP (10) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i FROM sys.all_objects)
    INSERT INTO dbo.events_nopk (event_id, event_type, amount)
    SELECT i, N'created', i * 10 FROM n;

    SELECT COUNT(*) AS rows_after_setup FROM dbo.events_nopk;
    SELECT name, is_tracked_by_cdc FROM sys.tables WHERE name = N'events_nopk';
    PRINT CONCAT('[', CONVERT(NVARCHAR(30), SYSUTCDATETIME(), 126), '] F4 setup done');
END
GO

-- ---------- dml ----------
IF '$(STEP)' = 'dml'
BEGIN
    UPDATE dbo.events_nopk SET event_type = N'updated', amount = amount + 1, updated_at = SYSUTCDATETIME()
    WHERE event_id IN (1, 2, 3);

    DELETE FROM dbo.events_nopk WHERE event_id IN (9, 10);

    -- 新增 1 筆一般資料 + 1 筆與 event_id = 5 完全相同的重複列（無 PK 才允許）
    INSERT INTO dbo.events_nopk (event_id, event_type, amount, updated_at)
    VALUES (11, N'created', 110, SYSUTCDATETIME());
    INSERT INTO dbo.events_nopk (event_id, event_type, amount, updated_at)
    SELECT event_id, event_type, amount, updated_at FROM dbo.events_nopk WHERE event_id = 5;

    SELECT event_id, event_type, amount FROM dbo.events_nopk ORDER BY event_id;
    PRINT CONCAT('[', CONVERT(NVARCHAR(30), SYSUTCDATETIME(), 126), '] F4 dml done');
END
GO
