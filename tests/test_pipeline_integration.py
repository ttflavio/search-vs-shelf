"""End-to-end run against a real SQL Server (local or the CI service container).
Skipped when no server is reachable. Uses the 60-products-per-brand sample."""
import os
import pathlib

import pytest

from svs import config, db, pipeline

SAMPLE = pathlib.Path(__file__).resolve().parent.parent / "data" / "sample"


def _server_up():
    try:
        db.connect("master").close()
        return True
    except Exception:
        return False


pytestmark = pytest.mark.skipif(
    not _server_up() or not os.getenv("SVS_DATABASE", "").endswith("_test"),
    reason="needs SQL Server and SVS_DATABASE ending in _test (never touches the real database)")


@pytest.fixture(scope="module", autouse=True)
def fresh_database():
    """Start from an empty test database every time."""
    with db.connect("master", autocommit=True) as c:
        c.execute(f"IF DB_ID('{config.DATABASE}') IS NOT NULL BEGIN "
                  f"ALTER DATABASE [{config.DATABASE}] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
                  f"DROP DATABASE [{config.DATABASE}] END")
    pipeline.setup()


def scalar(sql):
    with db.connect() as c:
        return c.execute(sql).fetchone()[0]


def test_full_run_is_idempotent():
    assert pipeline.run(SAMPLE) == 0
    facts_1 = scalar("SELECT COUNT(*) FROM dw.fact_shelf_snapshot")
    dims_1 = scalar("SELECT COUNT(*) FROM dw.dim_product")

    assert pipeline.run(SAMPLE) == 0          # same input again
    assert scalar("SELECT COUNT(*) FROM dw.fact_shelf_snapshot") == facts_1 == 240
    assert scalar("SELECT COUNT(*) FROM dw.dim_product") == dims_1
    assert scalar("SELECT COUNT(*) FROM dw.fact_search_weekly") == 2100
    assert scalar("SELECT COUNT(*) FROM ops.quality_check WHERE severity = 'error' AND passed = 0") == 0
    assert scalar("SELECT COUNT(*) FROM mart.v_gap") > 0


def test_second_snapshot_tracks_history(tmp_path):
    """A later collection where 5 products per brand left and 2 got 10% dearer."""
    import csv
    for f in SAMPLE.glob("*.csv"):
        rows = list(csv.DictReader(open(f, encoding="utf-8")))
        if f.name != "trends.csv":
            rows = rows[5:] if f.name != "shein.csv" else rows
            for i, r in enumerate(rows):
                r["coletado_em"] = "2026-12-31"
                if i < 2 and r["preco"]:
                    r["preco"] = str(round(float(r["preco"]) * 1.1, 2))
        with open(tmp_path / f.name, "w", encoding="utf-8", newline="") as o:
            w = csv.DictWriter(o, fieldnames=rows[0].keys())
            w.writeheader()
            w.writerows(rows)

    assert pipeline.run(tmp_path) == 0
    assert scalar("SELECT COUNT(*) FROM mart.v_product_two_snapshots WHERE change = 'left the shelf'") == 15
    assert scalar("SELECT COUNT(*) FROM mart.v_product_two_snapshots WHERE change = 'price up'") == 6
    # the changed products got a second SCD2 version; the old one is closed the day before
    assert scalar("SELECT COUNT(*) FROM dw.dim_product WHERE is_current = 0 AND valid_to = '2026-12-30'") == 6
    assert scalar("SELECT COUNT(*) FROM ops.quality_check q JOIN ops.load_run r ON r.load_id = q.load_id "
                  "WHERE q.severity = 'error' AND q.passed = 0") == 0
