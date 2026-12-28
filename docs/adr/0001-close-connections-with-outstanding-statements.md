# Require callers to finalize statements before closing a connection

Explicit `close/1` uses `sqlite3_close()` so callers learn about outstanding statements while they can still finalize them and retry. Previously, `sqlite3_close_v2()` returned success even when a statement kept a transaction or lock alive. Enumerating and finalizing statements inside `close/1` would invalidate references that callers still hold.

The connection destructor keeps `sqlite3_close_v2()` because garbage collection can release resources in either order. SQLite can then release the connection after the last statement is finalized without requiring a caller to retry.
