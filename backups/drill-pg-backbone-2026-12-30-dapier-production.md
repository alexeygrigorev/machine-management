# Restore proof of the live Dapier database, 30 December 2026

Dapier opened on contabo-b at 08:35 UTC. The whole pg-backbone instance was
rebuilt on RMTHZ from the Storagebox only, to 08:28:24 UTC: after the final
import, before the first production write.

- Source: base `20261229T121916Z-f5d2bb` plus 557 WAL segments, every file
  checked against its recorded SHA-256.
- Copy and verify: 29 s. Extract and replay: 275 s.
- Replay stopped before the transaction of 08:28:24.556 UTC. The last one
  applied was committed at 08:28:22.507 UTC.
- Data: all 18 source tables, 904,278 rows. Row counts and content digests
  equal the values the Dapier head recorded at opening, with the same query.
- Structure: 49 indexes, 97 constraints, table owners and grants equal live.

Not covered: decrypting stored credentials (the Dapier head checks this, the
key is kept away from the backups), and writes after 08:28:24 UTC.
Replay time grows with the WAL since the last weekly base (Sunday 03:00).

## Restore from the nightly logical dump, 31 December 2026

The scheduled dump of 01:27 UTC (519 MB) restored all data (918,145 rows,
50 indexes, 97 constraints), but all 24 row policies failed: `pg_dump` does not
include roles and the policies name them. Services restored that way could not
read their rows. Base and WAL restores were never affected.

Fix: every pg-backbone dump now stores the role definitions, without
passwords, as `roles_sql` in `metadata.json`. Proof with a new dump
(`dapier-20261231T015503Z-c96c03`), taken from the Storagebox and restored with
the steps in `backups/README.md`: `pg_restore --exit-on-error` clean in 114 s,
918,393 rows. 24 policies, 27 functions, 50 indexes, 97 constraints and the
effective owners and permissions of 41 relations equal live. Dumps taken
before this one have no `roles_sql`. Service passwords must be set again.
