-- =============================================================
-- 03_load_loop.sql：斷線期間持續寫入 orders（測試用）
-- 執行帳號：sqlserver
-- 參數（sqlcmd -v）：
--   ITERATIONS  執行幾輪，預設建議 720
--   DELAY       每輪間隔，格式 hh:mm:ss，預設建議 00:00:05（720 輪 ≈ 1 小時）
-- 例：sqlcmd ... -v ITERATIONS=720 DELAY="00:00:05" -i sql/03_load_loop.sql
--
-- 每輪：INSERT 1 筆；每 10 輪 UPDATE 1 筆；每 50 輪 DELETE 1 筆
-- （UPDATE / DELETE 用來驗證 merge 與刪除是否正確同步到 BigQuery）
-- 中途要停：Ctrl+C
-- =============================================================
SET NOCOUNT ON;
USE pocdb;
GO

DECLARE @i INT = 1;
DECLARE @n INT = $(ITERATIONS);
DECLARE @msg NVARCHAR(200);

WHILE @i <= @n
BEGIN
    INSERT INTO dbo.orders (customer_id, amount, status)
    VALUES (ABS(CHECKSUM(NEWID())) % 1000 + 1,
            CAST(ABS(CHECKSUM(NEWID())) % 100000 AS DECIMAL(12, 2)) / 100,
            N'NEW');

    IF @i % 10 = 0
        UPDATE TOP (1) dbo.orders
        SET status = N'PAID', updated_at = SYSUTCDATETIME()
        WHERE status = N'NEW';

    IF @i % 50 = 0
        DELETE TOP (1) FROM dbo.orders WHERE status = N'PAID';

    IF @i % 60 = 0
    BEGIN
        SET @msg = CONCAT(N'[', CONVERT(NVARCHAR(30), SYSUTCDATETIME(), 126), N'] iteration ', @i, N'/', @n);
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
    END

    SET @i += 1;
    WAITFOR DELAY '$(DELAY)';
END

SELECT COUNT(*) AS row_count, MAX(order_id) AS max_order_id, MAX(updated_at) AS max_updated_at
FROM dbo.orders;
GO
