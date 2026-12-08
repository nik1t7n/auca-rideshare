"""Runs every attack from the SQL injection lab on all three levels and prints what happened.
Run: .venv/bin/python scripts/injection_demo.py   (writes nothing: every lab query is rolled back)"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from dotenv import load_dotenv  # noqa: E402

load_dotenv(Path(__file__).resolve().parent.parent / ".env")
from app import security_lab  # noqa: E402
from app.db import pool  # noqa: E402

pool.open(wait=True)
for name, payload in security_lab.PAYLOADS:
    print(f"\n### {name}\ninput: {payload}")
    for level in (1, 2, 3):
        r = security_lab.run(level, payload)
        if r["error"]:
            outcome = f"BLOCKED  {r['error']}"
        else:
            sample = ""
            if r["rows"]:
                leaked = [x for x in r["rows"] if "@" in str(x.get("origin"))]
                first = leaked[0] if leaked else r["rows"][0]
                if leaked:
                    sample = f" | {len(leaked)} stolen accounts, e.g."
                sample = (sample or " | first row:") + " " + ", ".join(f"{k}={str(v)[:28]}" for k, v in list(first.items())[:3])
            outcome = f"ran {' ; '.join(r['statements'])} -> {len(r['rows'])} rows{sample}"
        print(f"  level {level}: {outcome}")
pool.close()
