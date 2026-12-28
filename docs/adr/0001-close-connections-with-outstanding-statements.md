# Require callers to finalize statements before closing a connection

Explicit `close/1` uses `sqlite3_close()` so callers learn about outstanding statements while they can still finalize them and retry. Previously, `sqlite3_close_v2()` returned success even when a statement kept a transaction or lock alive. Enumerating and finalizing statements inside `close/1` would invalidate references that callers still hold.

The connection destructor keeps `sqlite3_close_v2()` as a fallback because there is no caller to retry a failed close. Each outstanding statement keeps its connection alive until finalization. Calling `sqlite3_close_v2()` earlier would let SQLite defer deallocation, but the statement could lose error details or fail to recompile after a schema change.
