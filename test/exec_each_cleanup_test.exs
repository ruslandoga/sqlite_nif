defmodule SQLiteNIF.ExecEachCleanupTest do
  use ExUnit.Case

  @types [:integer, :text]

  setup do
    {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])
    :ok = SQLiteNIF.exec(db, "create table t(id integer unique, name text)")
    {:ok, stmt} = SQLiteNIF.prepare(db, "insert into t values (?, ?)")
    {:ok, db: db, stmt: stmt}
  end

  test "autocommit rejects nonempty batches before binding or writing", %{db: db, stmt: stmt} do
    :ok = SQLiteNIF.bind_integer(stmt, 1, 42)
    :ok = SQLiteNIF.bind_text(stmt, 2, "original")

    for batch <- [[[1, "single"]], [[1, "first"], [1, "duplicate"], [2, "last"]]] do
      assert_raise ArgumentError, ~r/requires an explicit transaction/, fn ->
        SQLiteNIF.exec_each(stmt, @types, batch)
      end

      assert SQLiteNIF.total_changes(db) == 0
      assert rows(db) == []
    end

    assert :done = SQLiteNIF.step(stmt)
    assert rows(db) == [[42, "original"]]
  end

  test "another process can use the connection's deferred transaction", %{db: db, stmt: stmt} do
    :ok = SQLiteNIF.exec(db, "begin")
    task = Task.async(fn -> SQLiteNIF.exec_each(stmt, @types, [[1, "first"]]) end)
    assert :done = Task.await(task)
    assert :ok = SQLiteNIF.exec(db, "commit")
    assert rows(db) == [[1, "first"]]
  end

  test "the caller can roll back an outermost savepoint", %{db: db, stmt: stmt} do
    :ok = SQLiteNIF.exec(db, "savepoint batch")
    assert :done = SQLiteNIF.exec_each(stmt, @types, [[1, "first"]])
    assert rows(db) == [[1, "first"]]
    assert :ok = SQLiteNIF.exec(db, "rollback to batch")
    assert :ok = SQLiteNIF.exec(db, "release batch")
    assert rows(db) == []
  end

  test "success resets the statement and clears its bindings", %{db: db, stmt: stmt} do
    :ok = SQLiteNIF.exec(db, "begin immediate")
    assert :done = SQLiteNIF.exec_each(stmt, @types, [[1, "first"], [2, "last"]])

    assert :ok = SQLiteNIF.bind_integer(stmt, 1, 3)
    assert :done = SQLiteNIF.step(stmt)
    assert :ok = SQLiteNIF.exec(db, "commit")
    assert rows(db) == [[1, "first"], [2, "last"], [3, nil]]
  end

  test "a constraint violation leaves the statement ready for reuse", %{db: db, stmt: stmt} do
    :ok = SQLiteNIF.exec(db, "begin immediate")
    batch = [[1, "first"], [1, "duplicate"], [2, "skipped"]]

    assert {:error, %SQLiteNIF.Error{code: 19, message: "UNIQUE constraint failed: t.id"}} =
             SQLiteNIF.exec_each(stmt, @types, batch)

    assert rows(db) == [[1, "first"]]
    assert :ok = SQLiteNIF.exec(db, "rollback")
    assert rows(db) == []

    :ok = SQLiteNIF.exec(db, "begin")
    assert :ok = SQLiteNIF.bind_integer(stmt, 1, 3)
    assert :done = SQLiteNIF.step(stmt)
    assert :done = SQLiteNIF.exec_each(stmt, @types, [[1, "retry"]])
    assert :ok = SQLiteNIF.exec(db, "commit")
    assert rows(db) == [[1, "retry"], [3, nil]]
  end

  test "finalize/1 does not repeat the batch error", %{db: db, stmt: stmt} do
    :ok = SQLiteNIF.exec(db, "begin immediate")

    assert {:error, %SQLiteNIF.Error{code: 19}} =
             SQLiteNIF.exec_each(stmt, @types, [[1, "first"], [1, "duplicate"]])

    assert :ok = SQLiteNIF.finalize(stmt)
    assert :ok = SQLiteNIF.exec(db, "rollback")
  end

  test "an empty batch preserves existing bindings", %{db: db, stmt: stmt} do
    :ok = SQLiteNIF.bind_integer(stmt, 1, 42)
    :ok = SQLiteNIF.bind_text(stmt, 2, "original")

    assert :done = SQLiteNIF.exec_each(stmt, @types, [])
    assert SQLiteNIF.total_changes(db) == 0
    assert :done = SQLiteNIF.step(stmt)
    assert rows(db) == [[42, "original"]]
  end

  defp rows(db) do
    {:ok, stmt} = SQLiteNIF.prepare(db, "select * from t order by id")
    {:ok, rows} = SQLiteNIF.fetch_all(stmt)
    :ok = SQLiteNIF.finalize(stmt)
    rows
  end
end
