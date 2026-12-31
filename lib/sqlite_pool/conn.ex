defmodule SQLitePool.Conn do
  defstruct [:db, :stmts]

  def open(path) do
    with {:ok, db} <- SQLiteNIF.open(path, [:readonly, :fullmutex]) do
      case SQLiteNIF.exec(db, "PRAGMA query_only = ON") do
        :ok ->
          {:ok, db}

        {:error, _} = error ->
          SQLiteNIF.close(db)
          error
      end
    end
  end

  def new(db), do: %__MODULE__{db: db, stmts: :ets.new(__MODULE__, [:public])}

  def close(%{db: db, stmts: stmts}) do
    :ets.foldl(fn {_, stmt, _}, _ -> SQLiteNIF.finalize(stmt) end, :ok, stmts)
    :ets.delete(stmts)
    SQLiteNIF.close(db)
  end

  def read(conn, sql, params) do
    result =
      try do
        with {:ok, stmt, names} <- prepare(conn, sql) do
          execute(conn, sql, stmt, names, params)
        end
      rescue
        error in ArgumentError -> {:raise, error, __STACKTRACE__}
      end

    if SQLiteNIF.get_autocommit(conn.db) == 1 do
      {result, :ok}
    else
      case SQLiteNIF.exec(conn.db, "ROLLBACK") do
        :ok -> {{:error, :open_transaction}, :ok}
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
          names =
            for i <- 1..SQLiteNIF.bind_parameter_count(stmt)//1 do
              SQLiteNIF.bind_parameter_name(stmt, i)
            end

          :ets.insert(conn.stmts, {sql, stmt, names})
          {:ok, stmt, names}
        end
    end
  end

  defp execute(conn, sql, stmt, names, params) do
    result =
      try do
        with :ok <- bind(stmt, names, params),
             {:ok, rows} <- SQLiteNIF.fetch_all(stmt) do
          {:ok, %{columns: SQLiteNIF.column_names(stmt), rows: rows}}
        end
      rescue
        error in ArgumentError -> {:raise, error, __STACKTRACE__}
      end

    case SQLiteNIF.clear_bindings(stmt) do
      :ok ->
        result

      {:error, _} = error ->
        :ets.delete(conn.stmts, sql)
        SQLiteNIF.finalize(stmt)
        if match?({:ok, _}, result), do: error, else: result
    end
  end

  defp bind(stmt, names, params) do
    unless length(names) == map_size(params) do
      raise ArgumentError, "expected #{length(names)} named parameters, got #{map_size(params)}"
    end

    bind(stmt, names, params, 1)
  end

  defp bind(_stmt, [], _params, _index), do: :ok

  defp bind(stmt, [name | rest], params, index) do
    unless is_binary(name) and not match?("?" <> _, name) and is_map_key(params, name) do
      raise ArgumentError, "expected a map matching the named SQL parameters"
    end

    with :ok <- bind_value(stmt, index, Map.fetch!(params, name)) do
      bind(stmt, rest, params, index + 1)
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
