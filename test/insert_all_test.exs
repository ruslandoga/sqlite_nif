defmodule SQLiteNIF.InsertAllTest do
  use ExUnit.Case

  setup do
    db = SQLiteNIF.open(":memory:", [:readwrite])
    SQLiteNIF.exec(db, "create table items(id integer unique, name text) strict")
    insert = SQLiteNIF.prepare(db, "insert into items values (?, ?)")
    items = SQLiteNIF.prepare(db, "select * from items order by rowid")
    SQLiteNIF.exec(db, "begin")
    %{db: db, insert: insert, items: items}
  end

  test "requires one supported type per parameter, even for empty batches", %{insert: insert} do
    for types <- [
          nil,
          [],
          [:integer],
          [:integer, :text, :blob],
          [:integer, :bad],
          [:integer | :text]
        ] do
      assert_raise ArgumentError, fn -> SQLiteNIF.insert_all(insert, types, []) end
    end

    assert :done = SQLiteNIF.insert_all(insert, [:integer, :text], [])
  end

  test "rejects malformed rows before inserting or changing bindings", %{
    insert: insert,
    items: items
  } do
    SQLiteNIF.bind_integer(insert, 1, 42)
    SQLiteNIF.bind_text(insert, 2, "original")
    valid = [1, "first"]

    for rows <- [
          :invalid,
          [valid | :invalid],
          [valid, nil],
          [valid, [2]],
          [valid, [2, "second", nil]],
          [valid, [2, "second" | :invalid]],
          [valid, [9_223_372_036_854_775_808, "second"]],
          [valid, [2, 3]]
        ] do
      assert_raise ArgumentError, fn -> SQLiteNIF.insert_all(insert, [:integer, :text], rows) end
    end

    assert [] = SQLiteNIF.fetch_all(items)
    assert :done = SQLiteNIF.step(insert)
    assert [[42, "original"]] = SQLiteNIF.fetch_all(items)
  end

  test "supports statements with no parameters", %{db: db, items: items} do
    insert = SQLiteNIF.prepare(db, "insert into items default values")
    assert :done = SQLiteNIF.insert_all(insert, [], [[], []])
    assert [[nil, nil], [nil, nil]] = SQLiteNIF.fetch_all(items)
  end

  test "rejects RETURNING before the first write", %{db: db, items: items} do
    stmt = SQLiteNIF.prepare(db, "insert into items(name) values(?) returning id")
    assert_raise ArgumentError, fn -> SQLiteNIF.insert_all(stmt, [:text], [["first"]]) end
    assert [] = SQLiteNIF.fetch_all(items)
  end

  test "allows rebinding after the last row", %{insert: insert, items: items} do
    assert :done = SQLiteNIF.insert_all(insert, [:integer, :text], [[1, "first"]])
    assert :ok = SQLiteNIF.bind_integer(insert, 1, 2)
    assert :ok = SQLiteNIF.bind_text(insert, 2, "second")
    assert :done = SQLiteNIF.step(insert)
    assert [[1, "first"], [2, "second"]] = SQLiteNIF.fetch_all(items)
  end

  test "leaves the transaction and statement usable after a SQLite error", %{
    insert: insert,
    items: items
  } do
    assert_raise SQLiteNIF.Error, ~r/UNIQUE/, fn ->
      SQLiteNIF.insert_all(insert, [:integer, :text], [[1, "first"], [1, "duplicate"]])
    end

    assert :done = SQLiteNIF.insert_all(insert, [:integer, :text], [[2, ""]])
    assert [[1, "first"], [2, ""]] = SQLiteNIF.fetch_all(items)
  end
end
