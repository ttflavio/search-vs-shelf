/* Search vs. Shelf · transformations as stored procedures.
   Each procedure is idempotent: running the same load twice leaves the same result. */

/* dim_date: generated, not loaded. Covers 2024-01-01 .. 2027-12-31. */
CREATE OR ALTER PROCEDURE dw.usp_load_dim_date
    @from DATE = '2024-01-01', @to DATE = '2027-12-31'
AS
BEGIN
    SET NOCOUNT ON;
    SET DATEFIRST 7;  -- Sunday = 1, so week_start lands on Sunday like Google Trends

    WITH n AS (
        SELECT TOP (DATEDIFF(DAY, @from, @to) + 1)
               ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1 AS i
        FROM sys.all_objects a CROSS JOIN sys.all_objects b
    ), d AS (
        SELECT DATEADD(DAY, i, @from) AS full_date FROM n
    )
    INSERT dw.dim_date (date_key, full_date, year, quarter, month, month_name, iso_week, day_of_week, week_start)
    SELECT CONVERT(INT, FORMAT(full_date, 'yyyyMMdd')),
           full_date,
           YEAR(full_date),
           DATEPART(QUARTER, full_date),
           MONTH(full_date),
           LEFT(DATENAME(MONTH, full_date), 10),
           DATEPART(ISO_WEEK, full_date),
           (DATEPART(WEEKDAY, full_date) + 5) % 7 + 1,
           DATEADD(DAY, 1 - DATEPART(WEEKDAY, full_date), full_date)
    FROM d
    WHERE NOT EXISTS (SELECT 1 FROM dw.dim_date x WHERE x.full_date = d.full_date);

    SELECT @@ROWCOUNT AS rows_affected;
END
GO

/* raw -> stg.product: type, clean, keep one row per (brand, product). */
CREATE OR ALTER PROCEDURE stg.usp_build_product @load_id INT
AS
BEGIN
    SET NOCOUNT ON;
    TRUNCATE TABLE stg.product;

    WITH typed AS (
        SELECT
            LTRIM(RTRIM(brand))                                         AS brand,
            LTRIM(RTRIM(product_id))                                    AS product_nk,
            LTRIM(RTRIM(name))                                          AS name,
            NULLIF(LTRIM(RTRIM(REPLACE(REPLACE(category, '&gt;', '>'), '&amp;', '&'))), '') AS category,
            TRY_CONVERT(DECIMAL(10, 2), NULLIF(price, ''))              AS price,
            TRY_CONVERT(DECIMAL(10, 2), NULLIF(list_price, ''))         AS list_price,
            NULLIF(LTRIM(RTRIM(color)), '')                             AS color,
            TRY_CONVERT(DATE, NULLIF(release_date, ''))                 AS release_date,
            NULLIF(image_url, '')                                       AS image_url,
            NULLIF(url, '')                                             AS url,
            NULLIF(REPLACE(REPLACE(REPLACE(description, 'nbsp', ' '), '&nbsp;', ' '), ' amp ', ' & '), '') AS description,
            TRY_CONVERT(DATE, collected_at)                             AS collected_on,
            TRY_CONVERT(BIT, NULLIF(in_stock, ''))                      AS in_stock,
            row_num, source_file
        FROM raw.catalog_product
        WHERE load_id = @load_id
    ), ranked AS (
        SELECT *,
               ROW_NUMBER() OVER (PARTITION BY brand, product_nk
                                  ORDER BY CASE WHEN price IS NULL THEN 1 ELSE 0 END, row_num) AS rn,
               COUNT(*)     OVER (PARTITION BY brand, product_nk) - 1 AS duplicates_dropped
        FROM typed
        WHERE brand IS NOT NULL AND product_nk IS NOT NULL AND name IS NOT NULL AND collected_on IS NOT NULL
    )
    INSERT stg.product (load_id, brand, product_nk, name, category, price, list_price, color, release_date,
                        image_url, url, description, collected_on, in_stock, duplicates_dropped)
    SELECT @load_id, brand, product_nk, name, category, price,
           CASE WHEN list_price < price THEN NULL ELSE list_price END,  -- a list price below the price is a bad read
           color, release_date, image_url, url, description, collected_on, in_stock, duplicates_dropped
    FROM ranked
    WHERE rn = 1;

    SELECT @@ROWCOUNT AS rows_affected;
