/* Search vs. Shelf · schemas and tables (SQL Server 2019+)
   Layers: raw (as collected) -> stg (typed, cleaned, deduplicated) -> dw (star schema) -> mart (views)
   ref holds the business rules as data; ops holds run logs and data-quality results.
   Idempotent: safe to run again. */

IF SCHEMA_ID('raw')  IS NULL EXEC('CREATE SCHEMA raw');
IF SCHEMA_ID('stg')  IS NULL EXEC('CREATE SCHEMA stg');
IF SCHEMA_ID('ref')  IS NULL EXEC('CREATE SCHEMA ref');
IF SCHEMA_ID('dw')   IS NULL EXEC('CREATE SCHEMA dw');
IF SCHEMA_ID('mart') IS NULL EXEC('CREATE SCHEMA mart');
IF SCHEMA_ID('ops')  IS NULL EXEC('CREATE SCHEMA ops');
GO

/* ---------- ops: every run is logged ---------- */
IF OBJECT_ID('ops.load_run') IS NULL
CREATE TABLE ops.load_run (
    load_id      INT IDENTITY PRIMARY KEY,
    started_at   DATETIME2(0) NOT NULL DEFAULT SYSUTCDATETIME(),
    finished_at  DATETIME2(0) NULL,
    status       VARCHAR(10)  NOT NULL DEFAULT 'running'
                 CONSTRAINT ck_load_run_status CHECK (status IN ('running', 'success', 'failed')),
    source_dir   NVARCHAR(400) NULL,
    message      NVARCHAR(2000) NULL
);

IF OBJECT_ID('ops.step_log') IS NULL
CREATE TABLE ops.step_log (
    step_id       INT IDENTITY PRIMARY KEY,
    load_id       INT NOT NULL REFERENCES ops.load_run(load_id),
    step          VARCHAR(60) NOT NULL,
    started_at    DATETIME2(3) NOT NULL,
    finished_at   DATETIME2(3) NOT NULL,
    rows_affected INT NULL,
    status        VARCHAR(10) NOT NULL,
    message       NVARCHAR(2000) NULL
);

IF OBJECT_ID('ops.quality_check') IS NULL
CREATE TABLE ops.quality_check (
    check_id     INT IDENTITY PRIMARY KEY,
    load_id      INT NOT NULL REFERENCES ops.load_run(load_id),
    check_name   VARCHAR(80) NOT NULL,
    severity     VARCHAR(5)  NOT NULL CONSTRAINT ck_quality_severity CHECK (severity IN ('error', 'warn')),
    failed_rows  INT NOT NULL,
    passed       AS CAST(CASE WHEN failed_rows = 0 THEN 1 ELSE 0 END AS BIT),
    checked_at   DATETIME2(0) NOT NULL DEFAULT SYSUTCDATETIME()
);
GO

/* ---------- raw: text exactly as collected, append-only, tagged by run ---------- */
IF OBJECT_ID('raw.catalog_product') IS NULL
CREATE TABLE raw.catalog_product (
    load_id      INT NOT NULL REFERENCES ops.load_run(load_id),
    source_file  NVARCHAR(200) NOT NULL,
    row_num      INT NOT NULL,
    brand        NVARCHAR(100) NULL,
    product_id   NVARCHAR(200) NULL,
    name         NVARCHAR(1000) NULL,
    category     NVARCHAR(1000) NULL,
    price        NVARCHAR(50) NULL,
    list_price   NVARCHAR(50) NULL,
    color        NVARCHAR(200) NULL,
    release_date NVARCHAR(50) NULL,
    image_url    NVARCHAR(1000) NULL,
    url          NVARCHAR(1000) NULL,
    description  NVARCHAR(MAX) NULL,
    collected_at NVARCHAR(50) NULL,
    in_stock     NVARCHAR(10) NULL,
    loaded_at    DATETIME2(0) NOT NULL DEFAULT SYSUTCDATETIME(),
    CONSTRAINT pk_raw_catalog_product PRIMARY KEY (load_id, source_file, row_num)
);

IF OBJECT_ID('raw.search_trend') IS NULL
CREATE TABLE raw.search_trend (
    load_id      INT NOT NULL REFERENCES ops.load_run(load_id),
    source_file  NVARCHAR(200) NOT NULL,
    row_num      INT NOT NULL,
    term_group   NVARCHAR(100) NULL,
    term         NVARCHAR(200) NULL,
    week         NVARCHAR(50) NULL,
    interest     NVARCHAR(50) NULL,
    loaded_at    DATETIME2(0) NOT NULL DEFAULT SYSUTCDATETIME(),
    CONSTRAINT pk_raw_search_trend PRIMARY KEY (load_id, source_file, row_num)
);
GO

