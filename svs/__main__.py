"""Command line: python -m svs <setup|run|report>"""
import argparse
import logging
import pathlib
import sys

from . import config, pipeline


def main() -> int:
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
    p = argparse.ArgumentParser(prog="svs", description="Search vs. Shelf ETL")
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("setup", help="create database objects, load seeds and dim_date")
    r = sub.add_parser("run", help="load a folder of CSVs through raw -> stg -> dw")
    r.add_argument("--source", type=pathlib.Path, default=config.ROOT / "data" / "raw")
    sub.add_parser("report", help="print last runs and the gap table")
    a = p.parse_args()

    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)-5s %(message)s", datefmt="%H:%M:%S")
    if a.cmd == "setup":
        pipeline.setup()
        return 0
    if a.cmd == "run":
        return pipeline.run(a.source)
    pipeline.report()
    return 0


if __name__ == "__main__":
    sys.exit(main())
