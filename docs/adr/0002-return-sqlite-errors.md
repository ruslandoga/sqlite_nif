# Return SQLite errors to callers

SQLiteNIF returns `{:error, %SQLiteNIF.Error{code: code, message: message}}` for failures reported by SQLite. Callers can match on the code to handle lock contention, constraint violations or interruption. They can also raise the returned exception, so a separate set of bang functions would duplicate the API.

Invalid Elixir arguments raise exceptions. For example, a noninteger bind index raises `ArgumentError`, while an integer outside the statement's parameter range produces an error tuple with SQLite code 25. Operations that require a live handle raise for closed connections and finalized statements. Repeating `close/1` or `finalize/1` remains safe.

## Consequences

`open/2`, `prepare/2,3` and `fetch_all/1` wrap successful values in `{:ok, value}`. Commands retain their existing success atoms. Stepping retains its row and completion tags so callers can distinguish rows from completion in a single pattern match. Metadata queries keep their plain values.

Callers must check each result before continuing. Ignoring a failed `BEGIN IMMEDIATE` could allow subsequent writes to run outside the intended transaction. A bulk insert must return `:done` before the caller tries to commit.