END
GO

/* raw -> stg.search_weekly */
CREATE OR ALTER PROCEDURE stg.usp_build_search @load_id INT
AS
BEGIN
    SET NOCOUNT ON;
    TRUNCATE TABLE stg.search_weekly;

    INSERT stg.search_weekly (load_id, term, week_start, interest)
    SELECT @load_id, term, week_start, MAX(interest)
    FROM (
        SELECT LTRIM(RTRIM(term)) AS term,
               TRY_CONVERT(DATE, week) AS week_start,
               TRY_CONVERT(TINYINT, interest) AS interest
        FROM raw.search_trend
        WHERE load_id = @load_id
    ) t
    WHERE term IS NOT NULL AND week_start IS NOT NULL AND interest BETWEEN 0 AND 100
    GROUP BY term, week_start;

    SELECT @@ROWCOUNT AS rows_affected;
END
GO

/* Dimensions: brand and term (type 1, upsert). */
CREATE OR ALTER PROCEDURE dw.usp_load_dim_brand_term
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @n INT = 0;

    MERGE dw.dim_brand AS t
    USING (
        SELECT brand,
               CASE WHEN COUNT(price) = 0 THEN 'sitemap name only' ELSE 'product page' END AS data_source,
               CAST(CASE WHEN COUNT(price) > 0 THEN 1 ELSE 0 END AS BIT)                    AS has_price
        FROM stg.product
        GROUP BY brand
    ) AS s
    ON t.brand_name = s.brand
    WHEN MATCHED AND (t.data_source <> s.data_source OR t.has_price <> s.has_price)
        THEN UPDATE SET data_source = s.data_source, has_price = s.has_price
    WHEN NOT MATCHED BY TARGET
        THEN INSERT (brand_name, data_source, has_price) VALUES (s.brand, s.data_source, s.has_price);
    SET @n += @@ROWCOUNT;

    MERGE dw.dim_term AS t
    USING (
        SELECT st.term, st.term_group, st.group_label, st.shelf_note,
               CAST(CASE WHEN EXISTS (SELECT 1 FROM ref.term_rule r WHERE r.term = st.term) THEN 1 ELSE 0 END AS BIT) AS shelf_matchable
        FROM ref.search_term st
    ) AS s
    ON t.term = s.term
    WHEN MATCHED AND (t.term_group <> s.term_group OR t.group_label <> s.group_label
                      OR t.shelf_matchable <> s.shelf_matchable
                      OR ISNULL(t.shelf_note, '') <> ISNULL(s.shelf_note, ''))
        THEN UPDATE SET term_group = s.term_group, group_label = s.group_label,
                        shelf_matchable = s.shelf_matchable, shelf_note = s.shelf_note
    WHEN NOT MATCHED BY TARGET
        THEN INSERT (term, term_group, group_label, shelf_matchable, shelf_note)
             VALUES (s.term, s.term_group, s.group_label, s.shelf_matchable, s.shelf_note);
    SET @n += @@ROWCOUNT;

    SELECT @n AS rows_affected;
END
GO

/* dim_product, SCD type 2.
   Changed products: close the current row (valid_to = day before) and open a new one.
   Products that left the shelf keep their last row; the snapshot fact tells when they were seen. */
