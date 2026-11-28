# Offline foundation — implementation slice 1

SQLite is the only selected local database. OfflineStore owns one connection per origin/account/organization; WAL, synchronous FULL, schema version and transactions are explicit. Data is in protected, backup-excluded application support once callers supply that root. Credentials remain in Keychain. The store exposes snapshot persistence, ordered immutable mutation insertion, atomic change/cursor application and durable media copy plus checksum.

This slice is deliberately not wired to the UI or session restoration yet. No offline capability is advertised to users. Next slices must wire account-scoped repository, define authenticated offline access and logout policy, implement sync transport and mutation lifecycle, conflict UI, media ticket recovery and background URLSession, recover orphan files after interrupted writes, and exercise device E2E. Cursor calls must be serialized by a sync engine; the store assumes pages are supplied in server order. Offline property/inspection creation is not supported by existing sync/push. No backend changes.

Tests: OfflineStoreTests (persistence/order/account isolation, cursor/tombstone, media reopen). Run in Xcode with Inspectly scheme, Debug simulator, Product > Test. Tests do not require a VPS. Device data protection and background behavior require later physical testing.
