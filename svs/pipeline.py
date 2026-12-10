"""ETL orchestration: raw CSV -> raw tables -> staging -> star schema -> quality checks.

Every step is timed and written to ops.step_log; a run is a row in ops.load_run.
A failed step or a failed 'error' check marks the run as failed and exits non-zero.
"""
import csv
import logging
import pathlib
import time
from contextlib import contextmanager
from datetime import datetime

import pandas as pd

from . import config, db
from .rules import Matcher, search_text

log = logging.getLogger("svs")

CATALOG_COLUMNS = ["marca", "id", "nome", "categoria", "preco", "preco_lista", "cor", "lancamento",
                   "imagem", "url", "descricao", "coletado_em"]
RAW_CATALOG = ["brand", "product_id", "name", "category", "price", "list_price", "color", "release_date",
               "image_url", "url", "description", "collected_at", "in_stock"]
OPTIONAL = {"em_estoque"}  # added with the second collection; older files do not have it


class QualityError(RuntimeError):
    pass


def setup() -> None:
    """Create the database, schemas, tables, procedures and views; load seeds and dim_date."""
    db.ensure_database()
    with db.connect() as conn:
        for f in sorted(config.SQL_DIR.glob("0*.sql")):
            log.info("sql  %s", f.name)
            db.run_sql_file(conn, f)
        load_seeds(conn)
        n = db.proc_rows(conn, "EXEC dw.usp_load_dim_date")
        log.info("dim_date: %s new days", n)


def load_seeds(conn) -> None:
    """ref.* is replaced from data/seeds every time: the CSVs are the source of truth for rules."""
    def read(name):
        with open(config.SEEDS_DIR / name, encoding="utf-8", newline="") as f:
            return list(csv.DictReader(f))

    conn.execute("DELETE ref.term_rule; DELETE ref.garment_rule; DELETE ref.search_term;")
    terms = read("search_terms.csv")
    db.bulk_insert(conn, "ref.search_term", ["term", "term_group", "group_label", "shelf_note"],
                   [(t["term"], t["term_group"], t["group_label"], t["shelf_note"] or None) for t in terms])
    db.bulk_insert(conn, "ref.term_rule", ["term", "condition_no", "pattern"],
                   [(r["term"], int(r["condition_no"]), r["pattern"]) for r in read("term_rules.csv")])
    db.bulk_insert(conn, "ref.garment_rule", ["priority", "garment", "pattern"],
                   [(int(r["priority"]), r["garment"], r["pattern"]) for r in read("garment_rules.csv")])
    log.info("seeds: %s terms", len(terms))


class Run:
    def __init__(self, conn, source_dir: pathlib.Path):
        self.conn = conn
        self.source_dir = source_dir
        self.load_id = conn.execute(
            "INSERT ops.load_run (source_dir) OUTPUT inserted.load_id VALUES (?)", str(source_dir)
        ).fetchone()[0]
        conn.commit()

    @contextmanager
    def step(self, name: str):
        started = datetime.utcnow()
        t0 = time.perf_counter()
        box = {"rows": None}
        try:
            yield box
        except Exception as e:
            self.conn.rollback()
            self._log(name, started, None, "failed", str(e)[:2000])
            raise
        self._log(name, started, box["rows"], "success", None)
        log.info("%-22s %8s rows  %6.2fs", name, box["rows"] if box["rows"] is not None else "-",
                 time.perf_counter() - t0)

    def _log(self, name, started, rows, status, message):
        self.conn.execute(
            "INSERT ops.step_log (load_id, step, started_at, finished_at, rows_affected, status, message) "
            "VALUES (?, ?, ?, ?, ?, ?, ?)",
            self.load_id, name, started, datetime.utcnow(), rows, status, message)
        self.conn.commit()

    def finish(self, status: str, message: str | None = None):
        self.conn.execute("UPDATE ops.load_run SET finished_at = SYSUTCDATETIME(), status = ?, message = ? "
                          "WHERE load_id = ?", status, message, self.load_id)
        self.conn.commit()


def _read_csv(path: pathlib.Path, columns: list[str]) -> list[tuple]:
    """Read a CSV as text only (dtype=str): typing belongs to staging, so nothing is lost or guessed here.
    A file missing an expected column fails the run instead of loading NULLs silently."""
    df = pd.read_csv(path, dtype=str, keep_default_na=False, encoding="utf-8")
    for c in OPTIONAL & set(columns) - set(df.columns):
        df[c] = ""
    missing = set(columns) - set(df.columns)
    if missing:
        raise ValueError(f"{path.name}: missing columns {sorted(missing)}")
    # plain Python values for the ODBC driver: str or None, never NaN or numpy types
    return [(i, *(v if v != "" else None for v in row))
            for i, row in enumerate(df[columns].itertuples(index=False, name=None), 1)]


