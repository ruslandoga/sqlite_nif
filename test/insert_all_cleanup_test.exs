defmodule SQLiteNIF.InsertAllCleanupTest do
  use ExUnit.Case

  @types [:integer, :text]

  setup do
    {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])
    :ok = SQLiteNIF.exec(db, "create table t(id integer unique, name text)")
    {:ok, stmt} = SQLiteNIF.prepare(db, "insert into t values (?, ?)")
    {:ok, db: db, stmt: stmt}
  end

  test "success resets the statement and clears its bindings", %{db: db, stmt: stmt} do
    assert :done = SQLiteNIF.insert_all(stmt, @types, [[1, "first"], [2, "last"]])

    assert :ok = SQLiteNIF.bind_integer(stmt, 1, 3)
    assert :done = SQLiteNIF.step(stmt)
    assert rows(db) == [[1, "first"], [2, "last"], [3, nil]]
  end

  test "a constraint violation leaves the statement ready for reuse", %{db: db, stmt: stmt} do
    :ok = SQLiteNIF.exec(db, "begin immediate")
    batch = [[1, "first"], [1, "duplicate"], [2, "skipped"]]

    assert {:error, %SQLiteNIF.Error{code: 19, message: "UNIQUE constraint failed: t.id"}} =
             SQLiteNIF.insert_all(stmt, @types, batch)

    assert rows(db) == [[1, "first"]]
    assert :ok = SQLiteNIF.exec(db, "rollback")
    assert :ok = SQLiteNIF.bind_integer(stmt, 1, 1)
    assert :done = SQLiteNIF.step(stmt)
    assert rows(db) == [[1, nil]]
  end

  test "finalize/1 does not repeat the batch error", %{stmt: stmt} do
    assert {:error, %SQLiteNIF.Error{code: 19}} =
             SQLiteNIF.insert_all(stmt, @types, [[1, "first"], [1, "duplicate"]])

    assert :ok = SQLiteNIF.finalize(stmt)
  end

  test "an empty batch preserves existing bindings", %{db: db, stmt: stmt} do
    :ok = SQLiteNIF.bind_integer(stmt, 1, 42)
    :ok = SQLiteNIF.bind_text(stmt, 2, "original")

    assert :done = SQLiteNIF.insert_all(stmt, @types, [])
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
