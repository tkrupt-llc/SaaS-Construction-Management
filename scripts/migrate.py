#!/usr/bin/env python3
"""Apply the database schema and migrations in order, recording each one.

Usage:
  python scripts/migrate.py               apply every file not yet applied
  python scripts/migrate.py --status      list applied and pending files
  python scripts/migrate.py --baseline    record every file as applied without running it
                                          (for a database built before tracking existed)

Files run in this order: supabase/schema_v4_6.sql, then supabase/migrations/*.sql
sorted by name. Each applied file is recorded in app_migrations.applied with a
checksum, so a file that changed after it was applied stops the run.

  python scripts/migrate.py --env-file backend/.env.test
                                          target another project's DATABASE_URL

Connection: DATABASE_URL from --env-file, else the environment, else backend/.env.
Requires the psql client on PATH.
"""
import argparse
import hashlib
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BASE_SCHEMA = ROOT / "supabase" / "schema_v4_6.sql"
MIGRATIONS_DIR = ROOT / "supabase" / "migrations"

# Outside public, so the REST API never exposes it.
TRACKING_SQL = """
CREATE SCHEMA IF NOT EXISTS app_migrations;
CREATE TABLE IF NOT EXISTS app_migrations.applied (
  name        TEXT        PRIMARY KEY,
  checksum    TEXT        NOT NULL,
  applied_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
"""


def database_url(env_file: Path | None) -> str:
    # An explicit --env-file wins over the environment; otherwise the environment
    # (CI) wins over backend/.env (local dev).
    url = None if env_file else os.environ.get("DATABASE_URL")
    env_file = env_file or ROOT / "backend" / ".env"
    if not url and env_file.exists():
        for line in env_file.read_text(encoding="utf-8").splitlines():
            match = re.match(r"\s*DATABASE_URL\s*=\s*(.+?)\s*$", line)
            if match and not line.lstrip().startswith("#"):
                url = match.group(1).strip("'\"")
    if not url:
        sys.exit("DATABASE_URL is not set (environment or backend/.env).")
    return url


def psql(url: str, *args: str) -> str:
    result = subprocess.run(
        ["psql", url, "-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1", *args],
        capture_output=True, text=True, encoding="utf-8",
    )
    if result.returncode != 0:
        sys.stderr.write(result.stdout + result.stderr)
        raise SystemExit(f"psql failed (exit {result.returncode}).")
    return result.stdout


def migration_files() -> list[tuple[str, Path]]:
    files = [(BASE_SCHEMA.name, BASE_SCHEMA)]
    files += [(f"migrations/{p.name}", p) for p in sorted(MIGRATIONS_DIR.glob("*.sql"))]
    for name, _ in files:
        if not re.fullmatch(r"[A-Za-z0-9_./-]+", name):
            sys.exit(f"Unexpected characters in migration file name: {name}")
    return files


def checksum(path: Path) -> str:
    # Line endings normalized, so a Windows checkout and CI agree.
    return hashlib.sha256(path.read_bytes().replace(b"\r\n", b"\n")).hexdigest()


def manages_own_transaction(path: Path) -> bool:
    return re.search(r"^\s*BEGIN\s*;", path.read_text(encoding="utf-8"), re.MULTILINE | re.IGNORECASE) is not None


def record_sql(name: str, digest: str) -> str:
    return (f"INSERT INTO app_migrations.applied (name, checksum) VALUES ('{name}', '{digest}') "
            "ON CONFLICT (name) DO NOTHING;")


def apply(url: str, name: str, path: Path, digest: str) -> None:
    # No statement timeout: the base schema is large. The record is written in the
    # same session; for files without their own BEGIN/COMMIT it is in the same
    # transaction as the file itself.
    args = ["-c", "SET statement_timeout = 0", "-f", str(path), "-c", record_sql(name, digest)]
    if not manages_own_transaction(path):
        args = ["--single-transaction", *args]
    psql(url, *args)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--status", action="store_true", help="list applied and pending files")
    mode.add_argument("--baseline", action="store_true", help="record all files as applied without running them")
    parser.add_argument("--env-file", type=Path, help="read DATABASE_URL from this file, e.g. backend/.env.test")
    options = parser.parse_args()

    if options.env_file and not options.env_file.exists():
        sys.exit(f"{options.env_file} not found.")
    url = database_url(options.env_file)
    psql(url, "-c", TRACKING_SQL)
    applied = dict(
        line.split("|", 1)
        for line in psql(url, "-F", "|", "-c", "SELECT name, checksum FROM app_migrations.applied").splitlines()
        if line
    )
    files = [(name, path, checksum(path)) for name, path in migration_files()]

    changed = [name for name, _, digest in files if name in applied and applied[name] != digest]
    if changed:
        sys.exit("These files changed after they were applied. Add a new migration instead of "
                 "editing an applied one:\n  " + "\n  ".join(changed))
    pending = [(name, path, digest) for name, path, digest in files if name not in applied]

    if options.status:
        for name, _, _ in files:
            print(f"{'applied' if name in applied else 'PENDING'}  {name}")
        return

    if options.baseline:
        for name, _, digest in pending:
            psql(url, "-c", record_sql(name, digest))
            print(f"recorded  {name}")
        print(f"Baseline complete: {len(pending)} file(s) recorded, none run.")
        return

    if not pending:
        print("Database is up to date.")
        return

    if pending[0][0] == BASE_SCHEMA.name:
        tables = int(psql(url, "-c", "SELECT count(*) FROM pg_tables WHERE schemaname = 'public'").strip())
        if tables:
            sys.exit(f"The public schema already has {tables} table(s) but no migrations are recorded. "
                     "If it was built from these files, run with --baseline first.")
    if any(name == BASE_SCHEMA.name for name, _, _ in pending) and pending[0][0] != BASE_SCHEMA.name:
        sys.exit("The base schema is pending after other files; the tracking table is inconsistent.")

    for name, path, digest in pending:
        print(f"applying  {name} ...", flush=True)
        apply(url, name, path, digest)
    print(f"Applied {len(pending)} file(s).")


if __name__ == "__main__":
    main()
