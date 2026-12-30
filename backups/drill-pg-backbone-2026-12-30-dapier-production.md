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
