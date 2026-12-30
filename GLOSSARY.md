# SQLiteNIF

SQLiteNIF lets Elixir callers open SQLite connections and run SQL on them.

## Language

**Connection**

A session with SQLite. Two connections to the same database have separate transactions and **prepared statements**.

**Explicit transaction**

A transaction the caller starts on a **connection** with `BEGIN` or an outermost `SAVEPOINT`. Autocommit is off even before a deferred transaction reads or writes a table.

**Prepared statement**

A single SQL statement compiled for a particular **connection**. It can be executed multiple times before finalization.

**Statement completion**

SQLite has finished executing a **prepared statement** successfully. A write can return rows before completion. In an **explicit transaction**, the commit can still fail after every statement has completed.

**Outstanding statement**

A **prepared statement** that has yet to be finalized. It remains outstanding even if it has never run, has finished running, or has been reset.
