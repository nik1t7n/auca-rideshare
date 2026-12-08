"""SQL injection lab: the same ride search written three ways.

Level 1  vulnerable code + over-privileged connection (database owner)
Level 2  vulnerable code + least-privileged connection (rideshare_app)
Level 3  parameterised query + least-privileged connection   <- what the real app does

Every lab query runs inside a transaction that is always rolled back, so even a
successful attack never changes the demo database. The page exists only when
ENABLE_INJECTION_LAB=1 and only for admins.
"""
from __future__ import annotations

import os

import psycopg
from psycopg.rows import dict_row

from .db import pool

COLUMNS = "ride_id, origin, destination, driver_name, depart_at::text AS depart_at, price_som::text AS price"

PAYLOADS = [
    ("Normal search", "Asan"),
    ("Bypass the filter", "zzz' OR 1=1 --"),
    ("Steal password hashes", "zzz' UNION SELECT u.user_id, u.email::text, c.password_hash, u.full_name, 'x', 'x' FROM users u JOIN user_credentials c USING (user_id) --"),
    ("Stacked query: drop a table", "'; DROP TABLE payments CASCADE; --"),
    ("Stacked query: change prices", "'; UPDATE rides SET price_som = 0; --"),
]


def vulnerable_sql(q: str) -> str:
    # DO NOT DO THIS: user text is pasted into the SQL string.
    return (
        f"SELECT {COLUMNS} FROM ride_cards "
        f"WHERE status = 'scheduled' AND origin ILIKE '%{q}%' "
        f"ORDER BY depart_at LIMIT 20"
    )


SAFE_SQL = (
    f"SELECT {COLUMNS} FROM ride_cards "
    f"WHERE status = 'scheduled' AND origin ILIKE '%%' || %(q)s || '%%' "
    f"ORDER BY depart_at LIMIT 20"
)


def run(level: int, q: str) -> dict:
    result: dict = {"level": level, "q": q, "rows": [], "error": None, "statements": []}
    if level == 1:
        conn = psycopg.connect(os.environ["OWNER_DATABASE_URL"], row_factory=dict_row, autocommit=False)
        role_note = "database owner (superuser)"
        text, params = vulnerable_sql(q), None
    elif level == 2:
        conn = pool.getconn()
        role_note = "rideshare_app (least privilege)"
        text, params = vulnerable_sql(q), None
    else:
        conn = pool.getconn()
        role_note = "rideshare_app (least privilege)"
        text, params = SAFE_SQL, {"q": q}
    result["role"] = role_note
    result["sql"] = text if params is None else text.replace("%%", "%") + f"\n-- parameter q = {q!r}"
    try:
        conn.execute("SET LOCAL statement_timeout = '3s'")
        with conn.cursor() as cur:
            # psycopg sends a query without parameters through the simple protocol,
            # which (like most drivers) accepts several statements separated by ';'.
            cur.execute(text, params)
            while True:
                result["statements"].append(cur.statusmessage)
                if cur.description:
                    result["rows"] = cur.fetchall()
                if not cur.nextset():
                    break
    except psycopg.Error as exc:
        result["error"] = f"{type(exc).__name__}: {exc.diag.message_primary}"
    finally:
        conn.rollback()  # the lab never keeps any change
        if level == 1:
            conn.close()
        else:
            pool.putconn(conn)
    return result
