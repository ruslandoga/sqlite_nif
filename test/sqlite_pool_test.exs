defmodule SQLitePoolTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "items.db")
    {:ok, writer} = SQLiteNIF.open(path, [:readwrite, :create])
    :ok = SQLiteNIF.exec(writer, "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)")
    :ok = SQLiteNIF.exec(writer, "INSERT INTO items VALUES (1, 'tea'), (2, 'coffee')")
    on_exit(fn -> SQLiteNIF.close(writer) end)
    %{path: path, writer: writer}
  end

  test "reads by PID or name and preserves column order and duplicate names", %{path: path} do
    pool = start_supervised!({SQLitePool, database: path, pool_size: 1, name: __MODULE__})
    sql = "SELECT id AS x, name AS x FROM items WHERE id >= :id ORDER BY id"

    assert {:ok, %{columns: ["x", "x"], rows: [[1, "tea"], [2, "coffee"]]}} =
             SQLitePool.read(pool, sql, %{":id" => 1})

    assert {:ok, %{columns: ["x", "x"], rows: []}} =
             SQLitePool.read(__MODULE__, sql, %{":id" => 3})
  end

  test "rejects a missing file and invalid sizes", %{path: path} do
    assert {:error, %SQLiteNIF.Error{code: 14}} =
             SQLitePool.start_link(database: path <> ".missing")

    for size <- [0, -1, 1.5] do
      assert_raise ArgumentError, fn -> SQLitePool.start_link(database: path, pool_size: size) end
    end
  end

  test "binds exact names and distinguishes text, blobs and NULL", %{path: path} do
    pool = start_supervised!({SQLitePool, database: path, pool_size: 1})
    sql = "SELECT :x, :x, $x, @x, :t, typeof(:t), :b, typeof(:b)"
    params = %{":x" => 3, "$x" => 1.5, "@x" => nil, ":t" => "a\0b", ":b" => {:blob, <<0, 255>>}}

    assert {:ok, %{rows: [[3, 3, 1.5, nil, "a\0b", "text", <<0, 255>>, "blob"]]}} =
             SQLitePool.read(pool, sql, params)

    assert {:ok, %{rows: [[nil, nil, 1.5, nil, "", "text", "", "blob"]]}} =
             SQLitePool.read(pool, sql, %{params | ":x" => nil, ":t" => "", ":b" => {:blob, ""}})
  end

  test "invalid input and SQLite errors leave the same statement ready for reuse", %{path: path} do
    pool = start_supervised!({SQLitePool, database: path, pool_size: 1})
    sql = "SELECT :id, json(:data)"
    params = %{":id" => 42, ":data" => "null"}
    assert {:ok, %{rows: [[42, "null"]]}} = SQLitePool.read(pool, sql, params)
    stmt = cached_statement(pool, sql)

    for bad <- [
          [],
          %{},
          %{id: 42, data: "null"},
          Map.put(params, ":extra", 0),
          %{params | ":data" => true},
          %{params | ":data" => {:blob, 1}},
          %{params | ":id" => 9_223_372_036_854_775_808}
        ] do
      assert_raise ArgumentError, fn -> SQLitePool.read(pool, sql, bad) end
    end

    for {bad, args} <- [
          {"SELECT ?", %{nil => 1}},
          {"SELECT ?1", %{"?1" => 1}},
          {"SELECT 1; SELECT 2", %{}},
          {["SELECT 1"], %{}}
        ] do
      assert_raise ArgumentError, fn -> SQLitePool.read(pool, bad, args) end
    end

    assert {:error, %SQLiteNIF.Error{}} = SQLitePool.read(pool, sql, %{params | ":data" => "bad"})
    assert {:error, %SQLiteNIF.Error{code: 8}} = SQLitePool.read(pool, "DELETE FROM items")
    assert {:error, %SQLiteNIF.Error{}} = SQLitePool.read(pool, "SEL 1")
    assert ^stmt = cached_statement(pool, sql)
    assert {:ok, %{rows: [[1, "null"]]}} = SQLitePool.read(pool, sql, %{params | ":id" => 1})
  end

  test "rolls back an open transaction and refreshes cached rows and metadata", %{
    path: path,
    writer: db
  } do
    pool = start_supervised!({SQLitePool, database: path, pool_size: 1})
    sql = "SELECT * FROM items WHERE id = 1"
    assert {:ok, %{rows: [[1, "tea"]]}} = SQLitePool.read(pool, sql)
    stmt = cached_statement(pool, sql)
    assert {:error, :open_transaction} = SQLitePool.read(pool, "BEGIN")
    assert {:error, %SQLiteNIF.Error{code: 8}} = SQLitePool.read(pool, "BEGIN IMMEDIATE")
    assert :ok = SQLiteNIF.exec(db, "ALTER TABLE items ADD COLUMN n INTEGER DEFAULT 3")

    assert {:ok, %{columns: ["id", "name", "n"], rows: [[1, "tea", 3]]}} =
             Task.await(Task.async(fn -> SQLitePool.read(pool, sql) end))

    assert ^stmt = cached_statement(pool, sql)
  end

  test "a timed out waiter cannot take a replacement after borrower death", %{path: path} do
    pool = start_supervised!({SQLitePool, database: path, pool_size: 1})
    {pid, mon, cache} = hold_reader(pool)
    assert {:timeout, _} = catch_exit(SQLitePool.read(pool, "SELECT 1", %{}, 10))
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^mon, :process, ^pid, :killed}
    assert {:ok, %{rows: [[2]]}} = SQLitePool.read(pool, "SELECT 2", %{}, 2_000)
    assert :undefined == :ets.info(cache)
  end

  test "a second reader works while the first is occupied", %{path: path} do
    pool = start_supervised!({SQLitePool, database: path, pool_size: 2})
    {pid, mon, cache} = hold_reader(pool)
    assert {:ok, %{rows: [[1]]}} = SQLitePool.read(pool, "SELECT 1")
    assert :ets.info(cache, :size) == 0
    send(pid, :release)
    assert_receive {:DOWN, ^mon, :process, ^pid, :normal}
  end

  test "invalid timeouts never request a connection", %{path: path} do
    pool = start_supervised!({SQLitePool, database: path, pool_size: 1})

    for timeout <- [4_294_967_296, -1, 0.5] do
      assert_raise ArgumentError, fn -> SQLitePool.read(pool, "SELECT 1", %{}, timeout) end
    end

    assert {:ok, %{rows: [[1]]}} = SQLitePool.read(pool, "SELECT 1", %{}, 1_000)
  end

  test "a temporary table cannot shadow the next caller's data", %{path: path} do
    pool = start_supervised!({SQLitePool, database: path, pool_size: 1})

    assert {:error, %SQLiteNIF.Error{code: 8}} =
             SQLitePool.read(pool, "CREATE TEMP TABLE items AS SELECT 'other' AS name")

    assert {:ok, %{rows: [["tea"]]}} =
             Task.await(
               Task.async(fn -> SQLitePool.read(pool, "SELECT name FROM items WHERE id = 1") end)
             )
  end

  test "shutdown finalizes cached statements before closing the reader", %{path: path} do
    pool = start_supervised!({SQLitePool, database: path, pool_size: 1})
    sql = "SELECT 123"
    assert {:ok, %{rows: [[123]]}} = SQLitePool.read(pool, sql, %{}, :infinity)
    stmt = cached_statement(pool, sql)
    assert :ok = stop_supervised(SQLitePool)
    assert_raise ArgumentError, fn -> SQLiteNIF.sql(stmt) end
  end

  test "a reader reports a failed close and can retry after finalization", %{path: path} do
    assert {:ok, %SQLitePool.Conn{} = conn} = SQLitePool.Conn.open(path)
    assert {:ok, stmt} = SQLiteNIF.prepare(conn.db, "SELECT 1")
    assert {:error, %SQLiteNIF.Error{code: 5}} = SQLitePool.Conn.close(conn)
    assert :ok = SQLiteNIF.finalize(stmt)
    assert :ok = SQLitePool.Conn.close(conn)
  end

  test "a borrower cannot change reader settings or attach another database", %{path: path} do
    pool = start_supervised!({SQLitePool, database: path, pool_size: 1})
    sql = "SELECT 'a' LIKE 'A'"
    assert {:ok, %{rows: [[1]]}} = SQLitePool.read(pool, sql)
    stmt = cached_statement(pool, sql)

    for command <- [
          "/* setup */ PrAgMa main.case_sensitive_like(ON)",
          "PRAGMA query_only = OFF",
          "PRAGMA ignore_check_constraints = 1; SELECT 1",
          "ATTACH DATABASE ':memory:' AS extra",
          "DETACH DATABASE extra"
        ] do
      assert {:error, %SQLiteNIF.Error{code: 23}} = SQLitePool.read(pool, command)
    end

    assert {:ok, %{rows: [[1]]}} = Task.await(Task.async(fn -> SQLitePool.read(pool, sql) end))
    assert ^stmt = cached_statement(pool, sql)
    assert {:ok, %{rows: [[1]]}} = SQLitePool.read(pool, "PRAGMA query_only")

    assert {:ok, %{rows: [["id"], ["name"]]}} =
             SQLitePool.read(pool, "SELECT name FROM pragma_table_info('items') ORDER BY cid")
  end

  test "rejects positional parameters before caching and identifies missing names", %{path: path} do
    pool = start_supervised!({SQLitePool, database: path, pool_size: 1})

    for sql <- ["SELECT ?", "SELECT ?1", "SELECT :id, ?3"] do
      assert_raise ArgumentError, ~r/positional/, fn -> SQLitePool.read(pool, sql) end
    end

    assert_raise ArgumentError, ~r/:id/, fn ->
      SQLitePool.read(pool, "SELECT :id", %{"id" => 1})
    end

    assert 1 ==
             NimblePool.checkout!(pool, :read, fn _, conn ->
               {:ets.info(conn.stmts, :size), :ok}
             end)
  end

  defp cached_statement(pool, sql) do
    NimblePool.checkout!(pool, :read, fn _, conn ->
      [{^sql, stmt, _}] = :ets.lookup(conn.stmts, sql)
      {stmt, :ok}
    end)
  end

  defp hold_reader(pool) do
    parent = self()

    {pid, mon} =
      spawn_monitor(fn ->
        NimblePool.checkout!(pool, :read, fn _, conn ->
          send(parent, {:ready, self(), conn.stmts})

          receive do
            :release -> {:ok, :ok}
          after
            5_000 -> exit(:held_too_long)
          end
        end)
      end)

    assert_receive {:ready, ^pid, cache}, 2_000
    {pid, mon, cache}
  end
end