CREATE OR ALTER PROCEDURE dw.usp_load_dim_product
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @n INT = 0;

    SELECT b.brand_key, p.product_nk, p.name, e.garment, p.color, p.category, p.price, p.list_price,
           p.url, p.image_url, p.collected_on,
           HASHBYTES('SHA2_256', CONCAT_WS('|', p.name, e.garment, p.color, p.category,
                                           CONVERT(VARCHAR(20), p.price), CONVERT(VARCHAR(20), p.list_price))) AS row_hash
    INTO #src
    FROM stg.product p
    JOIN stg.product_enrichment e ON e.brand = p.brand AND e.product_nk = p.product_nk
    JOIN dw.dim_brand b           ON b.brand_name = p.brand;

    BEGIN TRANSACTION;

    -- 1. close rows whose attributes changed (only when the new snapshot is later)
    UPDATE d
       SET valid_to = DATEADD(DAY, -1, s.collected_on), is_current = 0
    FROM dw.dim_product d
    JOIN #src s ON s.brand_key = d.brand_key AND s.product_nk = d.product_nk
    WHERE d.is_current = 1 AND d.row_hash <> s.row_hash AND s.collected_on > d.valid_from;
    SET @n += @@ROWCOUNT;

    -- 1b. same-day re-run with corrected data: overwrite in place instead of creating a 0-day version
    UPDATE d
       SET name = s.name, garment = s.garment, color = s.color, category = s.category, price = s.price,
           list_price = s.list_price, url = s.url, image_url = s.image_url, row_hash = s.row_hash
    FROM dw.dim_product d
    JOIN #src s ON s.brand_key = d.brand_key AND s.product_nk = d.product_nk
    WHERE d.is_current = 1 AND d.row_hash <> s.row_hash AND s.collected_on <= d.valid_from;
    SET @n += @@ROWCOUNT;

    -- 2. insert new products and the new version of changed ones
    INSERT dw.dim_product (brand_key, product_nk, name, garment, color, category, price, list_price,
                           url, image_url, row_hash, valid_from, valid_to, is_current)
    SELECT s.brand_key, s.product_nk, s.name, s.garment, s.color, s.category, s.price, s.list_price,
           s.url, s.image_url, s.row_hash, s.collected_on, NULL, 1
    FROM #src s
    WHERE NOT EXISTS (SELECT 1 FROM dw.dim_product d
                      WHERE d.brand_key = s.brand_key AND d.product_nk = s.product_nk AND d.is_current = 1);
    SET @n += @@ROWCOUNT;

    COMMIT;
    SELECT @n AS rows_affected;
END
GO

/* Facts. Upsert for search (Trends re-scales old weeks on every pull, the newest pull wins);
   delete + insert by snapshot date for the shelf (re-running a day replaces that day). */
CREATE OR ALTER PROCEDURE dw.usp_load_facts @load_id INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @n INT = 0;

    BEGIN TRANSACTION;

    MERGE dw.fact_search_weekly AS t
    USING (
        SELECT d.date_key, dt.term_key, s.interest
        FROM stg.search_weekly s
        JOIN dw.dim_term dt ON dt.term = s.term
        JOIN dw.dim_date d  ON d.full_date = s.week_start
    ) AS s
    ON t.date_key = s.date_key AND t.term_key = s.term_key
    WHEN MATCHED AND t.interest <> s.interest
        THEN UPDATE SET interest = s.interest, load_id = @load_id
    WHEN NOT MATCHED BY TARGET
        THEN INSERT (date_key, term_key, interest, load_id) VALUES (s.date_key, s.term_key, s.interest, @load_id);
    SET @n += @@ROWCOUNT;

    DECLARE @snapshots TABLE (date_key INT PRIMARY KEY);
    INSERT @snapshots
    SELECT DISTINCT d.date_key FROM stg.product p JOIN dw.dim_date d ON d.full_date = p.collected_on;

    DELETE f FROM dw.fact_product_term f   WHERE f.snapshot_date_key IN (SELECT date_key FROM @snapshots);
    DELETE f FROM dw.fact_shelf_snapshot f WHERE f.snapshot_date_key IN (SELECT date_key FROM @snapshots);

    INSERT dw.fact_shelf_snapshot (snapshot_date_key, product_key, brand_key, price, list_price, discount_pct, in_stock, load_id)
    SELECT d.date_key, dp.product_key, b.brand_key, p.price, p.list_price,
           CAST(100.0 * (p.list_price - p.price) / NULLIF(p.list_price, 0) AS DECIMAL(5, 2)),
           p.in_stock, @load_id
    FROM stg.product p
    JOIN dw.dim_brand b    ON b.brand_name = p.brand
    JOIN dw.dim_product dp ON dp.brand_key = b.brand_key AND dp.product_nk = p.product_nk AND dp.is_current = 1
    JOIN dw.dim_date d     ON d.full_date = p.collected_on;
    SET @n += @@ROWCOUNT;

    INSERT dw.fact_product_term (snapshot_date_key, product_key, term_key, brand_key, load_id)
    SELECT d.date_key, dp.product_key, dt.term_key, b.brand_key, @load_id
    FROM stg.product_term pt
    JOIN stg.product p     ON p.brand = pt.brand AND p.product_nk = pt.product_nk
    JOIN dw.dim_brand b    ON b.brand_name = pt.brand
    JOIN dw.dim_product dp ON dp.brand_key = b.brand_key AND dp.product_nk = pt.product_nk AND dp.is_current = 1
    JOIN dw.dim_term dt    ON dt.term = pt.term
    JOIN dw.dim_date d     ON d.full_date = p.collected_on;
    SET @n += @@ROWCOUNT;

    COMMIT;
    SELECT @n AS rows_affected;
