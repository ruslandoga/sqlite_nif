# Validate the whole batch before the first write

`exec_each/3` checks the prepared statement, binding types and every row in
Elixir before changing any bindings. The extra pass lets callers fix a malformed
row and retry without undoing earlier rows from that call. Errors identify the
row and parameter without including the value.

The statement must have no result columns. Waiting for the first result row
to detect `RETURNING` would let SQLite start the write before we reject it.

SQLite can still reject a valid row during execution. After validation,
`exec_each/3` checks that every nonempty batch runs in an
[explicit transaction](0004-require-explicit-transactions-for-batches.md).
