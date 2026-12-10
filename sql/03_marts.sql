/* Search vs. Shelf · analytical views (what Power BI and the portfolio page read). */

/* Weekly search with a 4-week moving average and the change versus the same week a year before. */
CREATE OR ALTER VIEW mart.v_search_weekly AS
SELECT t.term, t.group_label, d.full_date AS week_start, f.interest,
       AVG(CAST(f.interest AS DECIMAL(6, 2))) OVER (PARTITION BY f.term_key ORDER BY f.date_key
                                                    ROWS BETWEEN 3 PRECEDING AND CURRENT ROW) AS interest_ma4,
       LAG(f.interest, 52) OVER (PARTITION BY f.term_key ORDER BY f.date_key)                AS interest_year_before
FROM dw.fact_search_weekly f
JOIN dw.dim_term t ON t.term_key = f.term_key
JOIN dw.dim_date d ON d.date_key = f.date_key;
GO

/* Momentum: mean of the last 26 weeks vs the same 26 weeks one year earlier.
   Terms whose earlier mean is below 1 are flagged: a percentage on a near-zero base means nothing. */
CREATE OR ALTER VIEW mart.v_search_momentum AS
WITH indexed AS (
    SELECT f.term_key, f.interest,
           ROW_NUMBER() OVER (PARTITION BY f.term_key ORDER BY f.date_key DESC) - 1 AS weeks_ago
    FROM dw.fact_search_weekly f
), periods AS (
    SELECT term_key,
           AVG(CASE WHEN weeks_ago BETWEEN 0  AND 25 THEN CAST(interest AS DECIMAL(8, 3)) END) AS mean_last_26w,
           AVG(CASE WHEN weeks_ago BETWEEN 52 AND 77 THEN CAST(interest AS DECIMAL(8, 3)) END) AS mean_year_before
    FROM indexed
    GROUP BY term_key
)
SELECT t.term_key, t.term, t.group_label, t.shelf_matchable, t.shelf_note,
       CAST(p.mean_last_26w    AS DECIMAL(6, 1)) AS mean_last_26w,
       CAST(p.mean_year_before AS DECIMAL(6, 1)) AS mean_year_before,
       CAST(CASE WHEN p.mean_year_before < 1 THEN 1 ELSE 0 END AS BIT) AS low_volume,
       CASE WHEN p.mean_year_before >= 1
            THEN CAST(ROUND(100 * (p.mean_last_26w / p.mean_year_before - 1), 0) AS INT) END AS change_pct,
       RANK() OVER (ORDER BY CASE WHEN p.mean_year_before >= 1
                                  THEN p.mean_last_26w / p.mean_year_before END DESC) AS momentum_rank
FROM periods p
JOIN dw.dim_term t ON t.term_key = p.term_key;
GO

/* Share of shelf on the latest snapshot: % of each brand's buyable products that carry the term.
   CROSS JOIN keeps the zeros, which are the point of the study. */
CREATE OR ALTER VIEW mart.v_share_of_shelf AS
WITH snap AS (
    SELECT MAX(snapshot_date_key) AS date_key FROM dw.fact_shelf_snapshot
), buyable AS (   -- on the shelf = listed and not sold out (stock unknown counts as on the shelf)
    SELECT f.snapshot_date_key, f.product_key, f.brand_key
    FROM dw.fact_shelf_snapshot f JOIN snap s ON s.date_key = f.snapshot_date_key
    WHERE ISNULL(f.in_stock, 1) = 1
), shelf AS (
    SELECT brand_key, COUNT(*) AS products_on_shelf FROM buyable GROUP BY brand_key
), hits AS (
    SELECT f.brand_key, f.term_key, COUNT(*) AS products_with_term
    FROM dw.fact_product_term f
    JOIN buyable b ON b.snapshot_date_key = f.snapshot_date_key AND b.product_key = f.product_key
    GROUP BY f.brand_key, f.term_key
)
SELECT t.term_key, t.term, b.brand_key, b.brand_name, sh.products_on_shelf,
       ISNULL(h.products_with_term, 0) AS products_with_term,
       CAST(100.0 * ISNULL(h.products_with_term, 0) / sh.products_on_shelf AS DECIMAL(5, 1)) AS share_pct
