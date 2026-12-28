# SQLiteNIF

SQLiteNIF lets Elixir callers open SQLite connections and run SQL on them.

## Language

**Connection**

A session with SQLite. Two connections to the same database have separate transactions and **prepared statements**.

**Prepared statement**

A single SQL statement compiled for a particular **connection**. It can be executed multiple times before finalization.

**Outstanding statement**

A **prepared statement** that has yet to be finalized. It remains outstanding even if it has never run, has finished running, or has been reset.
