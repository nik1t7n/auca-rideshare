# SQL injection: attack and defence

SQL injection happens when text typed by a user becomes part of the SQL statement itself. The database cannot tell which part of the string the programmer wrote and which part the user typed, so a quote character in the input ends the programmer's string literal and everything after it runs as SQL.

This project shows the attack on its own data and shows which defence actually stops it.

## The vulnerable code

```python
# DO NOT DO THIS: user text is pasted into the SQL string.
def vulnerable_sql(q: str) -> str:
    return (
        f"SELECT ... FROM ride_cards "
        f"WHERE status = 'scheduled' AND origin ILIKE '%{q}%' "
        f"ORDER BY depart_at LIMIT 20"
    )
```

With `q = "zzz' OR 1=1 --"` the database receives:

```sql
SELECT ... FROM ride_cards
WHERE status = 'scheduled' AND origin ILIKE '%zzz' OR 1=1 --%' ORDER BY depart_at LIMIT 20
```

The quote closes the literal, `OR 1=1` makes the condition true for every row, and `--` comments out the rest.

## The safe code

```python
SAFE_SQL = (
    "SELECT ... FROM ride_cards "
    "WHERE status = 'scheduled' AND origin ILIKE '%%' || %(q)s || '%%' "
    "ORDER BY depart_at LIMIT 20"
)
conn.execute(SAFE_SQL, {"q": q})
```

psycopg sends the statement and the value separately (extended query protocol). The statement is parsed before the value arrives, so the value can only ever be data: `zzz' OR 1=1 --` is searched for as a literal place name and finds nothing.

## The lab: one search, three levels

The admin-only page `/security-lab` (enabled only with `ENABLE_INJECTION_LAB=1`) runs the same search three ways. `scripts/injection_demo.py` runs every attack against every level and prints the result.

| Level | Code | Database role |
|---|---|---|
| 1 | string-built SQL | database owner (what many tutorials use) |
| 2 | string-built SQL | `rideshare_app`, least privilege |
| 3 | parameterised SQL | `rideshare_app`, least privilege (what the real app does) |

Real results ([`injection_output.txt`](injection_output.txt)):

| Attack | Level 1 | Level 2 | Level 3 |
|---|---|---|---|
| Normal search `Asan` | 6 rides | 6 rides | 6 rides |
| Bypass the filter `zzz' OR 1=1 --` | all 900 rides | all 900 rides | 0 rows |
| Steal password hashes with `UNION SELECT ... FROM user_credentials` | **41 e-mails with bcrypt hashes** | blocked: permission denied for `user_credentials` | 0 rows |
| Stacked query `'; DROP TABLE payments CASCADE; --` | **table dropped** | blocked: must be owner of `payments` | 0 rows |
| Stacked query `'; UPDATE rides SET price_som = 0; --` | **900 prices zeroed** | **900 prices zeroed** | 0 rows |

Every lab query runs in a transaction that is always rolled back, so the demo database stays intact after the "drop" and the "update".

### What the table shows

- **Level 2 is not safe.** Least privilege stopped the hash theft and the `DROP`, but the app role must be able to update ride prices for drivers, so the injected `UPDATE` still destroyed every price. Privileges limit the damage; they do not remove the hole.
- **Only parameters remove the hole.** Level 3 rejects every payload with zero rows, because no payload ever becomes SQL.
- Stacked queries work because a statement without parameters goes through PostgreSQL's simple query protocol, which accepts several statements separated by `;`. A parameterised statement uses the extended protocol, which accepts exactly one.

| Level 1: hashes stolen | Level 2: blocked by privileges | Level 3: safe |
|---|---|---|
| ![](screenshots/12-lab-level1-stolen.png) | ![](screenshots/13-lab-level2-blocked.png) | ![](screenshots/14-lab-level3-safe.png) |

Level 2 still loses every price to the stacked `UPDATE`:

![](screenshots/15-lab-level2-stacked-update.png)

## Defence layers in the real application

1. **Parameters everywhere.** Every query in [`app/queries.py`](../app/queries.py) and [`app/reports.py`](../app/reports.py) uses `%(name)s` placeholders; no user value is ever formatted into SQL text.
2. **Whitelists for what cannot be a parameter.** Column names and `ORDER BY` cannot be bound as parameters. The sort order is chosen from a fixed dictionary of `psycopg.sql.SQL` fragments; an unknown value falls back to the default:
   ```python
   SORTS = {"time": sql.SQL("depart_at"), "price": sql.SQL("price_som, depart_at"), ...}
   order = SORTS.get(sort, SORTS["time"])
   ```
3. **Least privilege.** The app connects as `rideshare_app` ([`db/03_roles.sql`](../db/03_roles.sql)): `DELETE` only on driver applications and cars (never on trips, bookings, payments or history), no DDL, `UPDATE` only on the columns the app really changes (for example `rides.status`, `rides.price_som`, but not `users.role`), and a 5 s `statement_timeout`.
4. **Passwords out of reach.** `user_credentials` is not readable by the app role at all. Registration and login go through `SECURITY DEFINER` functions `register_user` and `authenticate`, which return only a user id. Hashes are bcrypt (`crypt(..., gen_salt('bf', 10))`), so even stolen hashes are slow to crack.
5. **Rules in the database.** `CHECK` constraints and triggers validate e-mails, phones, plates, seats and statuses regardless of which client sends the query.
6. **No raw errors to users.** `friendly_error` in [`app/db.py`](../app/db.py) maps constraint names to readable messages and hides everything else, so error text never leaks table or column names that would help an attacker.
7. **The lab itself is fenced.** It exists only when the flag is set, only for admins, and always rolls back.

## Checklist used for every query

- Is any user value inside the SQL string? It must be a parameter.
- Is any identifier or keyword chosen by the user? It must come from a whitelist.
- Could this role do more than this feature needs? Remove the privilege.
