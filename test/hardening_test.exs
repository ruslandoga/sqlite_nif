defmodule SQLiteNIF.HardeningTest do
  use ExUnit.Case

  setup do
    db = SQLiteNIF.open(":memory:", [:readwrite, :nomutex])
    %{db: db}
  end

  test "opens connections with defensive mode on and trusted schema off", %{db: db} do
    assert [[0]] = SQLiteNIF.fetch_all(SQLiteNIF.prepare(db, "pragma trusted_schema"))
    SQLiteNIF.exec(db, "pragma schema_version = 42")
    assert [[0]] = SQLiteNIF.fetch_all(SQLiteNIF.prepare(db, "pragma schema_version"))

    assert_raise SQLiteNIF.Error, ~r/not authorized/, fn ->
      SQLiteNIF.exec(db, "select load_extension('disabled')")
    end
  end

  @tag :tmp_dir
  test "failed opens return a SQLite error", %{tmp_dir: dir} do
    path = Path.join(dir, "missing.db")
    error = assert_raise SQLiteNIF.Error, fn -> SQLiteNIF.open(path, [:readonly]) end
    assert error.code == 14
    refute File.exists?(path)
  end

  test "rejects SQL without a statement", %{db: db} do
    for sql <- ["", " \n", ";", "-- comment", "/* comment */;"] do
      assert_raise ArgumentError, fn -> SQLiteNIF.prepare(db, sql) end
    end

    assert [[1]] = SQLiteNIF.fetch_all(SQLiteNIF.prepare(db, "-- comment\nselect 1"))
  end

  test "rejects zero bytes in strings that SQLite would truncate", %{db: db} do
    stmt = SQLiteNIF.prepare(db, "select :name")
    assert_raise ArgumentError, fn -> SQLiteNIF.open(":memory:\0suffix", [:readwrite]) end
    assert_raise ArgumentError, fn -> SQLiteNIF.bind_parameter_index(stmt, ":name\0suffix") end
    assert_raise ArgumentError, fn -> SQLiteNIF.prepare(db, "select 1\0suffix") end
    assert_raise ArgumentError, fn -> SQLiteNIF.exec(db, "begin\0suffix") end
    assert SQLiteNIF.get_autocommit(db) == 1
  end

  test "preserves empty values, embedded zero bytes and NULL as distinct values", %{db: db} do
    stmt = SQLiteNIF.prepare(db, "select typeof(?1), ?1, typeof(?2), ?2, null")

    for value <- ["", "a\0b"] do
      SQLiteNIF.bind_text(stmt, 1, value)
      SQLiteNIF.bind_blob(stmt, 2, value)
      assert [["text", ^value, "blob", ^value, nil]] = SQLiteNIF.fetch_all(stmt)
    end
  end

  test "checks column and parameter indices", %{db: db} do
    stmt = SQLiteNIF.prepare(db, "select ?")

    for idx <- [-2_147_483_648, -1, 1, 2_147_483_647] do
      assert_raise ArgumentError, fn -> SQLiteNIF.column_name(stmt, idx) end
    end

    for idx <- [-2_147_483_648, -1, 0, 2, 2_147_483_647] do
      error = assert_raise SQLiteNIF.Error, fn -> SQLiteNIF.bind_null(stmt, idx) end
      assert error.code == 25
    end
  end

  test "zero-column statements return empty lists", %{db: db} do
    stmt = SQLiteNIF.prepare(db, "create table if not exists items(value)")
    assert [] = SQLiteNIF.column_names(stmt)
    assert [] = SQLiteNIF.fetch_all(stmt)
    assert {:done, []} = SQLiteNIF.step(stmt, 1)
  end

  test "reads the actual row shape after SQLite recompiles a statement", %{db: db} do
    SQLiteNIF.exec(db, "create table items(a); insert into items values(1)")
    stmt = SQLiteNIF.prepare(db, "select * from items")
    SQLiteNIF.exec(db, "alter table items add column b default 2")
    assert [[1, 2]] = SQLiteNIF.fetch_all(stmt)
    SQLiteNIF.exec(db, "alter table items drop column a")
    assert {:done, [[2]]} = SQLiteNIF.step(stmt, 2)
    assert ["b"] = SQLiteNIF.column_names(stmt)
  end

  test "closing twice is safe and only cleanup remains available", %{db: db} do
    stmt = SQLiteNIF.prepare(db, "select 1")
    assert :ok = SQLiteNIF.close(db)
    assert :ok = SQLiteNIF.close(db)
    assert_raise ArgumentError, fn -> SQLiteNIF.prepare(db, "select 1") end
    assert_raise ArgumentError, fn -> SQLiteNIF.exec(db, "select 1") end
    assert_raise ArgumentError, fn -> SQLiteNIF.interrupt(db) end
    assert_raise ArgumentError, fn -> SQLiteNIF.changes(db) end
    assert_raise ArgumentError, fn -> SQLiteNIF.enable_load_extension(db, true) end
    assert_raise ArgumentError, fn -> SQLiteNIF.fetch_all(stmt) end
    assert :ok = SQLiteNIF.finalize(stmt)
    assert :ok = SQLiteNIF.finalize(stmt)
  end

  test "finalized statements reject reads, writes and metadata calls", %{db: db} do
    stmt = SQLiteNIF.prepare(db, "select ?")
    assert :ok = SQLiteNIF.finalize(stmt)
    assert :ok = SQLiteNIF.finalize(stmt)
    assert_raise ArgumentError, fn -> SQLiteNIF.step(stmt) end
    assert_raise ArgumentError, fn -> SQLiteNIF.unsafe_step(stmt, 0) end
    assert_raise ArgumentError, fn -> SQLiteNIF.reset(stmt) end
    assert_raise ArgumentError, fn -> SQLiteNIF.insert_all(stmt, [:text], []) end
    assert_raise ArgumentError, fn -> SQLiteNIF.bind_integer(stmt, 1, 1) end
    assert_raise ArgumentError, fn -> SQLiteNIF.column_names(stmt) end
    assert_raise ArgumentError, fn -> SQLiteNIF.expanded_sql(stmt) end
    assert [[2]] = SQLiteNIF.fetch_all(SQLiteNIF.prepare(db, "select 2"))
  end

  test "a statement keeps its connection alive when its creator exits" do
    stmt =
      Task.async(fn ->
        db = SQLiteNIF.open(":memory:", [:readonly])
        SQLiteNIF.prepare(db, "select 1")
      end)
      |> Task.await()

    assert [[1]] = SQLiteNIF.fetch_all(stmt)
    assert :ok = SQLiteNIF.finalize(stmt)
  end

  test "concurrent calls on a shared statement each see a complete result", %{db: db} do
    stmt =
      SQLiteNIF.prepare(db, """
      with recursive numbers(n) as (
        values(1) union all select n+1 from numbers where n < 1000
      ) select n from numbers
      """)

    expected = for n <- 1..1000, do: [n]

    1..24
    |> Task.async_stream(fn _ -> SQLiteNIF.fetch_all(stmt) end, max_concurrency: 8)
    |> Enum.each(fn result -> assert {:ok, ^expected} = result end)
  end

  test "concurrent cleanup leaves shared handles closed", %{db: db} do
    stmt = SQLiteNIF.prepare(db, "select 1 as value")

    readers =
      for _ <- 1..8 do
        Task.async(fn ->
          try do
            assert ["value"] = SQLiteNIF.column_names(stmt)
            assert [[1]] = SQLiteNIF.fetch_all(stmt)
            assert :ok = SQLiteNIF.interrupt(db)
          rescue
            ArgumentError -> :closed
            error in SQLiteNIF.Error -> assert error.code == 9
          end
        end)
      end

    closers = for _ <- 1..4, do: Task.async(fn -> SQLiteNIF.close(db) end)
    finalizers = for _ <- 1..4, do: Task.async(fn -> SQLiteNIF.finalize(stmt) end)
    assert Enum.all?(Task.await_many(closers ++ finalizers), &(&1 == :ok))
    Task.await_many(readers)
    assert_raise ArgumentError, fn -> SQLiteNIF.step(stmt) end
    assert_raise ArgumentError, fn -> SQLiteNIF.interrupt(db) end
  end
end