FROM dw.dim_term t
CROSS JOIN shelf sh
JOIN dw.dim_brand b ON b.brand_key = sh.brand_key
LEFT JOIN hits h    ON h.brand_key = sh.brand_key AND h.term_key = t.term_key
WHERE t.shelf_matchable = 1;
GO

/* The gap: search momentum x average share of shelf, split in four by the median share. */
CREATE OR ALTER VIEW mart.v_gap AS
WITH shelf AS (
    SELECT term_key, CAST(AVG(share_pct) AS DECIMAL(5, 1)) AS avg_share_pct,
           SUM(products_with_term) AS products_with_term
    FROM mart.v_share_of_shelf
    GROUP BY term_key
), joined AS (
    SELECT m.term, m.group_label, m.change_pct, s.avg_share_pct, s.products_with_term,
           PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY s.avg_share_pct) OVER () AS median_share_pct
    FROM mart.v_search_momentum m
    JOIN shelf s ON s.term_key = m.term_key
    WHERE m.low_volume = 0
)
SELECT term, group_label, change_pct, avg_share_pct, products_with_term,
       CAST(median_share_pct AS DECIMAL(5, 2)) AS median_share_pct,
       CASE WHEN change_pct >= 0 AND avg_share_pct <  median_share_pct THEN 'Rising search, thin shelf'
            WHEN change_pct >= 0                                       THEN 'Aligned'
            WHEN avg_share_pct >= median_share_pct                     THEN 'Shelf ahead of search'
            ELSE 'Fading on both' END AS quadrant,
       /* one number to rank opportunities: momentum per point of shelf share */
       CAST(change_pct / NULLIF(avg_share_pct + 0.5, 0) AS DECIMAL(8, 1)) AS gap_score
FROM joined;
GO

/* Garment mix per brand on the latest snapshot. */
CREATE OR ALTER VIEW mart.v_garment_mix AS
SELECT b.brand_name, p.garment, COUNT(*) AS products,
       CAST(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (PARTITION BY b.brand_name) AS DECIMAL(5, 1)) AS share_pct
FROM dw.fact_shelf_snapshot f
JOIN dw.dim_product p ON p.product_key = f.product_key
JOIN dw.dim_brand b   ON b.brand_key = f.brand_key
WHERE f.snapshot_date_key = (SELECT MAX(snapshot_date_key) FROM dw.fact_shelf_snapshot)
GROUP BY b.brand_name, p.garment;
GO

/* Price distribution per brand and garment (only brands with prices). */
CREATE OR ALTER VIEW mart.v_price_by_brand AS
SELECT DISTINCT b.brand_name, p.garment,
       COUNT(*) OVER (PARTITION BY b.brand_name, p.garment) AS products,
       PERCENTILE_CONT(0.25) WITHIN GROUP (ORDER BY f.price) OVER (PARTITION BY b.brand_name, p.garment) AS p25,
       PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY f.price) OVER (PARTITION BY b.brand_name, p.garment) AS median,
       PERCENTILE_CONT(0.75) WITHIN GROUP (ORDER BY f.price) OVER (PARTITION BY b.brand_name, p.garment) AS p75
FROM dw.fact_shelf_snapshot f
JOIN dw.dim_product p ON p.product_key = f.product_key
JOIN dw.dim_brand b   ON b.brand_key = f.brand_key
WHERE f.snapshot_date_key = (SELECT MAX(snapshot_date_key) FROM dw.fact_shelf_snapshot)
  AND f.price IS NOT NULL;
GO

