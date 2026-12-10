"""Connection settings from environment variables (see .env.example)."""
import os
import pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
SQL_DIR = ROOT / "sql"
SEEDS_DIR = ROOT / "data" / "seeds"


def _load_dotenv():
    env = ROOT / ".env"
    if env.exists():
        for line in env.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                os.environ.setdefault(k.strip(), v.strip())


_load_dotenv()

SERVER = os.getenv("SVS_SERVER", r"localhost\SQLEXPRESS")
DATABASE = os.getenv("SVS_DATABASE", "SearchVsShelf")
DRIVER = os.getenv("SVS_DRIVER", "ODBC Driver 17 for SQL Server")
USER = os.getenv("SVS_USER")          # empty = Windows authentication
PASSWORD = os.getenv("SVS_PASSWORD")


def connection_string(database: str | None = None) -> str:
    auth = f"UID={USER};PWD={PASSWORD}" if USER else "Trusted_Connection=yes"
    return (f"DRIVER={{{DRIVER}}};SERVER={SERVER};DATABASE={database or DATABASE};"
            f"{auth};TrustServerCertificate=yes")
