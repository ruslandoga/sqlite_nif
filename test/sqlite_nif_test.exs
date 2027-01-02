defmodule SQLiteNIFTest do
  use ExUnit.Case
  use ExUnitProperties

  doctest SQLiteNIF

  describe "open/2" do
    @tag :tmp_dir
    test "creates and opens a database on disk", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "test-💽.db")
      {:ok, db} = SQLiteNIF.open(path, [:readwrite, :create])

      assert [[0, "main", path]] = prepare_fetch_all(db, "pragma database_list")
      assert Path.basename(path) == "test-💽.db"
    end

    @tag :tmp_dir
    test "returns a SQLite error when opening a missing file read-only", %{tmp_dir: dir} do
      path = Path.join(dir, "missing.db")

      assert {:error, %SQLiteNIF.Error{code: 14, message: message}} =
               SQLiteNIF.open(path, [:readonly])

      assert is_binary(message) and message != ""
    end

    test "rejects malformed flag lists" do
      for flags <- [:readwrite, [:readwrite | nil]] do
        assert_raise ArgumentError, "expected a proper list of flags", fn ->
          SQLiteNIF.open(":memory:", flags)
        end
      end
    end

    test "rejects unknown flags" do
      assert_raise ArgumentError, "unknown flag: :unknown", fn ->
        SQLiteNIF.open(":memory:", [:unknown])
      end
    end

    test "opens an in-memory database" do
      {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      assert prepare_fetch_all(db, "pragma database_list") == [[0, "main", ""]]
    end

    @tag :tmp_dir
    test "rejects a NUL byte without creating the prefix path", %{tmp_dir: dir} do
      path = Path.join(dir, "prefix.db")

      for suffix <- ["\0", "\0.db"] do
        assert_raise ArgumentError, fn ->
          SQLiteNIF.open(path <> suffix, [:readwrite, :create])
        end

        refute File.exists?(path)
      end
    end
  end

  describe "db destructor" do
    test "closes db on gc" do
      {pid, monitor} =
        :proc_lib.spawn_opt(
          fn -> {:ok, _db} = SQLiteNIF.open(":memory:", [:readonly]) end,
          [:monitor]
        )

      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
      await_until(fn -> SQLiteNIF.memory_used() == 0 end)
      assert SQLiteNIF.memory_used() == 0
    end

    test "releases the connection when the last outstanding statement is finalized" do
      parent = self()

      {pid, monitor} =
        spawn_monitor(fn ->
          {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])

          {:ok, first} = SQLiteNIF.prepare(db, "select 1")
          {:ok, last} = SQLiteNIF.prepare(db, "select 2")
          send(parent, {self(), first, last})
        end)

      assert_receive {^pid, first, last}, 1_000
      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 1_000
      assert :ok = SQLiteNIF.finalize(first)
      assert :ok = SQLiteNIF.finalize(first)
      assert {:ok, [[2]]} = SQLiteNIF.fetch_all(last)
      assert :ok = SQLiteNIF.finalize(last)
      await_until(fn -> SQLiteNIF.memory_used() == 0 end, 1_000)
      assert :ok = SQLiteNIF.finalize(last)
    end
  end

  describe "statement lifetime" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      path = Path.join(dir, "statements.db")
      {:ok, db} = SQLiteNIF.open(path, [:readwrite, :create])
      :ok = SQLiteNIF.exec(db, "create table t(v integer unique); insert into t values(42)")
      {:ok, db: db, path: path}
    end

    test "a statement alone can recompile after a schema change", %{db: db, path: path} do
      stmt = prepare_only(path, "select v from t")
      :erlang.garbage_collect()

      assert :ok = SQLiteNIF.exec(db, "alter table t add column extra text")
      assert {:ok, [[42]]} = SQLiteNIF.fetch_all(stmt)
      assert :ok = SQLiteNIF.finalize(stmt)
      assert :ok = SQLiteNIF.close(db)
    end

    test "a statement alone preserves the SQLite constraint error", %{db: db, path: path} do
      sql = "insert into t values(42)"
      {:ok, control} = SQLiteNIF.prepare(db, sql)
      stmt = prepare_only(path, sql)
      :erlang.garbage_collect()

      error = SQLiteNIF.step(control)

      assert {:error, %SQLiteNIF.Error{code: 19, message: "UNIQUE constraint failed: t.v"}} =
               error

      assert SQLiteNIF.step(stmt) == error
      assert :ok = SQLiteNIF.finalize(control)
      assert :ok = SQLiteNIF.finalize(stmt)
      assert :ok = SQLiteNIF.close(db)
    end

    test "collecting the last statement releases its connection's write lock", %{
      db: db,
      path: path
    } do
      stmt = prepare_only(path, "begin immediate")
      :erlang.garbage_collect()
      assert :done = SQLiteNIF.step(stmt)
      assert {:error, %SQLiteNIF.Error{code: 5}} = SQLiteNIF.exec(db, "begin immediate")
      assert :ok = SQLiteNIF.reset(stmt)

      :erlang.garbage_collect()
      await_until(fn -> SQLiteNIF.exec(db, "begin immediate") == :ok end, 1_000)
      assert :ok = SQLiteNIF.close(db)
    end
  end

  test "using the wrong type of handle raises ArgumentError" do
    {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
    {:ok, stmt} = SQLiteNIF.prepare(db, "select 1")
    :ok = SQLiteNIF.finalize(stmt)
    :ok = SQLiteNIF.close(db)

    assert_raise ArgumentError, fn -> SQLiteNIF.changes(stmt) end
    assert_raise ArgumentError, fn -> SQLiteNIF.column_count(db) end
  end

  describe "close/1" do
    test "a closed connection can be closed again but cannot execute SQL" do
      {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      assert :ok = SQLiteNIF.close(db)

      assert_raise SQLiteNIF.ConnectionClosedError, "connection is closed", fn ->
        SQLiteNIF.exec(db, "select 1")
      end

      assert_raise SQLiteNIF.ConnectionClosedError, fn -> SQLiteNIF.prepare(db, "select 1") end
      assert_raise SQLiteNIF.ConnectionClosedError, fn -> SQLiteNIF.changes(db) end
      assert :ok = SQLiteNIF.close(db)
    end

    test "a failed close preserves the connection and the current row position" do
      {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      {:ok, stmt} = SQLiteNIF.prepare(db, "values (1), (2)")

      assert {:row, [1]} = SQLiteNIF.step(stmt)
      assert_close_busy(db)
      assert :ok = SQLiteNIF.exec(db, "select 42")
      assert {:row, [2]} = SQLiteNIF.step(stmt)
      assert :done = SQLiteNIF.step(stmt)
      assert_close_busy(db)
      assert :ok = SQLiteNIF.reset(stmt)
      assert_close_busy(db)
      assert :ok = SQLiteNIF.finalize(stmt)
      assert :ok = SQLiteNIF.close(db)
    end

    test "stays busy until the last statement is finalized, regardless of order" do
      for order <- [[0, 1, 2], [2, 1, 0], [1, 0, 2]] do
        {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])

        statements =
          for i <- 0..2 do
            {:ok, stmt} = SQLiteNIF.prepare(db, "select #{i}")
            stmt
          end

        for i <- order do
          assert_close_busy(db)
          stmt = Enum.fetch!(statements, i)
          assert {:ok, [[^i]]} = SQLiteNIF.fetch_all(stmt)
          assert :ok = SQLiteNIF.finalize(stmt)
          assert :ok = SQLiteNIF.finalize(stmt)
        end

        assert :ok = SQLiteNIF.close(db)
        assert :ok = SQLiteNIF.close(db)
      end
    end

    test "can retry after the last statement reference is collected" do
      {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])

      task =
        Task.async(fn ->
          {:ok, stmt} = SQLiteNIF.prepare(db, "select 1")
          assert_close_busy(db)
          assert {:row, [1]} = SQLiteNIF.step(stmt)
        end)

      Task.await(task)
      await_until(fn -> close_if_ready(db) end, 1_000)
    end

    @tag :tmp_dir
    test "only a successful close rolls back a transaction and releases its lock", %{tmp_dir: dir} do
      path = Path.join(dir, "close.db")
      {:ok, db} = SQLiteNIF.open(path, [:readwrite, :create])
      {:ok, other} = SQLiteNIF.open(path, [:readwrite])
      :ok = SQLiteNIF.exec(db, "create table t(i); begin immediate; insert into t values (1)")
      {:ok, stmt} = SQLiteNIF.prepare(db, "select i from t")

      assert_close_busy(db)
      assert {:ok, [[1]]} = SQLiteNIF.fetch_all(stmt)

      assert {:error, %SQLiteNIF.Error{code: 5}} =
               SQLiteNIF.exec(other, "insert into t values (2)")

      assert :ok = SQLiteNIF.finalize(stmt)
      assert :ok = SQLiteNIF.close(db)
      assert :ok = SQLiteNIF.exec(other, "insert into t values (3)")
      {:ok, query} = SQLiteNIF.prepare(other, "select i from t")
      assert {:ok, [[3]]} = SQLiteNIF.fetch_all(query)
      assert :ok = SQLiteNIF.finalize(query)
      assert :ok = SQLiteNIF.close(other)
    end
  end

  test "prepare and exec reject SQL containing a NUL byte before any write" do
    {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])
    :ok = SQLiteNIF.exec(db, "create table t(i)")

    insert = "insert into t values (1)"

    for sql <- [
          "\0" <> insert,
          insert <> "\0; select 1",
          insert <> "\0",
          String.pad_trailing(insert, 64) <> "\0"
        ] do
      assert_raise ArgumentError, fn -> SQLiteNIF.prepare(db, sql) end
      assert_raise ArgumentError, fn -> SQLiteNIF.prepare(db, sql, [:persistent]) end
      assert_raise ArgumentError, fn -> SQLiteNIF.exec(db, sql) end
    end

    assert prepare_fetch_all(db, "select * from t") == []
    assert :ok = SQLiteNIF.close(db)
  end

  test "prepare rejects a write with trailing SQL without executing it or keeping it open" do
    {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])
    :ok = SQLiteNIF.exec(db, "create table t(i)")

    assert_raise ArgumentError, fn ->
      SQLiteNIF.prepare(db, "insert into t values (1); insert into t values (2)")
    end

    assert prepare_fetch_all(db, "select * from t") == []
    assert :ok = SQLiteNIF.close(db)
  end

  describe "prepare/2,3" do
    setup do
      {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      {:ok, db: db}
    end

    test "prepares a statement", %{db: db} do
      for flags <- [[], [:persistent]] do
        {:ok, stmt} = SQLiteNIF.prepare(db, "select 1 + 1, '🤷‍♂️'", flags)
        assert {:row, [2, "🤷‍♂️"]} = SQLiteNIF.unsafe_step(stmt)
      end
    end

    test "rejects malformed flag lists", %{db: db} do
      for flags <- [:persistent, [:persistent | nil]] do
        assert_raise ArgumentError, "expected a proper list of flags", fn ->
          SQLiteNIF.prepare(db, "select 1", flags)
        end
      end
    end

    test "rejects SQL without a statement", %{db: db} do
      for sql <- ["", "  ", ";", "-- comment", "/* comment */"] do
        assert_raise ArgumentError, fn -> SQLiteNIF.prepare(db, sql) end
      end

      assert :ok = SQLiteNIF.close(db)
    end

    test "accepts SQL with leading comments", %{db: db} do
      assert {:ok, stmt} = SQLiteNIF.prepare(db, "-- comment\nSELECT 1")
      assert {:row, [1]} = SQLiteNIF.step(stmt)
      assert :ok = SQLiteNIF.finalize(stmt)
    end

    test "accepts a final semicolon and a quoted semicolon", %{db: db} do
      assert [[1]] = prepare_fetch_all(db, "select 1;")
      assert [[";"]] = prepare_fetch_all(db, "select ';'")
    end

    test "rejects any bytes after the statement", %{db: db} do
      for tail <- [" select 2", " sel 2", "\n", " -- hi", ";"] do
        sql = "select 1;" <> tail
        assert_raise ArgumentError, ~r/byte offset 9\b/, fn -> SQLiteNIF.prepare(db, sql) end

        assert_raise ArgumentError, ~r/byte offset 9\b/, fn ->
          SQLiteNIF.prepare(db, sql, [:persistent])
        end
      end

      assert :ok = SQLiteNIF.close(db)
    end

    test "returns syntax errors and raises for unknown flags", %{db: db} do
      assert {:error, %SQLiteNIF.Error{code: 1, message: message}} =
               SQLiteNIF.prepare(db, "sel 1; select 2")

      assert message =~ "syntax error"

      assert_raise ArgumentError, "unknown flag: :unknown", fn ->
        SQLiteNIF.prepare(db, "select 1", [:unknown])
      end

      assert :ok = SQLiteNIF.close(db)
    end
  end

  describe "stmt destructor" do
    test "finalizes stmt on gc" do
      {pid, monitor} =
        :proc_lib.spawn_opt(
          fn ->
            {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
            {:ok, _first} = SQLiteNIF.prepare(db, "select 1")
            {:ok, _second} = SQLiteNIF.prepare(db, "select 2")
            {:ok, _third} = SQLiteNIF.prepare(db, "select 3")
          end,
          [:monitor]
        )

      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
      await_until(fn -> SQLiteNIF.memory_used() == 0 end)
      assert SQLiteNIF.memory_used() == 0
    end
  end

  describe "finalize/1" do
    setup do
      {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      {:ok, db: db}
    end

    test "a finalized statement can be finalized again but cannot be stepped", %{db: db} do
      {:ok, stmt} = SQLiteNIF.prepare(db, "select 1 + 1")
      assert :ok = SQLiteNIF.finalize(stmt)

      assert_raise SQLiteNIF.StatementFinalizedError, "statement is finalized", fn ->
        SQLiteNIF.step(stmt)
      end

      assert_raise SQLiteNIF.StatementFinalizedError, fn -> SQLiteNIF.reset(stmt) end
      assert_raise SQLiteNIF.StatementFinalizedError, fn -> SQLiteNIF.fetch_all(stmt) end
      assert_raise SQLiteNIF.StatementFinalizedError, fn -> SQLiteNIF.clear_bindings(stmt) end
      assert_raise SQLiteNIF.StatementFinalizedError, fn -> SQLiteNIF.column_count(stmt) end
      assert :ok = SQLiteNIF.finalize(stmt)
    end
  end

  describe "deferred foreign key violation after a RETURNING row" do
    setup do
      {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])

      :ok =
        SQLiteNIF.exec(db, """
        pragma foreign_keys = on;
        create table parent(id integer primary key);
        create table child(pid references parent(id) deferrable initially deferred);
        """)

      {:ok, stmt} = SQLiteNIF.prepare(db, "insert into child values (?) returning pid")
      :ok = SQLiteNIF.bind_integer(stmt, 1, 2)
      assert {:row, [2]} = SQLiteNIF.step(stmt)
      {:ok, db: db, stmt: stmt}
    end

    test "step/1 reports the error once and automatically resets", %{db: db, stmt: stmt} do
      assert {:error, %SQLiteNIF.Error{code: 19, message: "FOREIGN KEY constraint failed"}} =
               SQLiteNIF.step(stmt)

      assert :ok = SQLiteNIF.reset(stmt)
      assert :ok = SQLiteNIF.finalize(stmt)
      assert :ok = SQLiteNIF.close(db)
    end

    test "reset/1 reports the error and preserves bindings for reuse", %{db: db, stmt: stmt} do
      assert {:error, %SQLiteNIF.Error{code: 19, message: "FOREIGN KEY constraint failed"}} =
               SQLiteNIF.reset(stmt)

      assert :ok = SQLiteNIF.exec(db, "insert into parent values (2)")
      assert {:row, [2]} = SQLiteNIF.step(stmt)
      assert :done = SQLiteNIF.step(stmt)
      assert prepare_fetch_all(db, "select pid from child") == [[2]]
      assert :ok = SQLiteNIF.finalize(stmt)
      assert :ok = SQLiteNIF.close(db)
    end

    test "finalize/1 reports the error and leaves the statement finalized", %{db: db, stmt: stmt} do
      assert {:error, %SQLiteNIF.Error{code: 19, message: "FOREIGN KEY constraint failed"}} =
               SQLiteNIF.finalize(stmt)

      assert_raise SQLiteNIF.StatementFinalizedError, fn -> SQLiteNIF.step(stmt) end
      assert :ok = SQLiteNIF.finalize(stmt)
      assert prepare_fetch_all(db, "select pid from child") == []
      assert :ok = SQLiteNIF.close(db)
    end
  end

  for cleanup <- [:reset, :finalize] do
    @tag :tmp_dir
    test "#{cleanup}/1 reports a reader blocking commit after a RETURNING row", %{tmp_dir: dir} do
      path = Path.join(dir, "busy.db")
      {:ok, writer} = SQLiteNIF.open(path, [:readwrite, :create])
      assert [["delete"]] = prepare_fetch_all(writer, "pragma journal_mode = delete")
      :ok = SQLiteNIF.exec(writer, "create table t(v)")
      {:ok, reader} = SQLiteNIF.open(path, [:readonly])
      :ok = SQLiteNIF.exec(reader, "begin; select v from t")

      {:ok, stmt} = SQLiteNIF.prepare(writer, "insert into t values (1) returning v")
      assert {:row, [1]} = SQLiteNIF.step(stmt)

      assert {:error, %SQLiteNIF.Error{code: 5, message: "database is locked"}} =
               SQLiteNIF.unquote(cleanup)(stmt)

      assert :ok = SQLiteNIF.close(reader)
      assert :ok = SQLiteNIF.finalize(stmt)
      assert :ok = SQLiteNIF.close(writer)

      {:ok, db} = SQLiteNIF.open(path, [:readonly])
      assert prepare_fetch_all(db, "select v from t") == []
      assert :ok = SQLiteNIF.close(db)
    end
  end

  test "column_name/2 rejects indexes outside the result columns" do
    {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
    {:ok, stmt} = SQLiteNIF.prepare(db, "select 1 as one")

    assert_raise ArgumentError, fn -> SQLiteNIF.column_name(stmt, -1) end
    assert_raise ArgumentError, fn -> SQLiteNIF.column_name(stmt, 1) end
    assert SQLiteNIF.column_name(stmt, 0) == "one"

    assert :ok = SQLiteNIF.finalize(stmt)
    assert :ok = SQLiteNIF.close(db)
  end

  test "bind_parameter_index rejects parameter names containing a NUL byte" do
    {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])

    for size <- [2, 63, 64] do
      name = ":" <> String.duplicate("x", size - 1)
      {:ok, stmt} = SQLiteNIF.prepare(db, "select " <> name)

      for suffix <- ["\0", "\0extra"] do
        assert_raise ArgumentError, fn -> SQLiteNIF.bind_parameter_index(stmt, name <> suffix) end
      end

      assert SQLiteNIF.bind_parameter_index(stmt, name) == 1
      assert :ok = SQLiteNIF.finalize(stmt)
    end

    assert :ok = SQLiteNIF.close(db)
  end

  property "named parameters get one binding per distinct name in order of first use" do
    {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
    name = member_of(~w(:x :y @x $x))

    check all(names <- list_of(name, min_length: 1, max_length: 16)) do
      {:ok, stmt} = SQLiteNIF.prepare(db, "select " <> Enum.join(names, ", "))
      parameters = Enum.uniq(names)

      assert SQLiteNIF.bind_parameter_count(stmt) == length(parameters)

      for {name, index} <- Enum.with_index(parameters, 1) do
        assert SQLiteNIF.bind_parameter_index(stmt, name) == index
        assert SQLiteNIF.bind_parameter_name(stmt, index) == name
        assert :ok = SQLiteNIF.bind_text(stmt, index, name)
      end

      assert {:ok, [^names]} = SQLiteNIF.fetch_all(stmt)
      assert :ok = SQLiteNIF.finalize(stmt)
    end
  end

  describe "bind and fetch_all" do
    setup do
      {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      {:ok, stmt} = SQLiteNIF.prepare(db, "select ?, ?, ?, ?, ?, typeof(?3), typeof(?4)")
      {:ok, db: db, stmt: stmt}
    end

    test "text and blob bindings preserve bytes and types across the scheduler cutoff", %{
      stmt: stmt
    } do
      cutoff = 1024 * 1024

      for size <- [cutoff - 1, cutoff, cutoff + 1, 0] do
        value = :binary.copy(<<0>>, size)
        assert :ok = SQLiteNIF.bind_text(stmt, 3, value)
        assert :ok = SQLiteNIF.bind_blob(stmt, 4, value)

        assert {:ok, [[nil, nil, ^value, ^value, nil, "text", "blob"]]} =
                 SQLiteNIF.fetch_all(stmt)
      end
    end

    test "large bindings preserve SQLite errors and argument errors", %{stmt: stmt} do
      value = :binary.copy("x", 1024 * 1024)

      for bind <- [&SQLiteNIF.bind_text/3, &SQLiteNIF.bind_blob/3] do
        assert {:error, %SQLiteNIF.Error{code: 25, message: "column index out of range"}} =
                 bind.(stmt, 6, value)

        assert_raise ArgumentError, fn -> bind.(stmt, :first, value) end
      end
    end

    property "preserves bound values and distinguishes text from blobs", %{stmt: stmt} do
      row = sqlite_row([sqlite_integer(), float(), one_of([string(:utf8), binary()]), binary()])

      check all([integer, float, text, blob] <- row) do
        assert :ok = SQLiteNIF.bind_integer(stmt, 1, integer)
        assert :ok = SQLiteNIF.bind_float(stmt, 2, float)
        assert :ok = SQLiteNIF.bind_text(stmt, 3, text)
        assert :ok = SQLiteNIF.bind_blob(stmt, 4, blob)
        assert :ok = SQLiteNIF.bind_integer(stmt, 5, integer)
        assert :ok = SQLiteNIF.bind_null(stmt, 5)

        assert {:ok, [[^integer, ^float, ^text, ^blob, nil, "text", "blob"]]} =
                 SQLiteNIF.fetch_all(stmt)
      end
    end
  end

  describe "bind_integer/3" do
    setup do
      {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      {:ok, stmt} = SQLiteNIF.prepare(db, "select ?")
      {:ok, db: db, stmt: stmt}
    end

    test "distinguishes an out-of-range index from a noninteger index", %{stmt: stmt} do
      assert {:error, %SQLiteNIF.Error{code: 25, message: "column index out of range"}} =
               SQLiteNIF.bind_integer(stmt, 2, 42)

      assert_raise ArgumentError, fn -> SQLiteNIF.bind_integer(stmt, :first, 42) end
      assert :ok = SQLiteNIF.bind_integer(stmt, 1, 42)
      assert {:ok, [[42]]} = SQLiteNIF.fetch_all(stmt)
    end

    test "binds integers larger than INT32_MAX", %{stmt: stmt} do
      assert :ok = SQLiteNIF.bind_integer(stmt, 1, 0xFFFFFFFF + 1)
      assert {:row, [0x100000000]} = SQLiteNIF.unsafe_step(stmt)
    end
  end

  describe "bind_text/3" do
    setup do
      {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      {:ok, stmt} = SQLiteNIF.prepare(db, "select ?")
      {:ok, db: db, stmt: stmt}
    end

    test "binds emojis", %{stmt: stmt} do
      assert :ok = SQLiteNIF.bind_text(stmt, 1, "hello 👋 world 🌏")
      assert {:row, ["hello 👋 world 🌏"]} = SQLiteNIF.unsafe_step(stmt)
    end
  end

  test "stepping and fetching return SQLite errors and reset the prepared statement for reuse" do
    {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
    {:ok, stmt} = SQLiteNIF.prepare(db, "select abs(?)")

    for run <- [
          &SQLiteNIF.step/1,
          &SQLiteNIF.unsafe_step/1,
          &SQLiteNIF.step(&1, 2),
          &SQLiteNIF.unsafe_step(&1, 2),
          &SQLiteNIF.fetch_all/1
        ] do
      assert :ok = SQLiteNIF.bind_integer(stmt, 1, -0x8000_0000_0000_0000)
      assert {:error, %SQLiteNIF.Error{code: 1, message: "integer overflow"}} = run.(stmt)
      assert :ok = SQLiteNIF.bind_integer(stmt, 1, -42)
      assert {:ok, [[42]]} = SQLiteNIF.fetch_all(stmt)
    end

    assert :ok = SQLiteNIF.finalize(stmt)
    assert :ok = SQLiteNIF.close(db)
  end

  test "reused queries return the current columns on the first read after a schema change" do
    {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])
    :ok = SQLiteNIF.exec(db, "create table t(id integer); insert into t values (2), (1)")
    sql = "select * from t order by id"

    statements =
      for _ <- 1..4 do
        {:ok, stmt} = SQLiteNIF.prepare(db, sql)
        assert {:ok, [[1], [2]]} = SQLiteNIF.fetch_all(stmt)
        stmt
      end

    [single, batch, unsafe_batch, all] = statements

    for {ddl, names} <- [
          {"alter table t add column color text default 'red'", ["id", "color"]},
          {"alter table t rename column color to shade", ["id", "shade"]},
          {"alter table t drop column shade", ["id"]}
        ] do
      :ok = SQLiteNIF.exec(db, ddl)
      rows = prepare_fetch_all(db, sql)
      [first, second] = rows

      for _ <- 1..2 do
        assert {:row, ^first} = SQLiteNIF.step(single)
        assert {:row, ^second} = SQLiteNIF.step(single)
        assert :done = SQLiteNIF.step(single)
        assert {:done, ^rows} = SQLiteNIF.step(batch, 3)
        assert {:done, ^rows} = SQLiteNIF.unsafe_step(unsafe_batch, 3)
        assert {:ok, ^rows} = SQLiteNIF.fetch_all(all)

        for stmt <- statements do
          assert SQLiteNIF.column_names(stmt) == names
          assert SQLiteNIF.column_count(stmt) == length(names)
        end
      end
    end

    for stmt <- statements, do: :ok = SQLiteNIF.finalize(stmt)
    :ok = SQLiteNIF.close(db)
  end

  test "empty results preserve columns and completion tags" do
    {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])
    :ok = SQLiteNIF.exec(db, "create table t(id integer)")
    {:ok, query} = SQLiteNIF.prepare(db, "select * from t")
    :ok = SQLiteNIF.exec(db, "alter table t add column color text")
    {:ok, write} = SQLiteNIF.prepare(db, "delete from t")

    for {stmt, names} <- [{query, ["id", "color"]}, {write, []}] do
      assert {:ok, []} = SQLiteNIF.fetch_all(stmt)
      assert SQLiteNIF.column_names(stmt) == names
      assert SQLiteNIF.column_count(stmt) == length(names)
      assert {:done, []} = SQLiteNIF.step(stmt, 1)
      assert {:done, []} = SQLiteNIF.unsafe_step(stmt, 1)
      assert :done = SQLiteNIF.step(stmt)
      :ok = SQLiteNIF.finalize(stmt)
    end

    :ok = SQLiteNIF.close(db)
  end

  describe "step/2" do
    setup do
      {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])

      {:ok, stmt} =
        SQLiteNIF.prepare(db, """
        with recursive cte(x) as (
          select 1 union all select x + 1 from cte where x < 100
        )
        select x from cte
        """)

      {:ok, db: db, stmt: stmt}
    end

    test "fetches <count> rows", %{stmt: stmt} do
      assert {:rows, [[1]]} = SQLiteNIF.step(stmt, 1)
      assert {:rows, [[2], [3]]} = SQLiteNIF.step(stmt, 2)
      assert {:rows, [[4], [5], [6]]} = SQLiteNIF.step(stmt, 3)

      assert {:done, rows} = SQLiteNIF.step(stmt, 94 + 1)
      assert length(rows) == 94

      assert {:done, rows} = SQLiteNIF.step(stmt, 100 + 1)
      assert length(rows) == 100
    end

    property "step and unsafe_step share a cursor that resets on completion", %{stmt: stmt} do
      rows = Enum.map(1..100, &[&1])

      check all(count <- one_of([integer(0..100), member_of([0, 100])])) do
        {first, rest} = Enum.split(rows, count)

        assert :ok = SQLiteNIF.reset(stmt)
        assert {:rows, ^first} = SQLiteNIF.step(stmt, count)
        assert {:done, ^rest} = SQLiteNIF.unsafe_step(stmt, length(rest) + 1)
        assert {:ok, ^rows} = SQLiteNIF.fetch_all(stmt)
      end
    end
  end

  describe "fetch_all/1" do
    setup do
      {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])

      {:ok, stmt} =
        SQLiteNIF.prepare(db, """
        with recursive cte(x) as (
          values(1)
          union all
          select x + 1 from cte where x < 100
        )
        select
          x as integer,
          x / 3.0 as float,
          'hello' || x as text,
          x'000000' as blob,
          null
        from cte
        """)

      {:ok, db: db, stmt: stmt}
    end

    test "fetches all rows", %{stmt: stmt} do
      assert {:ok,
              [
                [1, 0.3333333333333333, "hello1", <<0, 0, 0>>, nil],
                [2, 0.6666666666666666, "hello2", <<0, 0, 0>>, nil],
                [3, 1.0, "hello3", <<0, 0, 0>>, nil],
                [4, 1.3333333333333333, "hello4", <<0, 0, 0>>, nil],
                [5, 1.6666666666666667, "hello5", <<0, 0, 0>>, nil],
                [6, 2.0, "hello6", <<0, 0, 0>>, nil]
                | rest
              ]} = SQLiteNIF.fetch_all(stmt)

      assert length(rest) == 94
    end
  end

  test "a returned error preserves the extended code and can be raised by the caller" do
    {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite, :exrescode])
    :ok = SQLiteNIF.exec(db, "create table t (i integer unique)")
    {:ok, query} = SQLiteNIF.prepare(db, "select i from t")
    assert {:ok, []} = SQLiteNIF.fetch_all(query)

    :ok = SQLiteNIF.exec(db, "insert into t values (1)")

    assert {:error, %SQLiteNIF.Error{code: 2067} = error} =
             SQLiteNIF.exec(db, "insert into t values (1)")

    assert_raise SQLiteNIF.Error, "UNIQUE constraint failed: t.i", fn -> raise error end
    assert {:ok, [[1]]} = SQLiteNIF.fetch_all(query)
    assert :ok = SQLiteNIF.finalize(query)
    assert :ok = SQLiteNIF.close(db)
  end

  describe "exec_each/3" do
    setup do
      {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])
      :ok = SQLiteNIF.exec(db, "create table test(i integer, f real, txt text, bin blob) strict")
      {:ok, db: db}
    end

    test "inserts rows", %{db: db} do
      {:ok, insert} = SQLiteNIF.prepare(db, "insert into test(i, f, txt, bin) values(?, ?, ?, ?)")

      types = [:integer, :float, :text, :blob]

      rows = [
        [1, 0.3, "Alice 🤦‍♀️", <<0>>],
        [nil, 3.14, nil, <<1>>],
        [2, nil, "🤷‍♂️ Bob", nil],
        [nil, nil, nil, nil],
        [3, nil, "a\0b", <<1, 0, 2>>]
      ]

      assert :ok = SQLiteNIF.exec(db, "begin immediate")
      assert :done = SQLiteNIF.exec_each(insert, types, rows)
      assert :ok = SQLiteNIF.exec(db, "commit")

      assert prepare_fetch_all(db, "select rowid, * from test order by rowid") == [
               [1, 1, 0.3, "Alice 🤦‍♀️", <<0>>],
               [2, nil, 3.14, nil, <<1>>],
               [3, 2, nil, "🤷‍♂️ Bob", nil],
               [4, nil, nil, nil, nil],
               [5, 3, nil, "a\0b", <<1, 0, 2>>]
             ]
    end

    test "executes updates in parameter order", %{db: db} do
      :ok = SQLiteNIF.exec(db, "insert into test(i) values (1)")
      {:ok, update} = SQLiteNIF.prepare(db, "update test set i = ? where i = ?")

      :ok = SQLiteNIF.exec(db, "begin")
      assert :done = SQLiteNIF.exec_each(update, [:integer, :integer], [[2, 1], [3, 2]])
      assert :ok = SQLiteNIF.exec(db, "commit")
      assert prepare_fetch_all(db, "select i from test") == [[3]]
    end

    property "round-trips batches of nullable rows in insertion order", %{db: db} do
      {:ok, insert} = SQLiteNIF.prepare(db, "insert into test(i, f, txt, bin) values(?, ?, ?, ?)")
      {:ok, select} = SQLiteNIF.prepare(db, "select * from test order by rowid")
      types = [:integer, :float, :text, :blob]

      row =
        sqlite_row([
          nullable(sqlite_integer()),
          nullable(float()),
          nullable(string(:utf8)),
          nullable(binary())
        ])

      check all(rows <- list_of(row, max_length: 20)) do
        assert :ok = SQLiteNIF.exec(db, "begin immediate")

        try do
          assert :done = SQLiteNIF.exec_each(insert, types, rows)
          assert {:ok, ^rows} = SQLiteNIF.fetch_all(select)
        after
          assert :ok = SQLiteNIF.exec(db, "rollback")
        end
      end
    end
  end

  defp assert_close_busy(db) do
    assert {:error, %SQLiteNIF.Error{code: 5, message: message}} = SQLiteNIF.close(db)
    assert message =~ "unfinalized statements"
  end

  defp close_if_ready(db) do
    case SQLiteNIF.close(db) do
      :ok -> true
      {:error, %SQLiteNIF.Error{code: 5}} -> false
    end
  end

  defp sqlite_row(columns) do
    # Keep value generation bounded when running more than 100 cases.
    scale(fixed_list(columns), &min(&1, 100))
  end

  defp sqlite_integer do
    range = -0x8000_0000_0000_0000..0x7FFF_FFFF_FFFF_FFFF
    one_of([integer(), integer(range), member_of([range.first, range.last])])
  end

  defp prepare_only(path, sql) do
    {:ok, db} = SQLiteNIF.open(path, [:readwrite])
    {:ok, stmt} = SQLiteNIF.prepare(db, sql)
    stmt
  end

  defp prepare_fetch_all(db, sql) do
    {:ok, stmt} = SQLiteNIF.prepare(db, sql)
    {:ok, rows} = SQLiteNIF.fetch_all(stmt)
    :ok = SQLiteNIF.finalize(stmt)
    rows
  end

  defp await_until(f, timeout \\ nil) do
    {pid, monitor} = :proc_lib.spawn_opt(fn -> run_until(f) end, [:link, :monitor])
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, timeout
  end

  defp run_until(f) do
    case f.() do
      true ->
        :done

      false ->
        :timer.sleep(20)
        run_until(f)
    end
  end
end