END
GO

/* Data-quality checks. Each check counts the rows that break a rule; 'error' fails the run. */
CREATE OR ALTER PROCEDURE ops.usp_run_quality_checks @load_id INT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @snap INT = (SELECT MAX(snapshot_date_key) FROM dw.fact_shelf_snapshot WHERE load_id = @load_id);

    INSERT ops.quality_check (load_id, check_name, severity, failed_rows)
    SELECT @load_id, check_name, severity, failed_rows FROM (VALUES
      ('raw rows rejected in staging (missing key, name or date)', 'warn',
         (SELECT COUNT(*) FROM raw.catalog_product WHERE load_id = @load_id)
       - (SELECT COUNT(*) + ISNULL(SUM(duplicates_dropped), 0) FROM stg.product)),
      ('duplicate products dropped in staging', 'warn',
         (SELECT ISNULL(SUM(duplicates_dropped), 0) FROM stg.product)),
      ('price not positive or above 10000', 'error',
         (SELECT COUNT(*) FROM stg.product WHERE price <= 0 OR price > 10000)),
      ('products without enrichment', 'error',
         (SELECT COUNT(*) FROM stg.product p
          WHERE NOT EXISTS (SELECT 1 FROM stg.product_enrichment e
                            WHERE e.brand = p.brand AND e.product_nk = p.product_nk))),
      ('search terms in data but not in ref.search_term', 'error',
         (SELECT COUNT(DISTINCT s.term) FROM stg.search_weekly s
          WHERE NOT EXISTS (SELECT 1 FROM ref.search_term t WHERE t.term = s.term))),
      ('search weeks missing (gaps in the weekly series)', 'error',
         (SELECT ISNULL(SUM(gap), 0) FROM (
              SELECT DATEDIFF(DAY, LAG(week_start) OVER (PARTITION BY term ORDER BY week_start), week_start) / 7 - 1 AS gap
              FROM stg.search_weekly) g WHERE gap > 0)),
      ('more than one current row per product (SCD2)', 'error',
         (SELECT COUNT(*) FROM (SELECT brand_key, product_nk FROM dw.dim_product
                                WHERE is_current = 1 GROUP BY brand_key, product_nk HAVING COUNT(*) > 1) x)),
      ('overlapping validity ranges (SCD2)', 'error',
         (SELECT COUNT(*) FROM (
              SELECT valid_from,
                     LAG(valid_to) OVER (PARTITION BY brand_key, product_nk ORDER BY valid_from) AS prev_to
              FROM dw.dim_product) v WHERE v.prev_to >= v.valid_from)),
      ('brands with fewer than 50 products in the snapshot', 'error',
         (SELECT COUNT(*) FROM (SELECT brand_key FROM dw.fact_shelf_snapshot WHERE snapshot_date_key = @snap
                                GROUP BY brand_key HAVING COUNT(*) < 50) x)),
      ('staged products missing from the snapshot fact', 'error',
         (SELECT COUNT(*) FROM stg.product) - (SELECT COUNT(*) FROM dw.fact_shelf_snapshot WHERE snapshot_date_key = @snap)),
      ('matchable terms with zero products on the shelf', 'warn',
         (SELECT COUNT(*) FROM dw.dim_term t WHERE t.shelf_matchable = 1
          AND NOT EXISTS (SELECT 1 FROM dw.fact_product_term f WHERE f.term_key = t.term_key AND f.snapshot_date_key = @snap))),
      ('listed products sold out in the snapshot (stock is a measure, not removal)', 'warn',
         (SELECT COUNT(*) FROM dw.fact_shelf_snapshot WHERE snapshot_date_key = @snap AND in_stock = 0)),
      ('brands without prices (expected for sitemap-only sources)', 'warn',
         (SELECT COUNT(*) FROM dw.dim_brand WHERE has_price = 0))
    ) c (check_name, severity, failed_rows);

    SELECT check_name, severity, failed_rows, passed FROM ops.quality_check WHERE load_id = @load_id ORDER BY check_id;
END
GO
