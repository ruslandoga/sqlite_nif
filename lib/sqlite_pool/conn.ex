defmodule SQLitePool.Conn do
  @moduledoc """
  A read-only SQLite connection used internally by `SQLitePool`.

  The pool owns the statement cache. Each borrower has exclusive use of
  the connection and its statements until the read and cleanup finish.
  """

  @typedoc """
  An open reader. The pool sets `stmts` to its per-connection ETS table
  when it starts the worker.
  """
  @type t :: %__MODULE__{db: SQLiteNIF.db(), stmts: :ets.tid() | nil}
  defstruct [:db, :stmts]

  @doc """
  Opens an existing database read-only.

  The pool creates the cache in its own process after opening the readers.
  """
  @spec open(Path.t()) :: {:ok, t()} | SQLiteNIF.error()
  def open(path) do
    with {:ok, db} <- SQLiteNIF.open(path, [:readonly]) do
      {:ok, %__MODULE__{db: db}}
    end
  end

  @doc "Finalizes all cached statements and closes the reader, returning the first error."
  @spec close(t()) :: :ok | SQLiteNIF.error()
  def close(%__MODULE__{db: db, stmts: stmts}) do
    result = finalize_statements(stmts)
    closed = SQLiteNIF.close(db)
    if result == :ok, do: closed, else: result
  end

  defp finalize_statements(nil), do: :ok

  defp finalize_statements(stmts) do
    result =
      :ets.foldl(
        fn {_, stmt, _}, acc ->
          status = SQLiteNIF.finalize(stmt)
          if acc == :ok, do: status, else: acc
        end,
        :ok,
        stmts
      )

    :ets.delete(stmts)
    result
  end

  @doc """
  Runs one statement and returns its result with the check-in action.

  Raises `ArgumentError` for invalid parameters or a statement that leaves
  a transaction open. A failed rollback requires discarding the connection.
  """
  @spec read(t(), binary(), map()) ::
          {{:ok, %{columns: [binary()], rows: [SQLiteNIF.row()]}} | SQLiteNIF.error(),
           :ok | :discard}
  def read(%__MODULE__{} = conn, sql, params) do
    result =
      with {:ok, stmt, names} <- prepare(conn, sql) do
        execute(conn, sql, stmt, names, params)
      end

    if SQLiteNIF.get_autocommit(conn.db) == 1 do
      {result, :ok}
    else
      case SQLiteNIF.exec(conn.db, "ROLLBACK") do
        :ok -> raise ArgumentError, "a pooled read cannot leave a transaction open"
        {:error, _} = error -> {error, :discard}
      end
    end
  end

  defp prepare(conn, sql) do
    case :ets.lookup(conn.stmts, sql) do
      [{_, stmt, names}] ->
        {:ok, stmt, names}

      [] ->
        with {:ok, stmt} <- SQLiteNIF.prepare(conn.db, sql) do
          names = for i <- 1..SQLiteNIF.bind_parameter_count(stmt)//1, do: parameter_name(stmt, i)
          :ets.insert(conn.stmts, {:binary.copy(sql), stmt, names})
          {:ok, stmt, names}
        end
    end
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
    with :ok <- bind(stmt, names, params),
         {:ok, rows} <- SQLiteNIF.fetch_all(stmt) do
      {:ok, %{columns: SQLiteNIF.column_names(stmt), rows: rows}}
    end
  rescue
    error in ArgumentError ->
      clear_bindings(conn, sql, stmt)
      reraise error, __STACKTRACE__
  else
    result ->
      cleanup = clear_bindings(conn, sql, stmt)
      if match?({:ok, _}, result) and cleanup != :ok, do: cleanup, else: result
  end

  defp clear_bindings(conn, sql, stmt) do
    case SQLiteNIF.clear_bindings(stmt) do
      :ok ->
        :ok

      {:error, _} = error ->
        :ets.delete(conn.stmts, sql)
        SQLiteNIF.finalize(stmt)
        error
    end
  end

  defp bind(stmt, names, params) do
    if length(names) != map_size(params) do
      raise ArgumentError, "expected #{length(names)} named parameters, got #{map_size(params)}"
    end

    bind(stmt, names, params, 1)
  end

  defp bind(_stmt, [], _params, _index), do: :ok

  defp bind(stmt, [name | rest], params, index) do
    case Map.fetch(params, name) do
      {:ok, value} ->
        with :ok <- bind_value(stmt, index, value) do
          bind(stmt, rest, params, index + 1)
        end

      :error ->
        raise ArgumentError, "missing SQL parameter #{inspect(name)}"
    end
  end

  defp bind_value(stmt, i, nil), do: SQLiteNIF.bind_null(stmt, i)

  defp bind_value(stmt, i, n) when is_integer(n) and :erlang.bsr(n, 63) in [0, -1],
    do: SQLiteNIF.bind_integer(stmt, i, n)

  defp bind_value(stmt, i, n) when is_float(n), do: SQLiteNIF.bind_float(stmt, i, n)
  defp bind_value(stmt, i, s) when is_binary(s), do: SQLiteNIF.bind_text(stmt, i, s)
  defp bind_value(stmt, i, {:blob, b}) when is_binary(b), do: SQLiteNIF.bind_blob(stmt, i, b)
  defp bind_value(_, i, _), do: raise(ArgumentError, "invalid value for parameter #{i}")
end