/* ---------- ref: business rules as data (seeded from data/seeds) ---------- */
IF OBJECT_ID('ref.search_term') IS NULL
CREATE TABLE ref.search_term (
    term          NVARCHAR(100) NOT NULL PRIMARY KEY,
    term_group    VARCHAR(20)   NOT NULL,
    group_label   VARCHAR(20)   NOT NULL,
    shelf_note    NVARCHAR(200) NULL      -- why a term has no shelf rule (aesthetics, footwear)
);

IF OBJECT_ID('ref.term_rule') IS NULL
CREATE TABLE ref.term_rule (
    term          NVARCHAR(100) NOT NULL REFERENCES ref.search_term(term),
    condition_no  TINYINT       NOT NULL,
    pattern       NVARCHAR(400) NOT NULL, -- regex; a product matches a term when ALL conditions match
    CONSTRAINT pk_term_rule PRIMARY KEY (term, condition_no)
);

IF OBJECT_ID('ref.garment_rule') IS NULL
CREATE TABLE ref.garment_rule (
    priority      TINYINT       NOT NULL PRIMARY KEY, -- first match wins
    garment       NVARCHAR(50)  NOT NULL,
    pattern       NVARCHAR(400) NOT NULL
);
GO

/* ---------- stg: one clean row per product of the current run ---------- */
IF OBJECT_ID('stg.product') IS NULL
CREATE TABLE stg.product (
    load_id       INT NOT NULL,
    brand         NVARCHAR(100) NOT NULL,
    product_nk    NVARCHAR(200) NOT NULL,
    name          NVARCHAR(1000) NOT NULL,
    category      NVARCHAR(1000) NULL,
    price         DECIMAL(10, 2) NULL,
    list_price    DECIMAL(10, 2) NULL,
    color         NVARCHAR(200) NULL,
    release_date  DATE NULL,
    image_url     NVARCHAR(1000) NULL,
    url           NVARCHAR(1000) NULL,
    description   NVARCHAR(MAX) NULL,
    collected_on  DATE NOT NULL,
    in_stock      BIT NULL,       -- NULL = not recorded (first collection)
    duplicates_dropped INT NOT NULL,
    CONSTRAINT pk_stg_product PRIMARY KEY (brand, product_nk)
);

IF OBJECT_ID('stg.product_enrichment') IS NULL
CREATE TABLE stg.product_enrichment (   -- written by Python (regex rules from ref.*)
    brand         NVARCHAR(100) NOT NULL,
    product_nk    NVARCHAR(200) NOT NULL,
    garment       NVARCHAR(50)  NOT NULL,
    CONSTRAINT pk_stg_product_enrichment PRIMARY KEY (brand, product_nk)
);

IF OBJECT_ID('stg.product_term') IS NULL
CREATE TABLE stg.product_term (
    brand         NVARCHAR(100) NOT NULL,
    product_nk    NVARCHAR(200) NOT NULL,
    term          NVARCHAR(100) NOT NULL,
    CONSTRAINT pk_stg_product_term PRIMARY KEY (brand, product_nk, term)
);

IF OBJECT_ID('stg.search_weekly') IS NULL
CREATE TABLE stg.search_weekly (
    load_id       INT NOT NULL,
    term          NVARCHAR(100) NOT NULL,
    week_start    DATE NOT NULL,
    interest      TINYINT NOT NULL,
    CONSTRAINT pk_stg_search_weekly PRIMARY KEY (term, week_start)
);
GO

/* ---------- dw: star schema ---------- */
IF OBJECT_ID('dw.dim_date') IS NULL
CREATE TABLE dw.dim_date (
    date_key      INT  NOT NULL PRIMARY KEY,  -- yyyymmdd
    full_date     DATE NOT NULL UNIQUE,
    year          SMALLINT NOT NULL,
    quarter       TINYINT  NOT NULL,
    month         TINYINT  NOT NULL,
    month_name    VARCHAR(10) NOT NULL,
    iso_week      TINYINT  NOT NULL,
    day_of_week   TINYINT  NOT NULL,          -- 1 = Monday
    week_start    DATE     NOT NULL           -- Sunday, the Google Trends week
);

