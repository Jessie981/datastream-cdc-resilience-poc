-- =============================================================
-- 01_schema.sql：建立 orders、heartbeat 表
-- 執行帳號：sqlserver
-- 可重複執行（表已存在就略過）
-- 所有表都要有 primary key（Datastream merge 模式需要）
-- =============================================================
SET NOCOUNT ON;
USE pocdb;
GO

IF OBJECT_ID(N'dbo.orders', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.orders (
        order_id    BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT pk_orders PRIMARY KEY,
        customer_id INT            NOT NULL,
        amount      DECIMAL(12, 2) NOT NULL,
        status      NVARCHAR(20)   NOT NULL CONSTRAINT df_orders_status DEFAULT N'NEW',
        created_at  DATETIME2(3)   NOT NULL CONSTRAINT df_orders_created_at DEFAULT SYSUTCDATETIME(),
        updated_at  DATETIME2(3)   NOT NULL CONSTRAINT df_orders_updated_at DEFAULT SYSUTCDATETIME()
    );
    PRINT 'Created dbo.orders';
END
ELSE PRINT 'dbo.orders already exists';
GO

-- 監控程式每次檢查寫一筆，再到 BigQuery 查最新的 beat_at 判斷同步延遲
IF OBJECT_ID(N'dbo.heartbeat', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.heartbeat (
        heartbeat_id BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT pk_heartbeat PRIMARY KEY,
        source       NVARCHAR(50) NOT NULL CONSTRAINT df_heartbeat_source DEFAULT N'monitor',
        beat_at      DATETIME2(3) NOT NULL CONSTRAINT df_heartbeat_beat_at DEFAULT SYSUTCDATETIME()
    );
    PRINT 'Created dbo.heartbeat';
END
ELSE PRINT 'dbo.heartbeat already exists';
GO
