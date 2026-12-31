defmodule SQLitePool do
  @behaviour NimblePool
  alias SQLitePool.Conn

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  def start_link(opts) do
    opts = Keyword.validate!(opts, [:database, :pool_size, :name])
    path = Keyword.fetch!(opts, :database)
    size = Keyword.get(opts, :pool_size, :erlang.system_info(:dirty_io_schedulers))

    unless is_integer(size) and size > 0,
      do: raise(ArgumentError, "expected a positive pool_size")

    with {:ok, dbs} <- open_readers(path, size, []) do
      pool_opts =
        [worker: {__MODULE__, {path, dbs}}, pool_size: size] ++ Keyword.take(opts, [:name])

      case NimblePool.start_link(pool_opts) do
        {:ok, _} = ok ->
          ok

        error ->
          Enum.each(dbs, &SQLiteNIF.close/1)
          error
      end
    end
  end

  def read(pool, sql, params \\ %{}, timeout \\ 5_000) do
    unless is_binary(sql) and is_map(params) do
      raise ArgumentError, "expected binary SQL and a map of named parameters"
    end

    unless timeout == :infinity or timeout in 0..4_294_967_295 do
      raise ArgumentError, "expected a valid checkout timeout in milliseconds or :infinity"
    end

    run = fn _, conn -> Conn.read(conn, sql, params) end

    case NimblePool.checkout!(pool, :read, run, timeout) do
      {:raise, error, stack} -> reraise error, stack
      result -> result
    end
  end

  defp open_readers(_path, 0, dbs), do: {:ok, dbs}

  defp open_readers(path, count, dbs) do
    case Conn.open(path) do
      {:ok, db} ->
        open_readers(path, count - 1, [db | dbs])

      {:error, _} = error ->
        Enum.each(dbs, &SQLiteNIF.close/1)
        error
    end
  end

  @impl true
  def init_worker({path, [db | rest]}), do: {:ok, Conn.new(db), {path, rest}}

  def init_worker({path, []} = state) do
    case Conn.open(path) do
      {:ok, db} ->
        {:ok, Conn.new(db), state}

      {:error, error} ->
        NimblePool.cast(self(), {:stop, error})
        raise error
    end
  end

  @impl true
  def handle_pool_cast({:stop, error}, state), do: {:stop, error, state}

  @impl true
  def handle_checkout(:read, _from, conn, state), do: {:ok, conn, conn, state}

  @impl true
  def handle_checkin(:ok, _from, conn, state), do: {:ok, conn, state}
  def handle_checkin(:discard, _from, _conn, state), do: {:remove, :discard, state}

  @impl true
  def terminate_worker(reason, conn, state) do
    if reason in [:shutdown, :normal, :discard] do
      Conn.close(conn)
    else
      :ets.delete(conn.stmts)
    end

    {:ok, state}
  end
end
