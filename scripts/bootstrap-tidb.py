#!/usr/bin/env python3
"""One-time CTFd schema bootstrap for TiDB (and other MySQL-protocol servers).

Why this exists
---------------
CTFd 3.8.9 initialises a MySQL database by replaying *all* Alembic migrations
from revision 0001.  Migration b295b033364d hard-codes MySQL's auto-generated
foreign-key names (``awards_ibfk_1``, ``files_ibfk_1``, ...).  TiDB does not use
that naming scheme: it generates ``fk_1``, ``fk_2``, ... so the migration fails
with "Can't DROP 'awards_ibfk_1'".  The migration chain therefore cannot be
replayed against TiDB.

Fix: create the schema from the *current* SQLAlchemy models (exactly what CTFd
does for SQLite) and then stamp the Alembic head revision.  After that,
``flask db upgrade`` (run by the container entrypoint and by create_app) is a
no-op because the database already reports the head revision.

The script is idempotent: if `alembic_version` already contains a revision it
does nothing (so a future CTFd upgrade still runs real pending migrations).

Usage (inside the CTFd container):
    python /opt/ctfd-bootstrap/bootstrap.py

Environment:
    DATABASE_URL   required, e.g.
                   mysql+pymysql://user:pass@host:4000/ctfd?ssl_ca=/opt/ctfd-ca/tidb-ca.pem
    CTFD_ROOT      optional, path that contains the `CTFd` package and the
                   `migrations/` directory (default: current directory)
"""

from __future__ import annotations

import os
import re
import sys
import types
from pathlib import Path


def fail(message: str) -> "NoReturn":  # type: ignore[name-defined]
    print(f"ERROR: {message}", file=sys.stderr)
    raise SystemExit(1)


def parse_alembic_head(versions_dir: Path) -> str:
    """Find the single Alembic head by parsing revision/down_revision values.

    Parsing avoids importing the migration modules, several of which import
    CTFd's whole application stack.  This is safe because the CTFd version is
    pinned in docker-compose.yml.
    """
    revisions: dict[str, str] = {}
    parents: set[str] = set()

    revision_re = re.compile(r"^revision\s*=\s*[\"']([^\"']+)[\"']", re.MULTILINE)
    down_revision_re = re.compile(r"^down_revision\s*=\s*(.+)$", re.MULTILINE)

    for path in sorted(versions_dir.glob("*.py")):
        text = path.read_text(encoding="utf-8")
        match = revision_re.search(text)
        if not match:
            continue
        revisions[match.group(1)] = path.name
        down = down_revision_re.search(text)
        if down:
            parents.update(re.findall(r"[\"']([^\"']+)[\"']", down.group(1)))

    heads = sorted(set(revisions) - parents)
    if len(heads) != 1:
        fail(f"expected exactly one Alembic head, found {heads!r}")
    return heads[0]


def main() -> None:
    database_url = os.environ.get("DATABASE_URL", "").strip()
    if not database_url:
        fail("DATABASE_URL is not set")

    ctfd_root = Path(os.environ.get("CTFD_ROOT") or os.getcwd()).resolve()
    if not (ctfd_root / "CTFd" / "models" / "__init__.py").is_file():
        fail(f"{ctfd_root} does not look like a CTFd checkout (missing CTFd/models/__init__.py)")

    # Load CTFd.models without executing CTFd/__init__.py (which spins up the
    # full application stack).  Only the model metadata is needed here.
    package = types.ModuleType("CTFd")
    package.__path__ = [str(ctfd_root / "CTFd")]  # type: ignore[attr-defined]
    sys.modules["CTFd"] = package
    if str(ctfd_root) not in sys.path:
        sys.path.insert(0, str(ctfd_root))

    from flask import Flask
    from sqlalchemy import inspect, text

    from CTFd.models import db  # noqa: E402  (import after sys.modules setup)

    app = Flask("ctfd-tidb-bootstrap")
    app.config["SQLALCHEMY_DATABASE_URI"] = database_url
    app.config["SQLALCHEMY_TRACK_MODIFICATIONS"] = False
    db.init_app(app)

    head = parse_alembic_head(ctfd_root / "migrations" / "versions")

    with app.app_context():
        inspector = inspect(db.engine)
        already = False
        if inspector.has_table("alembic_version"):
            current = db.session.execute(
                text("SELECT version_num FROM alembic_version LIMIT 1")
            ).scalar()
            if current:
                already = True
                print(f"Database already initialised at Alembic revision {current}; nothing to do.")
                if current != head:
                    print(
                        f"NOTE: bundled CTFd expects head {head}. "
                        "A normal `flask db upgrade` will apply the remaining migrations."
                    )

        if not already:
            print("Creating CTFd schema from SQLAlchemy models (TiDB-safe)...")
            try:
                db.create_all()
            except Exception:
                # Two instances can boot at the same time on the very first
                # deploy. If the other one won the race, the tables exist and
                # we only need to stamp the head. Re-raise anything else.
                if not inspect(db.engine).has_table("users"):
                    raise
                print("Schema was created concurrently by another instance; continuing.")
            table_count = len(db.metadata.tables)
            db.session.execute(
                text(
                    "CREATE TABLE IF NOT EXISTS alembic_version ("
                    "version_num VARCHAR(32) NOT NULL, PRIMARY KEY (version_num))"
                )
            )
            db.session.execute(text("DELETE FROM alembic_version"))
            db.session.execute(
                text("INSERT INTO alembic_version (version_num) VALUES (:v)"),
                {"v": head},
            )
            db.session.commit()
            stored = db.session.execute(
                text("SELECT version_num FROM alembic_version LIMIT 1")
            ).scalar()
            if stored != head:
                fail(f"stamp verification failed: expected {head}, found {stored}")
            print(f"Created {table_count} tables and stamped Alembic head {head}.")
            print("`flask db upgrade` is now a no-op until CTFd is upgraded.")


if __name__ == "__main__":
    main()
