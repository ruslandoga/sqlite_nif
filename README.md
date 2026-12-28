Just a bunch of SQLite NIFs.

```elixir
Mix.install([{:sqlite_nif, github: "ruslandoga/sqlite_nif"}], force: true)

db = SQLiteNIF.open(":memory:", [:readwrite])

stmt =
  SQLiteNIF.prepare(db, """
  SELECT * FROM (VALUES
    (112, 'Hello, ' || :database || '!', date(), -1.0),
    (105, 'Insert a lot of rows per batch', date('now', '-1 day'), 1.41421),
    (101, 'Sort your data based on your commonly-used queries', date('now', '+1 day'), 2.718),
    (115, 'Granules are the smallest chunks of data read', :day, :pi)
  )
  """)

SQLiteNIF.bind_text(stmt, SQLiteNIF.bind_parameter_index(stmt, ":database"), "ClickHouse")
SQLiteNIF.bind_float(stmt, SQLiteNIF.bind_parameter_index(stmt, ":pi"), 3.14159)
SQLiteNIF.bind_text(stmt, SQLiteNIF.bind_parameter_index(stmt, ":day"), Date.to_iso8601(~D[2025-03-14]))

SQLiteNIF.fetch_all(stmt)
# [
#   [112, "Hello, ClickHouse!", "2025-06-05", -1.0],
#   [105, "Insert a lot of rows per batch", "2025-06-04", 1.41421],
#   [101, "Sort your data based on your commonly-used queries", "2025-06-06", 2.718],
#   [115, "Granules are the smallest chunks of data read", "2025-03-14", 3.14159]
# ]

SQLiteNIF.finalize(stmt)
SQLiteNIF.close(db)
```
