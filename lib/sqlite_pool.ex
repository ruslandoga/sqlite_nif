defmodule SQLitePool do
  @behaviour NimblePool
  alias SQLitePool.Conn
  require Logger

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  def start_link(opts) do
    opts = Keyword.validate!(opts, [:database, :pool_size, :name])
    path = Keyword.fetch!(opts, :database)
    size = Keyword.get(opts, :pool_size, :erlang.system_info(:dirty_io_schedulers))

    unless is_integer(size) and size > 0,
      do: raise(ArgumentError, "expected a positive pool_size")

    with {:ok, readers} <- open_readers(path, size, []) do
      pool_opts =
        [worker: {__MODULE__, {path, readers}}, pool_size: size] ++ Keyword.take(opts, [:name])

      case NimblePool.start_link(pool_opts) do
        {:ok, _} = ok ->
          ok

        error ->
          Enum.each(readers, &close_reader/1)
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

  defp open_readers(_path, 0, readers), do: {:ok, readers}

  defp open_readers(path, count, readers) do
    case Conn.open(path) do
      {:ok, conn} ->
        open_readers(path, count - 1, [conn | readers])

      {:error, _} = error ->
        Enum.each(readers, &close_reader/1)
        error
    end
  end

  @impl true
  def init_worker({path, [conn | rest]}), do: {:ok, with_cache(conn), {path, rest}}

  def init_worker({path, []} = state) do
    case Conn.open(path) do
      {:ok, conn} ->
        {:ok, with_cache(conn), state}

      {:error, error} ->
        NimblePool.cast(self(), {:stop, error})
        raise error
    end
  end

  defp with_cache(conn), do: %{conn | stmts: :ets.new(Conn, [:public])}

  defp close_reader(conn) do
    case Conn.close(conn) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error("Failed to close SQLite reader: #{Exception.message(error)}")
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
      close_reader(conn)
    else
      :ets.delete(conn.stmts)
    end

    {:ok, state}
  end
end
