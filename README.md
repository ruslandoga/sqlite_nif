Just a bunch of SQLite NIFs.

`open/2`, `prepare/2`, `prepare/3` and `fetch_all/1` return `{:ok, value}` on success.
Other operations have their own success results, such as `:ok` for `close/1`
and `{:row, row}` or `:done` for `step/1`.

SQLite failures return `{:error, %SQLiteNIF.Error{code: code, message: message}}`.
Check each result before continuing. Invalid arguments raise an exception.
There are no separate bang functions.

```elixir
Mix.install([{:sqlite_nif, github: "ruslandoga/sqlite_nif"}], force: true)

{:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])

{:ok, stmt} =
  SQLiteNIF.prepare(db, """
  SELECT * FROM (VALUES
    (112, 'Hello, ' || :database || '!', date(), -1.0),
    (105, 'Insert a lot of rows per batch', date('now', '-1 day'), 1.41421),
    (101, 'Sort your data based on your commonly-used queries', date('now', '+1 day'), 2.718),
    (115, 'Granules are the smallest chunks of data read', :day, :pi)
  )
  """)

:ok = SQLiteNIF.bind_text(stmt, SQLiteNIF.bind_parameter_index(stmt, ":database"), "ClickHouse")
:ok = SQLiteNIF.bind_float(stmt, SQLiteNIF.bind_parameter_index(stmt, ":pi"), 3.14159)
day = Date.to_iso8601(~D[2025-03-14])
:ok = SQLiteNIF.bind_text(stmt, SQLiteNIF.bind_parameter_index(stmt, ":day"), day)

{:ok, rows} = SQLiteNIF.fetch_all(stmt)
:ok = SQLiteNIF.finalize(stmt)
:ok = SQLiteNIF.close(db)

# Example output on 2025-06-05
IO.inspect(rows)
# [
#   [112, "Hello, ClickHouse!", "2025-06-05", -1.0],
#   [105, "Insert a lot of rows per batch", "2025-06-04", 1.41421],
#   [101, "Sort your data based on your commonly-used queries", "2025-06-06", 2.718],
#   [115, "Granules are the smallest chunks of data read", "2025-03-14", 3.14159]
# ]
```
