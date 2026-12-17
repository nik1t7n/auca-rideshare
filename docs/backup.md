# Backup and recovery

## What can go wrong and what covers it

| Failure | Recovery |
|---|---|
| Someone deletes or corrupts data by mistake | restore yesterday's dump into a side database, copy the lost rows back |
| The disk or the server dies | restore the newest dump on a new server |
| A bad change at 14:05 must be undone to 14:04 (production only) | point-in-time recovery from a base backup plus archived WAL |

## Daily logical backup

[`scripts/backup.sh`](../scripts/backup.sh):

```bash
pg_dump -Fc -d rideshare -f backups/rideshare_YYYYmmdd_HHMMSS.dump
# keeps the newest 7 dumps, deletes older ones
```

- **Custom format (`-Fc`)**: compressed (128 KB for the whole demo database) and `pg_restore` can restore a single table from it.
- **Consistent**: `pg_dump` reads inside one snapshot, so the dump is a consistent picture even while the app is writing.
- **Rotation**: seven daily copies, so a mistake noticed within a week can still be undone.
- **Schedule** with cron or launchd: `0 3 * * * /path/to/auca-rideshare/scripts/backup.sh`.
- **Off the machine**: in production the dump is copied to another host or object storage; a backup on the same disk does not survive a disk failure.

Roles and their privileges live in the cluster, not in the database, so they are saved separately:

```bash
pg_dumpall --globals-only > backups/globals.sql
```

## Restore is tested, not assumed

[`scripts/restore.sh`](../scripts/restore.sh) never touches the live database. It restores into `rideshare_restore` and compares row counts of the main tables, the number of constraints and the number of triggers with the live database. A backup that has never been restored is not a backup.

Real output ([`backup_output.txt`](backup_output.txt)):

```text
backup: backups/rideshare_20261217_083413.dump (128K)
restored backups/rideshare_20261217_083413.dump into rideshare_restore
OK: every table, constraint and trigger matches rideshare
      t      | count
-------------+-------
 bookings    |  1510
 constraints |   110
 history     |  2798
 payments    |  1053
 reviews     |   706
 rides       |   900
 triggers    |     8
 users       |    41
```

After the check, switching to the copy is a rename (`ALTER DATABASE ... RENAME`) or a change of the connection string.

## Production: point-in-time recovery

Logical dumps lose everything since the last dump (up to a day). For a real service the plan is the one practised in lab 17:

1. `wal_level = replica`, `archive_mode = on`, `archive_command` copying each WAL segment to backup storage.
2. A weekly `pg_basebackup -D /backup/base -Fp -Xs -P`.
3. To recover: restore the base backup, set `restore_command` and `recovery_target_time = '... 14:04'`, create `recovery.signal`, start the server. PostgreSQL replays the WAL up to that moment.

This keeps data loss to seconds and allows undoing a mistake to the minute. The daily `pg_dump` stays as a second, independent copy that is easy to inspect.

## CSV import and export

- **Import**: the seed loads the 19 Bishkek places from [`db/seed/locations.csv`](../db/seed/locations.csv) with `\copy`.
- **Export**: every report page has a CSV button; the app streams it with `COPY (SELECT ...) TO STDOUT WITH CSV HEADER`, so large reports are never built in memory.
