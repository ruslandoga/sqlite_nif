# Require an explicit transaction for nonempty batches

In autocommit mode, SQLite can commit the first row before a duplicate
in the second row stops `exec_each/3`. Requiring an explicit transaction
even for one row lets callers change the batch size without changing
how they handle failures. An empty batch executes nothing.

`exec_each/3` checks once before the first row that autocommit is off
on the prepared statement's connection. A deferred `BEGIN` and an
outermost `SAVEPOINT` both qualify before the first write. Processes
that share a connection must coordinate access throughout the transaction.

The caller decides which writes belong together, so the caller runs
`BEGIN` and checks the result of `COMMIT` after `:done`. If a batch or
commit fails, the caller can roll back any transaction SQLite left open.
