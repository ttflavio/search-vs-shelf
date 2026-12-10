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


def scalar(sql):
    with db.connect() as c:
        return c.execute(sql).fetchone()[0]


def test_full_run_is_idempotent():
    pipeline.setup()
    assert pipeline.run(SAMPLE) == 0
    facts_1 = scalar("SELECT COUNT(*) FROM dw.fact_shelf_snapshot")
    dims_1 = scalar("SELECT COUNT(*) FROM dw.dim_product")

    assert pipeline.run(SAMPLE) == 0          # same input again
    assert scalar("SELECT COUNT(*) FROM dw.fact_shelf_snapshot") == facts_1 == 240
    assert scalar("SELECT COUNT(*) FROM dw.dim_product") == dims_1
    assert scalar("SELECT COUNT(*) FROM dw.fact_search_weekly") == 2100
    assert scalar("SELECT COUNT(*) FROM ops.quality_check WHERE severity = 'error' AND passed = 0") == 0
    assert scalar("SELECT COUNT(*) FROM mart.v_gap") > 0
