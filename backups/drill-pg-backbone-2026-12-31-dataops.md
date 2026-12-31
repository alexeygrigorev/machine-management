# Restore proof of the DataOps database, 31 December 2026

The scheduled nightly dump `dataops-20261231T012502Z-1e4381` (1,004,273,456
bytes, SHA-256 `216f70c1bf02...`) was copied from the Storagebox, checked, and
restored on RMTHZ in a container without network.

- `pg_restore --exit-on-error`: clean in 28 s.
- 70 tables in 13 schemas, 555,713 rows. Row counts and content digests of
  every table, 285 indexes and 200 constraints equal the live database.
- Largest: `t4_pg` 226,035 rows, `t4_full_1230` 185,743, `dataops_v1` 136,499,
  `t4_stream_hold` 7,148.
- This dump predates `roles_sql`; roles came from the 01:55 UTC `dapier` dump of
  the same instance. Later dumps carry their own.
- Not compared: owners, grants and row policies. DataOps is not live yet, so
  this is a staging proof. Repeat it after the production load.
- The restored copy was deleted after the comparison.