/* Last runs, for monitoring. */
CREATE OR ALTER VIEW ops.v_run_summary AS
SELECT r.load_id, r.started_at, r.finished_at, r.status,
       DATEDIFF(SECOND, r.started_at, r.finished_at) AS seconds,
       (SELECT COUNT(*) FROM ops.quality_check q WHERE q.load_id = r.load_id AND q.passed = 0 AND q.severity = 'error') AS failed_errors,
       (SELECT COUNT(*) FROM ops.quality_check q WHERE q.load_id = r.load_id AND q.passed = 0 AND q.severity = 'warn')  AS warnings,
       r.message
FROM ops.load_run r;
GO

/* ---------- comparing snapshots (the panel of products is revisited on each collection) ---------- */

/* Each product on its last two snapshots. 'left the shelf' = no longer listed on the site (404 or removed);
   sold out but still listed is current_in_stock = 0, kept apart because the first collection did not record stock. Joined on the natural key: SCD2 gives a changed product a new product_key. */
CREATE OR ALTER VIEW mart.v_product_two_snapshots AS
WITH s AS (
    SELECT f.snapshot_date_key, DENSE_RANK() OVER (ORDER BY f.snapshot_date_key DESC) AS snap_rank,
           b.brand_name, p.product_nk, p.name, p.garment, f.price, f.in_stock
    FROM dw.fact_shelf_snapshot f
    JOIN dw.dim_product p ON p.product_key = f.product_key
    JOIN dw.dim_brand b   ON b.brand_key = f.brand_key
), prev AS (SELECT * FROM s WHERE snap_rank = 2),
   cur  AS (SELECT * FROM s WHERE snap_rank = 1)
SELECT COALESCE(c.brand_name, p.brand_name) AS brand_name,
       COALESCE(c.product_nk, p.product_nk) AS product_nk,
       COALESCE(c.name, p.name)             AS name,
       COALESCE(c.garment, p.garment)       AS garment,
       p.snapshot_date_key AS previous_snapshot, c.snapshot_date_key AS current_snapshot,
       p.price AS previous_price, c.price AS current_price, c.in_stock AS current_in_stock,
       CASE WHEN p.product_nk IS NULL THEN 'new'
            WHEN c.product_nk IS NULL THEN 'left the shelf'
            WHEN c.price > p.price    THEN 'price up'
            WHEN c.price < p.price    THEN 'price down'
            ELSE 'unchanged' END AS change,
       CAST(100.0 * (c.price - p.price) / NULLIF(p.price, 0) AS DECIMAL(6, 1)) AS price_change_pct
FROM prev p
FULL OUTER JOIN cur c ON c.brand_name = p.brand_name AND c.product_nk = p.product_nk;
GO

/* Per brand: how the shelf moved between the last two collections. */
CREATE OR ALTER VIEW mart.v_shelf_changes AS
SELECT brand_name,
       SUM(CASE WHEN previous_snapshot IS NOT NULL THEN 1 ELSE 0 END) AS products_before,
       SUM(CASE WHEN change = 'left the shelf' THEN 1 ELSE 0 END)     AS left_the_shelf,
       CAST(100.0 * SUM(CASE WHEN change = 'left the shelf' THEN 1 ELSE 0 END)
            / NULLIF(SUM(CASE WHEN previous_snapshot IS NOT NULL THEN 1 ELSE 0 END), 0) AS DECIMAL(5, 1)) AS left_pct,
       SUM(CASE WHEN current_in_stock = 0 THEN 1 ELSE 0 END)     AS sold_out_now,
       SUM(CASE WHEN change = 'price up' THEN 1 ELSE 0 END)   AS price_up,
       SUM(CASE WHEN change = 'price down' THEN 1 ELSE 0 END) AS price_down,
       CAST(AVG(CASE WHEN change IN ('price up', 'price down') THEN price_change_pct END) AS DECIMAL(6, 1)) AS avg_change_when_changed_pct
FROM mart.v_product_two_snapshots
GROUP BY brand_name;
GO

DROP VIEW IF EXISTS mart.v_term_sell_through;
GO
