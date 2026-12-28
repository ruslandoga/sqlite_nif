defmodule SQLiteNIFTest do
  use ExUnit.Case
  use ExUnitProperties

  doctest SQLiteNIF

  describe "open/2" do
    @tag :tmp_dir
    test "creates and opens a database on disk", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "test-💽.db")
      db = SQLiteNIF.open(path, [:readwrite, :create])

      assert [[0, "main", path]] = prepare_fetch_all(db, "pragma database_list")
      assert Path.basename(path) == "test-💽.db"
    end

    test "opens an in-memory database" do
      db = SQLiteNIF.open(":memory:", [:readonly])
      assert prepare_fetch_all(db, "pragma database_list") == [[0, "main", ""]]
    end
  end

  describe "db destructor" do
    test "closes db on gc" do
      {pid, monitor} =
        :proc_lib.spawn_opt(
          fn -> SQLiteNIF.open(":memory:", [:readonly]) end,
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
          db = SQLiteNIF.open(":memory:", [:readonly])

          send(
            parent,
            {self(), SQLiteNIF.prepare(db, "select 1"), SQLiteNIF.prepare(db, "select 2")}
          )
        end)

      assert_receive {^pid, first, last}, 1_000
      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 1_000
      assert :ok = SQLiteNIF.finalize(first)
      assert SQLiteNIF.memory_used() > 0
      assert :ok = SQLiteNIF.finalize(last)
      await_until(fn -> SQLiteNIF.memory_used() == 0 end, 1_000)
    end
  end

  describe "close/1" do
    test "closing a connection twice succeeds" do
      db = SQLiteNIF.open(":memory:", [:readonly])
      assert :ok = SQLiteNIF.close(db)
      assert :ok = SQLiteNIF.close(db)
    end

    test "a failed close preserves the connection and the current row position" do
      db = SQLiteNIF.open(":memory:", [:readonly])
      stmt = SQLiteNIF.prepare(db, "values (1), (2)")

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
        db = SQLiteNIF.open(":memory:", [:readonly])
        statements = for i <- 0..2, do: SQLiteNIF.prepare(db, "select #{i}")

        for i <- order do
          assert_close_busy(db)
          stmt = Enum.fetch!(statements, i)
          assert [[^i]] = SQLiteNIF.fetch_all(stmt)
          assert :ok = SQLiteNIF.finalize(stmt)
          assert :ok = SQLiteNIF.finalize(stmt)
        end

        assert :ok = SQLiteNIF.close(db)
        assert :ok = SQLiteNIF.close(db)
      end
    end

    test "can retry after the last statement reference is collected" do
      db = SQLiteNIF.open(":memory:", [:readonly])

      task =
        Task.async(fn ->
          stmt = SQLiteNIF.prepare(db, "select 1")
          assert_close_busy(db)
          assert {:row, [1]} = SQLiteNIF.step(stmt)
        end)

      Task.await(task)
      await_until(fn -> close_if_ready(db) end, 1_000)
    end

    @tag :tmp_dir
    test "only a successful close rolls back a transaction and releases its lock", %{tmp_dir: dir} do
      path = Path.join(dir, "close.db")
      db = SQLiteNIF.open(path, [:readwrite, :create])
      other = SQLiteNIF.open(path, [:readwrite])
      :ok = SQLiteNIF.exec(db, "create table t(i); begin immediate; insert into t values (1)")
      stmt = SQLiteNIF.prepare(db, "select i from t")

      assert_close_busy(db)
      assert [[1]] = SQLiteNIF.fetch_all(stmt)

      error =
        assert_raise SQLiteNIF.Error, fn -> SQLiteNIF.exec(other, "insert into t values (2)") end

      assert error.code == 5

      assert :ok = SQLiteNIF.finalize(stmt)
      assert :ok = SQLiteNIF.close(db)
      assert :ok = SQLiteNIF.exec(other, "insert into t values (3)")
      query = SQLiteNIF.prepare(other, "select i from t")
      assert [[3]] = SQLiteNIF.fetch_all(query)
      assert :ok = SQLiteNIF.finalize(query)
      assert :ok = SQLiteNIF.close(other)
    end
  end

  describe "prepare/2" do
    setup do
      {:ok, db: SQLiteNIF.open(":memory:", [:readonly])}
    end

    test "prepares a statement", %{db: db} do
      stmt = SQLiteNIF.prepare(db, "select 1 + 1, '🤷‍♂️'", [:persistent])
      assert {:row, [2, "🤷‍♂️"]} = SQLiteNIF.unsafe_step(stmt)
    end
  end

  describe "stmt destructor" do
    test "finalizes stmt on gc" do
      {pid, monitor} =
        :proc_lib.spawn_opt(
          fn ->
            db = SQLiteNIF.open(":memory:", [:readonly])
            SQLiteNIF.prepare(db, "select 1")
            SQLiteNIF.prepare(db, "select 2")
            SQLiteNIF.prepare(db, "select 3")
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
      {:ok, db: SQLiteNIF.open(":memory:", [:readonly])}
    end

    test "finalizes a statement", %{db: db} do
      stmt = SQLiteNIF.prepare(db, "select 1 + 1")
      assert :ok = SQLiteNIF.finalize(stmt)
    end
  end

  property "named parameters get one binding per distinct name in order of first use" do
    db = SQLiteNIF.open(":memory:", [:readonly])
    name = member_of(~w(:x :y @x $x))

    check all(names <- list_of(name, min_length: 1, max_length: 16)) do
      stmt = SQLiteNIF.prepare(db, "select " <> Enum.join(names, ", "))
      parameters = Enum.uniq(names)

      assert SQLiteNIF.bind_parameter_count(stmt) == length(parameters)

      for {name, index} <- Enum.with_index(parameters, 1) do
        assert SQLiteNIF.bind_parameter_index(stmt, name) == index
        assert SQLiteNIF.bind_parameter_name(stmt, index) == name
        assert :ok = SQLiteNIF.bind_text(stmt, index, name)
      end

      assert [^names] = SQLiteNIF.fetch_all(stmt)
      assert :ok = SQLiteNIF.finalize(stmt)
    end
  end

  describe "bind and fetch_all" do
    setup do
      db = SQLiteNIF.open(":memory:", [:readonly])
      stmt = SQLiteNIF.prepare(db, "select ?, ?, ?, ?, ?, typeof(?3), typeof(?4)")
      {:ok, db: db, stmt: stmt}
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

        assert [[^integer, ^float, ^text, ^blob, nil, "text", "blob"]] = SQLiteNIF.fetch_all(stmt)
      end
    end
  end

  describe "bind_integer/4" do
    setup do
      db = SQLiteNIF.open(":memory:", [:readonly])
      stmt = SQLiteNIF.prepare(db, "select ?")
      {:ok, db: db, stmt: stmt}
    end

    test "binds integers larger than INT32_MAX", %{stmt: stmt} do
      SQLiteNIF.bind_integer(stmt, 1, 0xFFFFFFFF + 1)
      assert {:row, [0x100000000]} = SQLiteNIF.unsafe_step(stmt)
    end
  end

  describe "bind_text/4" do
    setup do
      db = SQLiteNIF.open(":memory:", [:readonly])
      stmt = SQLiteNIF.prepare(db, "select ?")
      {:ok, db: db, stmt: stmt}
    end

    test "binds emojis", %{stmt: stmt} do
      SQLiteNIF.bind_text(stmt, 1, "hello 👋 world 🌏")
      assert {:row, ["hello 👋 world 🌏"]} = SQLiteNIF.unsafe_step(stmt)
    end
  end

  describe "step/2" do
    setup do
      db = SQLiteNIF.open(":memory:", [:readonly])

      stmt =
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
        assert SQLiteNIF.fetch_all(stmt) == rows
      end
    end
  end

  describe "fetch_all/2" do
    setup do
      db = SQLiteNIF.open(":memory:", [:readonly])

      stmt =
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
      assert [
               [1, 0.3333333333333333, "hello1", <<0, 0, 0>>, nil],
               [2, 0.6666666666666666, "hello2", <<0, 0, 0>>, nil],
               [3, 1.0, "hello3", <<0, 0, 0>>, nil],
               [4, 1.3333333333333333, "hello4", <<0, 0, 0>>, nil],
               [5, 1.6666666666666667, "hello5", <<0, 0, 0>>, nil],
               [6, 2.0, "hello6", <<0, 0, 0>>, nil]
               | rest
             ] = SQLiteNIF.fetch_all(stmt)

      assert length(rest) == 94
    end
  end

  describe "insert_all/3" do
    setup do
      db = SQLiteNIF.open(":memory:", [:readwrite])
      SQLiteNIF.exec(db, "create table test(i integer, f real, txt text, bin blob) strict")
      {:ok, db: db}
    end

    test "inserts rows", %{db: db} do
      insert = SQLiteNIF.prepare(db, "insert into test(i, f, txt, bin) values(?, ?, ?, ?)")

      types = [:integer, :float, :text, :blob]

      rows = [
        [1, 0.3, "Alice 🤦‍♀️", <<0>>],
        [nil, 3.14, nil, <<1>>],
        [2, nil, "🤷‍♂️ Bob", nil],
        [nil, nil, nil, nil]
      ]

      SQLiteNIF.exec(db, "begin immediate")
      assert :done = SQLiteNIF.insert_all(insert, types, rows)
      SQLiteNIF.exec(db, "commit")

      assert prepare_fetch_all(db, "select rowid, * from test order by rowid") == [
               [1, 1, 0.3, "Alice 🤦‍♀️", <<0>>],
               [2, nil, 3.14, nil, <<1>>],
               [3, 2, nil, "🤷‍♂️ Bob", nil],
               [4, nil, nil, nil, nil]
             ]
    end

    property "round-trips batches of nullable rows in insertion order", %{db: db} do
      insert = SQLiteNIF.prepare(db, "insert into test(i, f, txt, bin) values(?, ?, ?, ?)")
      select = SQLiteNIF.prepare(db, "select * from test order by rowid")
      types = [:integer, :float, :text, :blob]

      row =
        sqlite_row([
          nullable(sqlite_integer()),
          nullable(float()),
          nullable(string(:utf8)),
          nullable(binary())
        ])

      check all(rows <- list_of(row, max_length: 20)) do
        SQLiteNIF.exec(db, "begin immediate")

        try do
          assert :done = SQLiteNIF.insert_all(insert, types, rows)
          assert SQLiteNIF.fetch_all(select) === rows
        after
          SQLiteNIF.exec(db, "rollback")
        end
      end
    end
  end

  defp assert_close_busy(db) do
    error = assert_raise SQLiteNIF.Error, fn -> SQLiteNIF.close(db) end
    assert error.code == 5
    assert error.message =~ "unfinalized statements"
  end

  defp close_if_ready(db) do
    SQLiteNIF.close(db) == :ok
  rescue
    error in SQLiteNIF.Error ->
      assert error.code == 5
      false
  end

  defp sqlite_row(columns) do
    # Keep value generation bounded when running more than 100 cases.
    scale(fixed_list(columns), &min(&1, 100))
  end

  defp sqlite_integer do
    range = -0x8000_0000_0000_0000..0x7FFF_FFFF_FFFF_FFFF
    one_of([integer(), integer(range), member_of([range.first, range.last])])
  end

  defp prepare_fetch_all(db, sql) do
    SQLiteNIF.fetch_all(SQLiteNIF.prepare(db, sql))
  end

  defp await_until(f, timeout \\ nil) do
    {pid, monitor} = :proc_lib.spawn_opt(fn -> run_until(f) end, [:link, :monitor])
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, timeout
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
