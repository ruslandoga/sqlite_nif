## Documentation

Keep explanations in the PR description. Add documentation to source files only when the user asks for it.

## Architecture

Consult relevant decisions in `docs/adr/` before changing existing behavior.

## Issues

Use GitHub Issues for specs and tickets.

## Verification

Verify claims independently before relying on them. For performance claims, reproduce the measurement locally and isolate the change under test. If you cannot verify a claim, say what you checked and what remains uncertain.

## Connection ownership

Use a connection and its prepared statements from one process at a time. Keep coordination between concurrent callers in SQLitePool.

For `exec_each/3` changes, check that invalid row lengths fail before any writes and that a constraint failure leaves the statement reusable. See `test/exec_each_validation_test.exs` and `test/exec_each_cleanup_test.exs`.
