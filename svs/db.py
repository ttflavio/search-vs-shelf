"""Thin helpers over pyodbc: connect, run .sql files with GO batches, bulk insert."""
import re
import pyodbc

from . import config


def connect(database: str | None = None, autocommit: bool = False) -> pyodbc.Connection:
    return pyodbc.connect(config.connection_string(database), autocommit=autocommit)


def ensure_database():
    with connect("master", autocommit=True) as c:
        c.execute(f"IF DB_ID(N'{config.DATABASE}') IS NULL CREATE DATABASE [{config.DATABASE}]")


def run_sql_file(conn: pyodbc.Connection, path) -> None:
    text = path.read_text(encoding="utf-8")
    for batch in re.split(r"^\s*GO\s*$", text, flags=re.M | re.I):
        if batch.strip():
            conn.execute(batch)
    conn.commit()


def proc_rows(conn: pyodbc.Connection, sql: str, *params) -> int:
    """Run a procedure that ends with SELECT rows_affected and return that number."""
    cur = conn.execute(sql, *params)
    row = cur.fetchone()
    while cur.nextset():
        pass
    conn.commit()
    return int(row[0]) if row else 0


def bulk_insert(conn: pyodbc.Connection, table: str, columns: list[str], rows: list[tuple]) -> int:
    if not rows:
        return 0
    cur = conn.cursor()
    cur.fast_executemany = True
    cols = ", ".join(columns)
    marks = ", ".join("?" * len(columns))
    cur.executemany(f"INSERT {table} ({cols}) VALUES ({marks})", rows)
    conn.commit()
    return len(rows)
