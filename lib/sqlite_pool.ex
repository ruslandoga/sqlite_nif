defmodule SQLitePool do
  @behaviour NimblePool

  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  end

  def start_link(opts) do
    opts = Keyword.validate!(opts, [:database, :pool_size, :name])
    path = Keyword.fetch!(opts, :database)
    size = Keyword.get(opts, :pool_size, :erlang.system_info(:dirty_io_schedulers))

    if not is_integer(size) or size <= 0 do
      raise ArgumentError, "expected a positive pool_size"
    end

    if path == ":memory:" do
      raise ArgumentError,
            "Each :memory: connection has its own database. " <>
              "SQLite can share an in-memory database using a URI such as " <>
              "file:pool?mode=memory&cache=shared. SQLitePool does not support URI filenames."
    end

    path =
      if is_binary(path) and path != "" and Path.type(path) == :relative do
        Path.absname(path)
      else
        path
      end

    with {:ok, readers} <- open_readers(path, size, []) do
      pool_opts =
        [worker: {__MODULE__, {path, readers}}, pool_size: size] ++ Keyword.take(opts, [:name])

      case NimblePool.start_link(pool_opts) do
        {:ok, _} = ok ->
          ok

        error ->
          Enum.each(readers, &SQLiteNIF.close/1)
          error
      end
    end
  end

  def read(pool, sql, params \\ %{}, timeout \\ 5_000) do
    if not is_binary(sql) or not is_map(params) do
      raise ArgumentError, "expected binary SQL and a map of named parameters"
    end

    if timeout != :infinity and timeout not in 0..4_294_967_295 do
      raise ArgumentError, "expected a valid checkout timeout in milliseconds or :infinity"
    end

    run = fn _, conn -> run_read(conn, sql, params) end

    case NimblePool.checkout!(pool, :read, run, timeout) do
      {%ArgumentError{} = error, stack} ->
        reraise error, stack

      :rolled_back ->
        raise ArgumentError, "a pooled read cannot leave a transaction open"

      result ->
        result
    end
  end

  defp prune_args([{SQLiteNIF, function, args, info} | rest]) when is_list(args) do
    [{SQLiteNIF, function, length(args), info} | rest]
  end

  defp prune_args(stack) do
    stack
  end

  defp open_readers(_path, 0, readers) do
    {:ok, readers}
  end

  defp open_readers(path, count, readers) do
    case open_reader(path) do
      {:ok, db} ->
        open_readers(path, count - 1, [db | readers])

      {:error, _} = error ->
        Enum.each(readers, &SQLiteNIF.close/1)
        error
    end
  end

  defp open_reader(path) do
    SQLiteNIF.open(path, [:readonly])
  end

  @impl NimblePool
  def init_worker({path, [db | rest]}) do
    {:ok, with_cache(db), {path, rest}}
  end

  def init_worker({path, []} = state) do
    case open_reader(path) do
      {:ok, db} ->
        {:ok, with_cache(db), state}

      {:error, error} ->
        NimblePool.cast(self(), {:stop, error})
        raise error
    end
  end

  defp with_cache(db) do
    %{db: db, stmts: :ets.new(__MODULE__, [:public])}
  end

  @impl NimblePool
  def handle_pool_cast({:stop, error}, state) do
    {:stop, error, state}
  end

  @impl NimblePool
  def handle_checkout(:read, _from, conn, state) do
    {:ok, conn, conn, state}
  end

  @impl NimblePool
  def handle_checkin(:ok, _from, conn, state) do
    {:ok, conn, state}
  end

  def handle_checkin(:discard, _from, _conn, state) do
    {:remove, :discard, state}
  end

  @impl NimblePool
  def terminate_worker(reason, %{stmts: stmts} = conn, state) do
    if reason in [:shutdown, :normal, :discard] do
      :ok = close_reader(conn)
    else
      :ets.delete(stmts)
    end

    {:ok, state}
  end

  defp close_reader(%{db: db, stmts: stmts}) do
    result = finalize_statements(stmts)
    closed = SQLiteNIF.close(db)

    if result == :ok do
      closed
    else
      result
    end
  end

  defp finalize_statements(stmts) do
    result =
      :ets.foldl(
        fn {_, stmt, _}, acc ->
          status = SQLiteNIF.finalize(stmt)

          if acc == :ok do
            status
          else
            acc
          end
        end,
        :ok,
        stmts
      )

    :ets.delete(stmts)
    result
  end

  defp run_read(%{db: db} = conn, sql, params) do
    result =
      with {:ok, stmt, names} <- prepare(conn, sql) do
        execute(conn, sql, stmt, names, params)
      end

    if SQLiteNIF.get_autocommit(db) == 1 do
      {result, :ok}
    else
      case SQLiteNIF.exec(db, "ROLLBACK") do
        :ok -> {:rolled_back, :ok}
        {:error, _} = error -> {error, :discard}
      end
    end
  end

  defp prepare(%{db: db, stmts: stmts}, sql) do
    case :ets.lookup(stmts, sql) do
      [{_, stmt, names}] ->
        {:ok, stmt, names}

      [] ->
        with {:ok, stmt} <- SQLiteNIF.prepare(db, sql) do
          names =
            for i <- 1..SQLiteNIF.bind_parameter_count(stmt)//1 do
              parameter_name(stmt, i)
            end

          :ets.insert(stmts, {:binary.copy(sql), stmt, names})
          {:ok, stmt, names}
        end
    end
  rescue
    error in ArgumentError -> {error, prune_args(__STACKTRACE__)}
  end

  defp parameter_name(stmt, index) do
    case SQLiteNIF.bind_parameter_name(stmt, index) do
      <<prefix, _::binary>> = name when prefix in [?:, ?@, ?$] ->
        name

      _ ->
        :ok = SQLiteNIF.finalize(stmt)
        raise ArgumentError, "positional parameter at index #{index}, expected a named parameter"
    end
  end

  defp execute(conn, sql, stmt, names, params) do
    with :ok <- bind_all(stmt, names, params),
         {:ok, rows} <- SQLiteNIF.fetch_all(stmt) do
      {:ok, %{columns: SQLiteNIF.column_names(stmt), rows: rows}}
    end
  rescue
    error in ArgumentError ->
      clear_bindings(conn, sql, stmt)
      {error, prune_args(__STACKTRACE__)}
  else
    result ->
      cleanup = clear_bindings(conn, sql, stmt)

      if match?({:ok, _}, result) and cleanup != :ok do
        cleanup
      else
        result
      end
  end

  defp clear_bindings(%{stmts: stmts}, sql, stmt) do
    case SQLiteNIF.clear_bindings(stmt) do
      :ok ->
        :ok

      {:error, _} = error ->
        :ets.delete(stmts, sql)
        SQLiteNIF.finalize(stmt)
        error
    end
  end

  defp bind_all(stmt, names, params) do
    if length(names) != map_size(params) do
      raise ArgumentError, "expected #{length(names)} named parameters, got #{map_size(params)}"
    end

    bind_all(stmt, names, params, 1)
  end

  defp bind_all(_stmt, [], _params, _index) do
    :ok
  end

  defp bind_all(stmt, [name | rest], params, index) do
    result =
      case Map.fetch(params, name) do
        {:ok, nil} ->
          SQLiteNIF.bind_null(stmt, index)

        {:ok, n} when is_integer(n) and :erlang.bsr(n, 63) in [0, -1] ->
          SQLiteNIF.bind_integer(stmt, index, n)

        {:ok, n} when is_float(n) ->
          SQLiteNIF.bind_float(stmt, index, n)

        {:ok, text} when is_binary(text) ->
          SQLiteNIF.bind_text(stmt, index, text)

        {:ok, {:blob, blob}} when is_binary(blob) ->
          SQLiteNIF.bind_blob(stmt, index, blob)

        {:ok, _} ->
          raise ArgumentError, "invalid value for parameter #{index}"

        :error ->
          raise ArgumentError, "missing SQL parameter #{inspect(name)}"
      end

    with :ok <- result do
      bind_all(stmt, rest, params, index + 1)
    end
  end
end
