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

  test "callers can hand off exclusive access between processes", %{db: db} do
    stmt = SQLiteNIF.prepare(db, "select ?")

    for value <- 1..10 do
      task =
        Task.async(fn ->
          :ok = SQLiteNIF.bind_integer(stmt, 1, value)
          SQLiteNIF.fetch_all(stmt)
        end)

      assert [[^value]] = Task.await(task)
    end

    assert :ok = SQLiteNIF.finalize(stmt)
    assert :ok = SQLiteNIF.close(db)
  end

  test "statements can be finalized in any order", %{db: db} do
    [first, second, third, fourth] = for n <- 1..4, do: SQLiteNIF.prepare(db, "select #{n}")
    assert :ok = SQLiteNIF.finalize(second)
    assert :ok = SQLiteNIF.finalize(fourth)
    assert :ok = SQLiteNIF.finalize(first)
    assert [[3]] = SQLiteNIF.fetch_all(third)
    assert :ok = SQLiteNIF.close(db)
    assert :ok = SQLiteNIF.finalize(third)
  end

  @sqlite_busy 5

  describe "cursor ownership" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      path = Path.join(dir, "cursor.db")
      reader = SQLiteNIF.open(path, [:readwrite, :create, :nomutex])
      writer = SQLiteNIF.open(path, [:readwrite])
      SQLiteNIF.exec(reader, "create table items(n); insert into items values (1), (2)")
      %{reader: reader, writer: writer}
    end

    test "finalizing before checkin releases the read lock", %{reader: reader, writer: writer} do
      stmt = SQLiteNIF.prepare(reader, "select n from items")
      assert {:row, [1]} = SQLiteNIF.step(stmt)
      assert_read_lock(writer)
      assert :ok = SQLiteNIF.finalize(stmt)
      assert :ok = SQLiteNIF.exec(writer, "begin exclusive")
      assert :ok = SQLiteNIF.close(writer)
    end

    test "discarding the connection releases a cursor abandoned by a borrower", %{
      reader: reader,
      writer: writer
    } do
      cursor = hold_cursor(reader)
      release_cursor(cursor)
      assert :ok = SQLiteNIF.exec(reader, "select 1")
      assert_read_lock(writer)
      assert :ok = SQLiteNIF.close(reader)
      assert :ok = begin_after_gc(writer, 100)
      assert :ok = SQLiteNIF.close(writer)
    end

    test "a closed handle releases its read lock when the last cursor is collected", %{
      reader: reader,
      writer: writer
    } do
      cursor = hold_cursor(reader)
      assert :ok = SQLiteNIF.close(reader)
      assert_read_lock(writer)

      release_cursor(cursor)
      assert :ok = begin_after_gc(writer, 100)
      assert_raise ArgumentError, fn -> SQLiteNIF.changes(reader) end
      assert :ok = SQLiteNIF.close(writer)
    end

    defp assert_read_lock(writer) do
      error = assert_raise SQLiteNIF.Error, fn -> SQLiteNIF.exec(writer, "begin exclusive") end
      assert error.code == @sqlite_busy
    end
  end

  defp hold_cursor(db) do
    parent = self()

    task =
      Task.async(fn ->
        stmt = SQLiteNIF.prepare(db, "select n from items")
        {:row, [1]} = SQLiteNIF.step(stmt)
        send(parent, :ready)

        receive do
          :release -> is_reference(stmt)
        after
          5000 -> :timeout
        end
      end)

    assert_receive :ready, 1000
    task
  end

  defp release_cursor(task) do
    send(task.pid, :release)
    assert true == Task.await(task)
  end

  # The resource destructor may run after the process exits.
  defp begin_after_gc(writer, attempts) do
    SQLiteNIF.exec(writer, "begin exclusive")
  rescue
    error in SQLiteNIF.Error ->
      if error.code == @sqlite_busy and attempts > 0 do
        Process.sleep(5)
        begin_after_gc(writer, attempts - 1)
      else
        reraise error, __STACKTRACE__
      end
  end
end