IF OBJECT_ID('dw.dim_brand') IS NULL
CREATE TABLE dw.dim_brand (
    brand_key     INT IDENTITY PRIMARY KEY,
    brand_name    NVARCHAR(100) NOT NULL UNIQUE,
    data_source   VARCHAR(40)   NOT NULL,     -- 'product page' | 'sitemap name only'
    has_price     BIT NOT NULL
);

IF OBJECT_ID('dw.dim_term') IS NULL
CREATE TABLE dw.dim_term (
    term_key        INT IDENTITY PRIMARY KEY,
    term            NVARCHAR(100) NOT NULL UNIQUE,
    term_group      VARCHAR(20)   NOT NULL,
    group_label     VARCHAR(20)   NOT NULL,
    shelf_matchable BIT NOT NULL,
    shelf_note      NVARCHAR(200) NULL
);

/* Slowly changing dimension, type 2: a new row when name, price, colour or garment change. */
IF OBJECT_ID('dw.dim_product') IS NULL
CREATE TABLE dw.dim_product (
    product_key   INT IDENTITY PRIMARY KEY,
    brand_key     INT NOT NULL REFERENCES dw.dim_brand(brand_key),
    product_nk    NVARCHAR(200) NOT NULL,
    name          NVARCHAR(1000) NOT NULL,
    garment       NVARCHAR(50)  NOT NULL,
    color         NVARCHAR(200) NULL,
    category      NVARCHAR(1000) NULL,
    price         DECIMAL(10, 2) NULL,
    list_price    DECIMAL(10, 2) NULL,
    url           NVARCHAR(1000) NULL,
    image_url     NVARCHAR(1000) NULL,
    row_hash      VARBINARY(32) NOT NULL,
    valid_from    DATE NOT NULL,
    valid_to      DATE NULL,
    is_current    BIT  NOT NULL
);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'ux_dim_product_current')
CREATE UNIQUE INDEX ux_dim_product_current ON dw.dim_product (brand_key, product_nk) WHERE is_current = 1;

IF OBJECT_ID('dw.fact_search_weekly') IS NULL
CREATE TABLE dw.fact_search_weekly (         -- grain: one term, one week
    date_key      INT NOT NULL REFERENCES dw.dim_date(date_key),
    term_key      INT NOT NULL REFERENCES dw.dim_term(term_key),
    interest      TINYINT NOT NULL CONSTRAINT ck_interest CHECK (interest BETWEEN 0 AND 100),
    load_id       INT NOT NULL,
    CONSTRAINT pk_fact_search_weekly PRIMARY KEY (date_key, term_key)
);

IF OBJECT_ID('dw.fact_shelf_snapshot') IS NULL
CREATE TABLE dw.fact_shelf_snapshot (        -- grain: one product on the shelf, one collection date
    snapshot_date_key INT NOT NULL REFERENCES dw.dim_date(date_key),
    product_key   INT NOT NULL REFERENCES dw.dim_product(product_key),
    brand_key     INT NOT NULL REFERENCES dw.dim_brand(brand_key),
    price         DECIMAL(10, 2) NULL,
    list_price    DECIMAL(10, 2) NULL,
    discount_pct  DECIMAL(5, 2) NULL,
    in_stock      BIT NULL,       -- listed on the site but sold out = 0; not recorded = NULL
    load_id       INT NOT NULL,
    CONSTRAINT pk_fact_shelf_snapshot PRIMARY KEY (snapshot_date_key, product_key)
);

IF OBJECT_ID('dw.fact_product_term') IS NULL
CREATE TABLE dw.fact_product_term (          -- factless: this product carries this term on this date
    snapshot_date_key INT NOT NULL REFERENCES dw.dim_date(date_key),
    product_key   INT NOT NULL REFERENCES dw.dim_product(product_key),
    term_key      INT NOT NULL REFERENCES dw.dim_term(term_key),
    brand_key     INT NOT NULL REFERENCES dw.dim_brand(brand_key),
    load_id       INT NOT NULL,
    CONSTRAINT pk_fact_product_term PRIMARY KEY (snapshot_date_key, product_key, term_key)
);
GO

/* ---------- migrations: columns added after the first release ---------- */
IF COL_LENGTH('raw.catalog_product', 'in_stock') IS NULL ALTER TABLE raw.catalog_product ADD in_stock NVARCHAR(10) NULL;
IF COL_LENGTH('stg.product', 'in_stock') IS NULL ALTER TABLE stg.product ADD in_stock BIT NULL;
IF COL_LENGTH('dw.fact_shelf_snapshot', 'in_stock') IS NULL ALTER TABLE dw.fact_shelf_snapshot ADD in_stock BIT NULL;
GO
