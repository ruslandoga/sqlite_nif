defmodule SQLiteNIF.ExecEachValidationTest do
  use ExUnit.Case

  setup do
    {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])
    :ok = SQLiteNIF.exec(db, "create table t(a, b default 'default')")
    {:ok, db: db}
  end

  test "checks the type list against SQLite's parameter count even for an empty batch", %{db: db} do
    {:ok, stmt} = SQLiteNIF.prepare(db, "insert into t values (:n, :n)")

    for types <- [:integer, [], [:integer, :integer], [:integer | :tail], [:unknown], [1]] do
      assert_raise ArgumentError, fn -> SQLiteNIF.exec_each(stmt, types, []) end
    end

    assert :done = SQLiteNIF.exec_each(stmt, [:integer], [])

    :ok = SQLiteNIF.exec(db, "begin")
    assert :done = SQLiteNIF.exec_each(stmt, [:integer], [[42]])
    :ok = SQLiteNIF.exec(db, "commit")
    assert rows(db) == [[42, 42]]

    :ok = SQLiteNIF.finalize(stmt)

    assert_raise SQLiteNIF.StatementFinalizedError, fn ->
      SQLiteNIF.exec_each(stmt, [:integer], [])
    end
  end

  test "counts unused parameter indexes and accepts both signed 64-bit limits", %{db: db} do
    {:ok, stmt} = SQLiteNIF.prepare(db, "insert into t(a) values (?2)")
    min = -0x8000_0000_0000_0000
    max = 0x7FFF_FFFF_FFFF_FFFF

    assert_raise ArgumentError, ~r/parameter 2: missing type/, fn ->
      SQLiteNIF.exec_each(stmt, [:integer], [[1]])
    end

    :ok = SQLiteNIF.exec(db, "begin")
    assert :done = SQLiteNIF.exec_each(stmt, [:integer, :integer], [[nil, min], [nil, max]])
    :ok = SQLiteNIF.exec(db, "commit")
    assert rows(db) == [[min, "default"], [max, "default"]]
  end

  test "executes a statement with no parameters once per empty row", %{db: db} do
    {:ok, stmt} = SQLiteNIF.prepare(db, "insert into t default values")

    assert_raise ArgumentError, ~r/extra value/, fn -> SQLiteNIF.exec_each(stmt, [], [[1]]) end
    assert_raise ArgumentError, ~r/transaction/, fn -> SQLiteNIF.exec_each(stmt, [], [[]]) end

    :ok = SQLiteNIF.exec(db, "begin")
    assert :done = SQLiteNIF.exec_each(stmt, [], [[], []])
    :ok = SQLiteNIF.exec(db, "commit")
    assert rows(db) == [[nil, "default"], [nil, "default"]]
  end

  test "checks list structure and row length before inserting any rows", %{db: db} do
    {:ok, stmt} = SQLiteNIF.prepare(db, "insert into t values (?, ?)")
    types = [:integer, :text]
    first = [1, "first"]

    for batch <- [:invalid, [first | :tail]] do
      assert_raise ArgumentError, ~r/proper list of rows/, fn ->
        SQLiteNIF.exec_each(stmt, types, batch)
      end
    end

    for second <- [:invalid, [], [2], [2, "second", nil], [2, "second" | :tail]] do
      assert_raise ArgumentError, ~r/row 2/, fn ->
        SQLiteNIF.exec_each(stmt, types, [first, second])
      end
    end

    assert SQLiteNIF.total_changes(db) == 0
  end

  test "reports the offending row and parameter without exposing values", %{db: db} do
    {:ok, stmt} = SQLiteNIF.prepare(db, "insert into t values (?, ?)")

    for {type, value} <- [
          {:integer, 1.0},
          {:integer, -0x8000_0000_0000_0001},
          {:integer, 0x8000_0000_0000_0000},
          {:float, 1},
          {:text, ["private"]},
          {:blob, <<1::1>>}
        ] do
      error =
        assert_raise ArgumentError, ~r/row 2, parameter 2/, fn ->
          SQLiteNIF.exec_each(stmt, [:text, type], [["first", nil], ["private", value]])
        end

      refute error.message =~ "private"
    end

    assert SQLiteNIF.total_changes(db) == 0
  end

  test "a bad batch preserves existing bindings and leaves rollback to the caller", %{db: db} do
    {:ok, stmt} = SQLiteNIF.prepare(db, "insert into t values (?, ?)")
    types = [:integer, :text]
    :ok = SQLiteNIF.exec(db, "begin immediate")
    :ok = SQLiteNIF.bind_integer(stmt, 1, 42)
    :ok = SQLiteNIF.bind_text(stmt, 2, "original")

    assert_raise ArgumentError, fn ->
      SQLiteNIF.exec_each(stmt, types, [[1, "first"], [2, false]])
    end

    assert :done = SQLiteNIF.step(stmt)
    assert rows(db) == [[42, "original"]]
    assert :ok = SQLiteNIF.exec(db, "rollback")

    :ok = SQLiteNIF.exec(db, "begin")
    assert :done = SQLiteNIF.exec_each(stmt, types, [[3, "retry"]])
    :ok = SQLiteNIF.exec(db, "commit")
    assert rows(db) == [[3, "retry"]]
  end

  test "rejects statements with result columns before executing any rows", %{db: db} do
    :ok = SQLiteNIF.exec(db, "begin immediate")

    for sql <- ["select ? where false", "insert into t(a) values (?) returning a"] do
      {:ok, stmt} = SQLiteNIF.prepare(db, sql)

      for batch <- [[], [[1]]] do
        assert_raise ArgumentError, fn -> SQLiteNIF.exec_each(stmt, [:integer], batch) end
      end
    end

    assert rows(db) == []
    :ok = SQLiteNIF.exec(db, "rollback")
  end

  test "rejecting RETURNING leaves a pending result available to the caller", %{db: db} do
    {:ok, stmt} = SQLiteNIF.prepare(db, "insert into t(a) values (1), (2) returning a")
    assert {:row, [first]} = SQLiteNIF.step(stmt)
    assert_raise ArgumentError, ~r/RETURNING/, fn -> SQLiteNIF.exec_each(stmt, [], [[]]) end
    assert {:row, [second]} = SQLiteNIF.step(stmt)
    assert :done = SQLiteNIF.step(stmt)
    assert Enum.sort([first, second]) == [1, 2]
    assert rows(db) == [[1, "default"], [2, "default"]]
  end

  defp rows(db) do
    {:ok, stmt} = SQLiteNIF.prepare(db, "select * from t order by rowid")
    {:ok, rows} = SQLiteNIF.fetch_all(stmt)
    :ok = SQLiteNIF.finalize(stmt)
    rows
  end
end
