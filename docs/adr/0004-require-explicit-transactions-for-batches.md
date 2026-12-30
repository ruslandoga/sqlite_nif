# Require an explicit transaction for nonempty batches

In autocommit mode, SQLite can commit earlier rows before a later row fails.
`exec_each/3` checks that autocommit is off before the first row. The caller
controls commit and rollback.
