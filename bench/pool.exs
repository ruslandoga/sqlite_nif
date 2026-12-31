defmodule PoolBench do
  alias SQLiteNIF, as: S

  def run do
    ms = String.to_integer(System.get_env("BENCH_MS", "750"))
    readers = :erlang.system_info(:dirty_io_schedulers)
    path = Path.join(System.tmp_dir!(), "pool-#{Base.encode16(:crypto.strong_rand_bytes(10))}.db")
    {:ok, writer} = S.open(path, [:readwrite, :create])

    try do
      [["wal"]] = query(writer, "PRAGMA journal_mode=WAL")
      [[sqlite]] = query(writer, "SELECT sqlite_version()")

      :ok =
        S.exec(writer, """
        CREATE TABLE items (id INTEGER PRIMARY KEY, payload BLOB);
        WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i<10000)
        INSERT INTO items SELECT i, zeroblob(512) FROM seq;
        """)

      IO.puts(
        "SQLite #{sqlite}, Elixir #{System.version()}, OTP #{System.otp_release()}, " <>
          "schedulers #{System.schedulers_online()}, dirty IO #{readers}, #{ms} ms/trial"
      )

      IO.puts("round,rows,mode,readers,callers,qps,p50_us,p99_us")

      cases = [
        {:prepared, 1, 1},
        {:fresh, 1, 1},
        {:pinned, 1, 1},
        {:pool, 1, 1},
        {:prepared, 8, 8},
        {:pool, 1, 8},
        {:pool, 8, 8},
        {:pool, readers, 1},
        {:pool, readers, 8},
        {:pool, readers, 32}
      ]

      for trial <- 1..4, rows <- [1, 100] do
        order = if rem(trial, 2) == 1, do: cases, else: Enum.reverse(cases)

        sql =
          if rows == 1,
            do: "SELECT id, payload FROM items WHERE id = :id",
            else: "SELECT id, payload FROM items WHERE id >= :id ORDER BY id LIMIT 100"

        for {mode, size, clients} <- Enum.uniq(order) do
          {reads, close} = open(path, mode, size, clients, sql)

          try do
            times = measure(reads, rows, ms)
            count = length(times)
            p50 = Enum.at(times, ceil(count * 0.50) - 1)
            p99 = Enum.at(times, ceil(count * 0.99) - 1)
            qps = round(count * 1000 / ms)
            result = [trial, rows, mode, size, clients, qps, p50 / 1000, p99 / 1000]
            IO.puts(Enum.join(result, ","))
          after
            :ok = close.()
          end
        end
      end
    after
      :ok = S.close(writer)
      File.rm!(path)
    end
  end

  defp query(db, sql) do
    {:ok, stmt} = S.prepare(db, sql)
    {:ok, rows} = S.fetch_all(stmt)
    :ok = S.finalize(stmt)
    rows
  end

  defp open(path, :pool, readers, clients, sql) do
    {:ok, pool} = SQLitePool.start_link(database: path, pool_size: readers)
    read = fn key -> SQLitePool.read(pool, sql, %{":id" => key}) end
    {List.duplicate(read, clients), fn -> NimblePool.stop(pool) end}
  end

  defp open(path, mode, size, size, sql) do
    connections = for _ <- 1..size, do: open_reader(path, mode, sql)
    {reads, closes} = Enum.unzip(connections)
    {reads, fn -> Enum.each(closes, fn close -> :ok = close.() end) end}
  end

  defp open_reader(path, :pinned, sql) do
    {:ok, conn} = SQLitePool.Conn.open(path)
    conn = %{conn | stmts: :ets.new(__MODULE__, [:public])}

    read = fn key ->
      {result, :ok} = SQLitePool.Conn.read(conn, sql, %{":id" => key})
      result
    end

    {read, fn -> SQLitePool.Conn.close(conn) end}
  end

  defp open_reader(path, mode, sql) do
    {:ok, db} = S.open(path, [:readonly])
    cached = if mode == :prepared, do: S.prepare(db, sql)

    read = fn key ->
      {:ok, stmt} = cached || S.prepare(db, sql)
      :ok = S.bind_integer(stmt, 1, key)
      {:ok, rows} = S.fetch_all(stmt)
      names = S.column_names(stmt)
      :ok = S.clear_bindings(stmt)
      if mode == :fresh, do: :ok = S.finalize(stmt)
      1 = S.get_autocommit(db)
      {:ok, %{columns: names, rows: rows}}
    end

    close = fn ->
      if cached, do: :ok = S.finalize(elem(cached, 1))
      S.close(db)
    end

    {read, close}
  end

  defp verify(read, rows, id) do
    for i <- 1..10 do
      key = rem(i * 7919 + id, 9901) + 1
      expected = for id <- key..(key + rows - 1), do: [id, <<0::4096>>]
      {:ok, %{columns: ["id", "payload"], rows: ^expected}} = read.(key)
    end
  end

  defp measure(reads, rows, ms) do
    parent = self()

    tasks =
      for {read, id} <- Enum.with_index(reads, 1) do
        Task.async(fn ->
          verify(read, rows, id)
          send(parent, :ready)

          receive do
            {:go, deadline} -> sample(read, id, deadline, [])
          end
        end)
      end

    for _ <- tasks do
      receive do
        :ready -> :ok
      after
        5000 -> raise "warmup timed out"
      end
    end

    deadline = System.monotonic_time(:nanosecond) + ms * 1_000_000
    for task <- tasks, do: send(task.pid, {:go, deadline})
    tasks |> Task.await_many(ms + 5000) |> Enum.concat() |> Enum.sort()
  end

  defp sample(read, key, deadline, times) do
    start = System.monotonic_time(:nanosecond)
    {:ok, %{rows: [[^key, _] | _]}} = read.(key)
    stop = System.monotonic_time(:nanosecond)

    if stop <= deadline do
      sample(read, rem(key + 7918, 9901) + 1, deadline, [stop - start | times])
    else
      times
    end
  end
end

PoolBench.run()