def extract_load_raw(run: Run) -> tuple[int, int]:
    """Load every CSV in the source folder as text into raw.* (nothing is parsed or dropped here)."""
    products, searches = [], []
    for path in sorted(run.source_dir.glob("*.csv")):
        if path.name == "trends.csv":
            searches += [(run.load_id, path.name, *r)
                         for r in _read_csv(path, ["grupo", "termo", "semana", "interesse"])]
        else:
            products += [(run.load_id, path.name, *r) for r in _read_csv(path, CATALOG_COLUMNS + ["em_estoque"])]
    if not products or not searches:
        raise FileNotFoundError(f"need catalog CSVs and trends.csv in {run.source_dir}")
    n1 = db.bulk_insert(run.conn, "raw.catalog_product", ["load_id", "source_file", "row_num", *RAW_CATALOG], products)
    n2 = db.bulk_insert(run.conn, "raw.search_trend",
                        ["load_id", "source_file", "row_num", "term_group", "term", "week", "interest"], searches)
    return n1, n2


def enrich(run: Run) -> int:
    """Apply the regex rules from ref.* to the staged products (SQL Server has no regex before 2025)."""
    c = run.conn
    matcher = Matcher(
        [tuple(r) for r in c.execute("SELECT term, condition_no, pattern FROM ref.term_rule")],
        [tuple(r) for r in c.execute("SELECT priority, garment, pattern FROM ref.garment_rule")],
    )
    enrichment, product_term = [], []
    for brand, nk, name, color, category, description in c.execute(
            "SELECT brand, product_nk, name, color, category, description FROM stg.product").fetchall():
        enrichment.append((brand, nk, matcher.garment(name)))
        text = search_text(name, color, category, description)
        product_term += [(brand, nk, t) for t in matcher.terms_for(text)]
    c.execute("TRUNCATE TABLE stg.product_enrichment; TRUNCATE TABLE stg.product_term;")
    db.bulk_insert(c, "stg.product_enrichment", ["brand", "product_nk", "garment"], enrichment)
    db.bulk_insert(c, "stg.product_term", ["brand", "product_nk", "term"], product_term)
    return len(product_term)


def run(source_dir: pathlib.Path) -> int:
    with db.connect() as conn:
        load_seeds(conn)
        r = Run(conn, source_dir.resolve())
        log.info("run %s from %s", r.load_id, r.source_dir)
        try:
            with r.step("extract_load_raw") as s:
                n1, n2 = extract_load_raw(r)
                s["rows"] = n1 + n2
            with r.step("stg_product") as s:
                s["rows"] = db.proc_rows(conn, "EXEC stg.usp_build_product ?", r.load_id)
            with r.step("stg_search") as s:
                s["rows"] = db.proc_rows(conn, "EXEC stg.usp_build_search ?", r.load_id)
            with r.step("enrich_rules") as s:
                s["rows"] = enrich(r)
            with r.step("dim_brand_term") as s:
                s["rows"] = db.proc_rows(conn, "EXEC dw.usp_load_dim_brand_term")
            with r.step("dim_product_scd2") as s:
                s["rows"] = db.proc_rows(conn, "EXEC dw.usp_load_dim_product")
            with r.step("facts") as s:
                s["rows"] = db.proc_rows(conn, "EXEC dw.usp_load_facts ?", r.load_id)
            with r.step("quality_checks") as s:
                checks = conn.execute("EXEC ops.usp_run_quality_checks ?", r.load_id).fetchall()
                conn.commit()
                s["rows"] = len(checks)
            for name, severity, failed, passed in checks:
                mark = "ok  " if passed else ("FAIL" if severity == "error" else "warn")
                log.info("  %s %-60s %s", mark, name, failed)
            errors = [c for c in checks if c[1] == "error" and not c[3]]
            if errors:
                raise QualityError(f"{len(errors)} quality check(s) failed: " + "; ".join(c[0] for c in errors))
        except Exception as e:
            r.finish("failed", str(e)[:2000])
            log.error("run %s failed: %s", r.load_id, e)
            return 1
        r.finish("success")
        log.info("run %s ok", r.load_id)
        return 0


def report() -> None:
    """Print the headline tables (the same views Power BI reads)."""
    with db.connect() as conn:
        def show(title, sql):
            cur = conn.execute(sql)
            cols = [d[0] for d in cur.description]
            rows = cur.fetchall()
            widths = [max(len(str(c)), *(len(str(r[i])) for r in rows)) for i, c in enumerate(cols)]
            print(f"\n{title}")
            print("  ".join(str(c).ljust(w) for c, w in zip(cols, widths)))
            for r in rows:
                print("  ".join(str(v).ljust(w) for v, w in zip(r, widths)))

        show("Last runs", "SELECT TOP 5 * FROM ops.v_run_summary ORDER BY load_id DESC")
        show("The gap", "SELECT term, change_pct, avg_share_pct, products_with_term, quadrant "
                        "FROM mart.v_gap ORDER BY change_pct DESC")
