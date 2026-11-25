-- =============================================================
-- 04_scenario_f.sql：製造情境 F（DDL 造成 CDC 失效）
-- 執行帳號：sqlserver
-- 參數（sqlcmd -v）：SCENARIO = F1 | F2 | F3
-- 例：sqlcmd ... -v SCENARIO=F1 -i sql/04_scenario_f.sql
--
-- F1：orders DROP 後重建（模擬 ETL）。重建時刻意少放 order_id 尾數為 0 的資料，
--     用來驗證 backfill 後 BigQuery 是否殘留來源已不存在的舊資料。
-- F2：新增 customers 表並寫入 100 筆（新表不會自動開 CDC）
-- F3：orders 加欄位 channel（舊 capture instance 不包含新欄位）
--
-- 恢復：sql/05_reenable_cdc.sql（先 MODE=check 看狀況，再 MODE=fix）
-- =============================================================
SET NOCOUNT ON;
USE pocdb;
GO

IF '$(SCENARIO)' NOT IN ('F1', 'F2', 'F3')
    RAISERROR('SCENARIO 必須是 F1、F2 或 F3', 16, 1);
GO

-- ---------- F1：DROP + CREATE ----------
IF '$(SCENARIO)' = 'F1'
BEGIN
    IF OBJECT_ID(N'tempdb..#orders_backup') IS NOT NULL DROP TABLE #orders_backup;
    SELECT * INTO #orders_backup FROM dbo.orders;

    DROP TABLE dbo.orders;   -- capture instance 會跟著被刪除

    CREATE TABLE dbo.orders (
        order_id    BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT pk_orders PRIMARY KEY,
        customer_id INT            NOT NULL,
        amount      DECIMAL(12, 2) NOT NULL,
        status      NVARCHAR(20)   NOT NULL CONSTRAINT df_orders_status DEFAULT N'NEW',
        created_at  DATETIME2(3)   NOT NULL CONSTRAINT df_orders_created_at DEFAULT SYSUTCDATETIME(),
        updated_at  DATETIME2(3)   NOT NULL CONSTRAINT df_orders_updated_at DEFAULT SYSUTCDATETIME()
    );

    SET IDENTITY_INSERT dbo.orders ON;
    INSERT INTO dbo.orders (order_id, customer_id, amount, status, created_at, updated_at)
    SELECT order_id, customer_id, amount, status, created_at, updated_at
    FROM #orders_backup
    WHERE order_id % 10 <> 0;      -- 模擬重建後資料內容不同
    SET IDENTITY_INSERT dbo.orders OFF;

    -- monitor 帳號是 schema 層級的 SELECT 權限，表重建後仍有效，不用補

    SELECT COUNT(*) AS backup_rows FROM #orders_backup;
    SELECT COUNT(*) AS rebuilt_rows, MAX(order_id) AS max_order_id FROM dbo.orders;
    PRINT 'F1 done: dbo.orders dropped and recreated WITHOUT CDC';
END
GO

-- ---------- F2：新表 ----------
IF '$(SCENARIO)' = 'F2'
BEGIN
    IF OBJECT_ID(N'dbo.customers', N'U') IS NULL
        CREATE TABLE dbo.customers (
            customer_id INT           NOT NULL CONSTRAINT pk_customers PRIMARY KEY,
            name        NVARCHAR(100) NOT NULL,
            created_at  DATETIME2(3)  NOT NULL CONSTRAINT df_customers_created_at DEFAULT SYSUTCDATETIME()
        );

    ;WITH n AS (
        SELECT TOP (100) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i
        FROM sys.all_objects
    )
    INSERT INTO dbo.customers (customer_id, name)
    SELECT i, CONCAT(N'customer-', i)
    FROM n
    WHERE NOT EXISTS (SELECT 1 FROM dbo.customers c WHERE c.customer_id = n.i);

    SELECT COUNT(*) AS customers_rows FROM dbo.customers;
    PRINT 'F2 done: dbo.customers created WITHOUT CDC';
END
GO

-- ---------- F3：加欄位 ----------
IF '$(SCENARIO)' = 'F3'
BEGIN
    IF COL_LENGTH(N'dbo.orders', N'channel') IS NULL
        EXEC (N'ALTER TABLE dbo.orders ADD channel NVARCHAR(20) NULL;');

    EXEC (N'UPDATE TOP (50) dbo.orders SET channel = N''web'', updated_at = SYSUTCDATETIME() WHERE channel IS NULL;');

    PRINT 'F3 done: dbo.orders.channel added (NOT in existing capture instance)';
END
GO
