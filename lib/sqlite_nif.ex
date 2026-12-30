defmodule SQLiteNIF do
  @moduledoc """
  SQLite bindings for Elixir.
  """

  @type db :: reference
  @type stmt :: reference
  @type value :: binary | number | nil
  @type row :: [value]

  defmodule Error do
    @moduledoc "A SQLite result code and its error message."
    defexception [:code, :message]
    @type t :: %__MODULE__{code: integer, message: String.t()}
  end

  @type error :: {:error, Error.t()}

  open_flags = [
    readonly: 0x00000001,
    readwrite: 0x00000002,
    create: 0x00000004,
    deleteonclose: 0x00000008,
    exclusive: 0x00000010,
    autoproxy: 0x00000020,
    uri: 0x00000040,
    memory: 0x00000080,
    main_db: 0x00000100,
    temp_db: 0x00000200,
    transient_db: 0x00000400,
    main_journal: 0x00000800,
    temp_journal: 0x00001000,
    subjournal: 0x00002000,
    super_journal: 0x00004000,
    nomutex: 0x00008000,
    fullmutex: 0x00010000,
    sharedcache: 0x00020000,
    privatecache: 0x00040000,
    wal: 0x00080000,
    nofollow: 0x01000000,
    exrescode: 0x02000000
  ]

  open_flag_names = Enum.map(open_flags, fn {name, _value} -> name end)
  open_flag_union = Enum.reduce(open_flag_names, &{:|, [], [&1, &2]})
  @type open_flag :: unquote(open_flag_union)

  for {name, value} <- open_flags do
    defp open_flag(unquote(name)), do: unquote(value)
  end

  defp open_flag(invalid) do
    raise ArgumentError, "unknown flag: #{inspect(invalid)}"
  end

  @spec bor_open_flags([open_flag], integer) :: integer
  defp bor_open_flags([flag | flags], acc) do
    bor_open_flags(flags, Bitwise.bor(acc, open_flag(flag)))
  end

  defp bor_open_flags([] = _done, result), do: result

  @doc """
  Opens a database using [sqlite3_open_v2()](https://www.sqlite.org/c3ref/open.html)

      iex> {:ok, _writer} = SQLiteNIF.open("test.db", [:readwrite, :create, :wal, :exrescode])
      iex> {:ok, _reader} = SQLiteNIF.open("test.db", [:readonly, :exrescode])
      iex> {:ok, _memory} = SQLiteNIF.open(":memory:", [:readwrite])

  """
  @spec open(Path.t(), [open_flag]) :: {:ok, db} | error
  def open(path, flags) do
    flags = bor_open_flags(flags, 0)

    case dirty_io_open_nif(c_str(path), flags) do
      db when is_reference(db) -> {:ok, db}
      rc -> error(rc)
    end
  end

  defp dirty_io_open_nif(_path, _flags), do: :erlang.nif_error(:undef)

  @doc """
  Closes a connection using [sqlite3_close()](https://www.sqlite.org/c3ref/close.html).

  Call `finalize/1` on every prepared statement before closing the connection.
  If any statement is outstanding, `close/1` returns
  `{:error, %SQLiteNIF.Error{code: 5}}` (`SQLITE_BUSY`), even if the statement
  has finished or been reset.
  The connection and its statements remain usable. Finalize the outstanding
  statements and retry.

  A successful close rolls back any open transaction. Closing the same
  connection again returns `:ok`.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT 1")
      iex> SQLiteNIF.finalize(stmt)
      :ok
      iex> SQLiteNIF.close(db)
      :ok

  If you drop the connection reference, outstanding statements keep the
  connection open until you finalize them or the garbage collector releases them.
  """
  @spec close(db) :: :ok | error
  def close(db) do
    case dirty_io_close_nif(db) do
      :ok = ok -> ok
      rc -> error(rc, errmsg(db))
    end
  end

  defp dirty_io_close_nif(_db), do: :erlang.nif_error(:undef)

  @doc "Same as `prepare/3` but with no flags."
  @spec prepare(db, binary) :: {:ok, stmt} | error
  def prepare(db, sql), do: prepare(db, sql, [])

  prepare_flags = [persistent: 0x01, normalize: 0x02, no_vtab: 0x04]
  prepare_flag_names = Enum.map(prepare_flags, fn {name, _value} -> name end)
  prepare_flag_union = Enum.reduce(prepare_flag_names, &{:|, [], [&1, &2]})
  @type prepare_flag :: unquote(prepare_flag_union)

  for {name, value} <- prepare_flags do
    defp prepare_flag(unquote(name)), do: unquote(value)
  end

  defp prepare_flag(invalid) do
    raise ArgumentError, "unknown flag: #{inspect(invalid)}"
  end

  @spec bor_prepare_flags([prepare_flag], integer) :: integer
  defp bor_prepare_flags([flag | flags], acc) do
    bor_prepare_flags(flags, Bitwise.bor(acc, prepare_flag(flag)))
  end

  defp bor_prepare_flags([] = _done, result), do: result

  @doc """
  Prepares a statement using [sqlite3_prepare_v3()](https://www.sqlite.org/c3ref/prepare.html).

  A function can return just the statement. It keeps its connection alive
  until finalization, even if the process that prepared it exits.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, _stmt} = SQLiteNIF.prepare(db, "SELECT ?", [:persistent])

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> SQLiteNIF.prepare(db, "SEL 42")
      {:error, %SQLiteNIF.Error{code: 1, message: ~s(near "SEL": syntax error)}}

  """
  @spec prepare(db, binary, [prepare_flag]) :: {:ok, stmt} | error
  def prepare(db, sql, flags) do
    flags = bor_prepare_flags(flags, 0)

    case prepare_nif(db, sql, flags) do
      stmt when is_reference(stmt) -> {:ok, stmt}
      rc -> error(rc, errmsg(db))
    end
  end

  defp prepare_nif(_db, _sql, _flags), do: :erlang.nif_error(:undef)

  @doc """
  Returns the highest bind parameter index, or zero if there are none.

  Repeated names share an index. A numbered parameter such as `?3` reserves
  slots through index 3 even if the statement omits `?1` and `?2`.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT ?, ?")
      iex> SQLiteNIF.bind_parameter_count(stmt)
      2

  """
  @spec bind_parameter_count(stmt) :: integer
  def bind_parameter_count(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Returns the index of a named parameter in a prepared statement.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT sql FROM sqlite_master WHERE name = :name")
      iex> SQLiteNIF.bind_parameter_index(stmt, ":name")
      1

  """
  @spec bind_parameter_index(stmt, String.t()) :: integer
  def bind_parameter_index(stmt, name) do
    bind_parameter_index_nif(stmt, c_str(name))
  end

  defp bind_parameter_index_nif(_stmt, _name), do: :erlang.nif_error(:undef)

  @doc """
  Returns the name of a parameter in a prepared statement.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT sql FROM sqlite_master WHERE name = :name")
      iex> SQLiteNIF.bind_parameter_name(stmt, 1)
      ":name"

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT ?")
      iex> SQLiteNIF.bind_parameter_name(stmt, 1)
      nil

  """
  @spec bind_parameter_name(stmt, integer) :: String.t() | nil
  def bind_parameter_name(_stmt, _idx), do: :erlang.nif_error(:undef)

  @dirty_bind_bytes 1024 * 1024

  @doc """
  Binds a text value to a prepared statement.

  Values of 1 MiB or larger are copied on a dirty CPU scheduler.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT ?")
      iex> SQLiteNIF.bind_text(stmt, 1, "Alice")
      :ok

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT 1")
      iex> SQLiteNIF.bind_text(stmt, 1, "Alice")
      {:error, %SQLiteNIF.Error{code: 25, message: "column index out of range"}}

  """
  @spec bind_text(stmt, integer, String.t()) :: :ok | error
  def bind_text(stmt, index, text) when byte_size(text) >= @dirty_bind_bytes do
    status(dirty_cpu_bind_text_nif(stmt, index, text), stmt)
  end

  def bind_text(stmt, index, text) do
    status(bind_text_nif(stmt, index, text), stmt)
  end

  defp bind_text_nif(_stmt, _index, _text), do: :erlang.nif_error(:undef)
  defp dirty_cpu_bind_text_nif(_stmt, _index, _text), do: :erlang.nif_error(:undef)

  @doc """
  Binds a blob value to a prepared statement.

  Values of 1 MiB or larger are copied on a dirty CPU scheduler.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT ?")
      iex> SQLiteNIF.bind_blob(stmt, 1, <<0, 0, 0>>)
      :ok

  """
  @spec bind_blob(stmt, integer, binary) :: :ok | error
  def bind_blob(stmt, index, blob) when byte_size(blob) >= @dirty_bind_bytes do
    status(dirty_cpu_bind_blob_nif(stmt, index, blob), stmt)
  end

  def bind_blob(stmt, index, blob) do
    status(bind_blob_nif(stmt, index, blob), stmt)
  end

  defp bind_blob_nif(_stmt, _index, _blob), do: :erlang.nif_error(:undef)
  defp dirty_cpu_bind_blob_nif(_stmt, _index, _blob), do: :erlang.nif_error(:undef)

  @doc """
  Binds an integer value to a prepared statement.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT ?")
      iex> SQLiteNIF.bind_integer(stmt, 1, 42)
      :ok

  """
  @spec bind_integer(stmt, integer, integer) :: :ok | error
  def bind_integer(stmt, index, integer) do
    status(bind_integer_nif(stmt, index, integer), stmt)
  end

  defp bind_integer_nif(_stmt, _index, _integer), do: :erlang.nif_error(:undef)

  @doc """
  Binds a float value to a prepared statement.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT ?")
      iex> SQLiteNIF.bind_float(stmt, 1, 3.14)
      :ok

  """
  @spec bind_float(stmt, integer, float) :: :ok | error
  def bind_float(stmt, index, float) do
    status(bind_float_nif(stmt, index, float), stmt)
  end

  defp bind_float_nif(_stmt, _index, _float), do: :erlang.nif_error(:undef)

  @doc """
  Binds a null value to a prepared statement.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT ?")
      iex> SQLiteNIF.bind_null(stmt, 1)
      :ok

  """
  @spec bind_null(stmt, integer) :: :ok | error
  def bind_null(stmt, index) do
    status(bind_null_nif(stmt, index), stmt)
  end

  defp bind_null_nif(_stmt, _index), do: :erlang.nif_error(:undef)

  @doc """
  Rewinds a prepared statement using [sqlite3_reset()](https://www.sqlite.org/c3ref/reset.html).

  If you stop after a `RETURNING` row, SQLite may first report a failed write
  during reset. Even when `reset/1` returns `{:error, error}`, the statement is
  ready to run again and retains its bindings.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT ?")
      iex> :ok = SQLiteNIF.bind_integer(stmt, 1, 42)
      iex> {:row, [42]} = SQLiteNIF.step(stmt)
      iex> :ok = SQLiteNIF.reset(stmt)
      iex> :ok = SQLiteNIF.bind_text(stmt, 1, "answer")
      iex> SQLiteNIF.step(stmt)
      {:row, ["answer"]}

  """
  @spec reset(stmt) :: :ok | error
  def reset(stmt), do: cleanup_result(reset_nif(stmt))

  defp reset_nif(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Releases the prepared statement and its reference to the connection.
  Other outstanding statements on the same connection remain usable.

  Finalizing an unfinished write can return `{:error, error}`. The statement
  is finalized even then. Calling `finalize/1` again returns `:ok`. Garbage
  collection also finalizes statements, but cannot report errors to you.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT ?")
      iex> SQLiteNIF.finalize(stmt)
      :ok

  """
  @spec finalize(stmt) :: :ok | error
  def finalize(stmt), do: cleanup_result(finalize_nif(stmt))

  defp finalize_nif(_stmt), do: :erlang.nif_error(:undef)

  defp cleanup_result(:ok), do: :ok
  defp cleanup_result({:error, rc, message}), do: error(rc, message)

  @doc """
  Executes a prepared statement once.

  A write with `RETURNING` can produce a row before the write succeeds.
  Keep stepping until `:done` confirms statement completion or you receive
  an error. If you stop early, check the result of `reset/1` or `finalize/1`.
  In an explicit transaction, you must also check the result of `COMMIT`.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT 1")
      iex> {:row, [1]} = SQLiteNIF.step(stmt)
      iex> SQLiteNIF.step(stmt)
      :done

  """
  @spec step(stmt) :: {:row, row} | :done | error
  def step(stmt), do: step_result(step_nif(stmt))

  defp step_nif(_stmt), do: :erlang.nif_error(:undef)

  @doc "Same as `step/1` but runs on a regular scheduler."
  @spec unsafe_step(stmt) :: {:row, row} | :done | error
  def unsafe_step(stmt), do: step_result(unsafe_step_nif(stmt))

  defp unsafe_step_nif(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Steps a prepared statement up to `count` times.

  Only `{:done, rows}` confirms statement completion. After `{:rows, rows}`,
  keep stepping or check the result of `reset/1` or `finalize/1`.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "select 1")
      iex> SQLiteNIF.step(stmt, 2)
      {:done, [[1]]}

  """
  @spec step(stmt, non_neg_integer) :: {:rows | :done, [row]} | error
  def step(stmt, count), do: step_result(dirty_io_step_nif(stmt, count))

  defp dirty_io_step_nif(_stmt, _count), do: :erlang.nif_error(:undef)

  @doc "Same as `step/2` but runs on a regular scheduler."
  @spec unsafe_step(stmt, non_neg_integer) :: {:rows | :done, [row]} | error
  def unsafe_step(stmt, count), do: step_result(step_nif(stmt, count))

  defp step_nif(_stmt, _count), do: :erlang.nif_error(:undef)

  defp step_result(:done), do: :done
  defp step_result(row) when is_list(row), do: {:row, row}
  defp step_result({tag, rows}), do: {tag, :lists.reverse(rows)}
  defp step_result({:error, rc, message}), do: error(rc, message)

  @doc """
  Causes any pending operation to stop at its earliest opportunity.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> cte = \"""
      ...> with recursive c(x) as (
      ...>   values(1) union all
      ...>   select x+1 from c where x < 10000000000000
      ...> ) select sum(x) from c
      ...> \"""
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, cte)
      iex> spawn(fn ->
      ...>   :timer.sleep(10)
      ...>   :ok = SQLiteNIF.interrupt(db)
      ...> end)
      iex> SQLiteNIF.step(stmt)
      {:error, %SQLiteNIF.Error{code: 9, message: "interrupted"}}

  """
  @spec interrupt(db) :: :ok
  def interrupt(_db), do: :erlang.nif_error(:undef)

  @doc """
  Returns all rows from a prepared statement.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT 1")
      iex> SQLiteNIF.fetch_all(stmt)
      {:ok, [[1]]}

  """
  @spec fetch_all(stmt) :: {:ok, [row]} | error
  def fetch_all(stmt) do
    case dirty_io_fetch_all_nif(stmt) do
      rows when is_list(rows) -> {:ok, :lists.reverse(rows)}
      {:error, rc, message} -> error(rc, message)
    end
  end

  defp dirty_io_fetch_all_nif(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Executes one prepared statement for each row of parameter values, in order.

  Use a statement with no result columns, such as an `INSERT`, `UPDATE` or
  `DELETE`. For a write with `RETURNING`, bind the values and call `step/1`
  until it returns `:done` or an error.

  Every nonempty batch, even a single row, requires an explicit transaction
  on the statement's connection. In autocommit mode, a valid nonempty batch
  raises `ArgumentError` before changing bindings or writing any rows.

  Replace `insert_all/3` with `exec_each/3` using the same arguments.
  If you previously used autocommit, use `exec/2` to run `BEGIN` or
  `BEGIN IMMEDIATE` before the call and `COMMIT` after `:done`. Check both
  results. An outermost `SAVEPOINT` also qualifies. If processes share the
  connection, coordinate access for the entire transaction.

  Supply one type and one value per bind parameter slot, in index order
  (see `bind_parameter_count/1`). Use `:integer` for signed 64-bit integers,
  `:float` for floats, and `:text` or `:blob` for binaries. Any type accepts
  `nil` as SQL NULL.

  Invalid arguments raise `ArgumentError` before any bindings change or rows
  are written. An empty batch checks the statement and types, preserves
  existing bindings and returns `:done` without requiring a transaction.
  For a statement with no parameters, pass `[]` as the types and one empty
  list per execution. For example, `exec_each(stmt, [], [[], []])` runs twice.

  Once execution starts, `exec_each/3` resets the statement after each row
  and clears all bindings when the batch ends, even on failure. You can bind
  new values immediately. If execution and cleanup both fail, you receive
  the first error.

  A SQLite error can leave earlier changes in the transaction. If a batch
  or the commit fails, roll back any transaction that SQLite left open.
  The `after` block preserves the original failure and also runs if an
  invalid argument raises.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])
      iex> :ok = SQLiteNIF.exec(db, "CREATE TABLE users (name TEXT UNIQUE)")
      iex> {:ok, insert} = SQLiteNIF.prepare(db, "INSERT INTO users (name) VALUES (?)")
      iex> insert_names = fn rows ->
      ...>   with :ok <- SQLiteNIF.exec(db, "BEGIN IMMEDIATE") do
      ...>     try do
      ...>       with :done <- SQLiteNIF.exec_each(insert, [:text], rows) do
      ...>         SQLiteNIF.exec(db, "COMMIT")
      ...>       end
      ...>     after
      ...>       if SQLiteNIF.get_autocommit(db) == 0 do
      ...>         SQLiteNIF.exec(db, "ROLLBACK")
      ...>       end
      ...>     end
      ...>   end
      ...> end
      iex> :ok = insert_names.([["Alice"], ["Bob"]])
      iex> insert_names.([["Carol"], ["Alice"]])
      {:error, %SQLiteNIF.Error{code: 19, message: "UNIQUE constraint failed: users.name"}}
      iex> SQLiteNIF.get_autocommit(db)
      1
      iex> {:ok, query} = SQLiteNIF.prepare(db, "SELECT name FROM users ORDER BY name")
      iex> SQLiteNIF.fetch_all(query)
      {:ok, [["Alice"], ["Bob"]]}

  For a write with `RETURNING`, read the result and check statement completion.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])
      iex> :ok = SQLiteNIF.exec(db, "CREATE TABLE users (name TEXT)")
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "INSERT INTO users VALUES (?) RETURNING rowid")
      iex> :ok = SQLiteNIF.bind_text(stmt, 1, "Alice")
      iex> SQLiteNIF.step(stmt)
      {:row, [1]}
      iex> SQLiteNIF.step(stmt)
      :done

  """
  @spec exec_each(stmt, [:integer | :float | :text | :blob], [row]) :: :done | error
  def exec_each(stmt, types, rows) do
    if column_count(stmt) != 0 do
      raise ArgumentError,
            "exec_each/3 requires a statement with no result columns. Use step/1 for RETURNING"
    end

    codes = encode_types(types, bind_parameter_count(stmt), <<>>)
    validate_rows(rows, types, 1)

    case dirty_io_exec_each_nif(stmt, codes, rows) do
      :done ->
        :done

      :autocommit ->
        raise ArgumentError,
              "exec_each/3 requires an explicit transaction for nonempty batches. " <>
                "Run BEGIN on the statement's connection first"

      {:error, rc, message} ->
        error(rc, message)
    end
  end

  # One SQLite type code per parameter, in bind order.
  defp encode_types([type | types], remaining, codes) when remaining > 0 do
    code =
      case type do
        :integer -> 1
        :float -> 2
        :text -> 3
        :blob -> 4
        _ -> raise ArgumentError, "parameter #{byte_size(codes) + 1}: unsupported type"
      end

    encode_types(types, remaining - 1, <<codes::binary, code>>)
  end

  defp encode_types([], 0, codes), do: codes

  defp encode_types([], _, codes),
    do: raise(ArgumentError, "parameter #{byte_size(codes) + 1}: missing type")

  defp encode_types([_ | _], 0, codes),
    do: raise(ArgumentError, "parameter #{byte_size(codes) + 1}: extra type")

  defp encode_types(_, _, _), do: raise(ArgumentError, "expected a proper list of types")

  defp validate_rows([row | rows], types, i) do
    validate_row(row, types, i, 1)
    validate_rows(rows, types, i + 1)
  end

  defp validate_rows([], _, _), do: :ok

  defp validate_rows(_, _, i),
    do: raise(ArgumentError, "row #{i}: expected a proper list of rows")

  defp validate_row([value | values], [type | types], i, j) do
    validate_value(value, type, i, j)
    validate_row(values, types, i, j + 1)
  end

  defp validate_row([], [], _, _), do: :ok
  defp validate_row([_ | _], [], i, j), do: invalid_value(i, j, "extra value")
  defp validate_row([], [_ | _], i, j), do: invalid_value(i, j, "missing value")
  defp validate_row(_, _, i, j), do: invalid_value(i, j, "expected a proper list of values")

  # Shifting a signed 64-bit integer right by 63 leaves only its sign.
  defguardp is_int64(value) when is_integer(value) and :erlang.bsr(value, 63) in [0, -1]

  @compile {:inline, validate_value: 4}
  defp validate_value(nil, _, _, _), do: :ok
  defp validate_value(v, :integer, _, _) when is_int64(v), do: :ok
  defp validate_value(v, :float, _, _) when is_float(v), do: :ok
  defp validate_value(v, type, _, _) when type in [:text, :blob] and is_binary(v), do: :ok

  defp validate_value(_, :integer, i, j),
    do: invalid_value(i, j, "expected a signed 64-bit integer or nil")

  defp validate_value(_, :float, i, j), do: invalid_value(i, j, "expected a float or nil")

  defp validate_value(_, type, i, j),
    do: invalid_value(i, j, "expected a binary or nil for #{inspect(type)}")

  defp invalid_value(i, j, reason),
    do: raise(ArgumentError, "row #{i}, parameter #{j}: #{reason}")

  defp dirty_io_exec_each_nif(_stmt, _types, _rows), do: :erlang.nif_error(:undef)

  @doc """
  Returns the number of rows changed by the most recent statement.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])
      iex> :ok = SQLiteNIF.exec(db, "CREATE TABLE users (name TEXT)")
      iex> :ok = SQLiteNIF.exec(db, "INSERT INTO users (name) VALUES ('Alice'), ('Bob')")
      iex> SQLiteNIF.changes(db)
      2

  """
  @spec changes(db) :: integer
  def changes(_db), do: :erlang.nif_error(:undef)

  @doc """
  Returns the total number of rows changed since the database connection was open.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])
      iex> :ok = SQLiteNIF.exec(db, "CREATE TABLE users (name TEXT)")
      iex> :ok = SQLiteNIF.exec(db, "INSERT INTO users (name) VALUES ('Alice'), ('Bob')")
      iex> :ok = SQLiteNIF.exec(db, "INSERT INTO users (name) VALUES ('Charlie')")
      iex> SQLiteNIF.total_changes(db)
      3

  """
  @spec total_changes(db) :: integer
  def total_changes(_db), do: :erlang.nif_error(:undef)

  @doc """
  Resets all bindings on a prepared statement.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT ?")
      iex> :ok = SQLiteNIF.bind_integer(stmt, 1, 42)
      iex> :ok = SQLiteNIF.clear_bindings(stmt)
      iex> SQLiteNIF.step(stmt)
      {:row, [nil]}

  """
  @spec clear_bindings(stmt) :: :ok | error
  def clear_bindings(stmt) do
    status(clear_bindings_nif(stmt), stmt)
  end

  defp clear_bindings_nif(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Enables or disables extension loading.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> :ok = SQLiteNIF.enable_load_extension(db, true)
      iex> SQLiteNIF.enable_load_extension(db, false)
      :ok

  """
  @spec enable_load_extension(db, boolean) :: :ok | error
  def enable_load_extension(db, onoff) do
    status(enable_load_extension_nif(db, onoff), db)
  end

  defp enable_load_extension_nif(_db, _onoff), do: :erlang.nif_error(:undef)

  @doc """
  Returns the SQL text used to create a prepared statement.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "select ?")
      iex> :ok = SQLiteNIF.bind_integer(stmt, 1, 42)
      iex> SQLiteNIF.sql(stmt)
      "select ?"

  """
  @spec sql(stmt) :: String.t()
  def sql(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Returns the SQL text used to create a prepared statement with bound parameters expanded.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "select ?")
      iex> :ok = SQLiteNIF.bind_integer(stmt, 1, 42)
      iex> SQLiteNIF.expanded_sql(stmt)
      "select 42"

  """
  @spec expanded_sql(stmt) :: String.t()
  def expanded_sql(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Tests for auto-commit mode.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])
      iex> SQLiteNIF.get_autocommit(db)
      1

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])
      iex> :ok = SQLiteNIF.exec(db, "begin")
      iex> SQLiteNIF.get_autocommit(db)
      0

  """
  @spec get_autocommit(db) :: integer
  def get_autocommit(_db), do: :erlang.nif_error(:undef)

  @doc """
  Returns the rowid of the most recent successful INSERT.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])
      iex> :ok = SQLiteNIF.exec(db, "CREATE TABLE users (name TEXT)")
      iex> :ok = SQLiteNIF.exec(db, "INSERT INTO users (name) VALUES ('Alice'), ('Bob')")
      iex> SQLiteNIF.last_insert_rowid(db)
      2

  """
  @spec last_insert_rowid(db) :: integer
  def last_insert_rowid(_db), do: :erlang.nif_error(:undef)

  @doc """
  Returns the number of bytes of memory currently outstanding (malloced but not freed).

      iex> SQLiteNIF.memory_used()
      0

      iex> {:ok, _db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> memory_used = SQLiteNIF.memory_used()
      iex> memory_used > 0
      true

  """
  @spec memory_used :: integer
  def memory_used, do: :erlang.nif_error(:undef)

  @doc """
  Returns number of columns in a result set.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT 1, 2, 3")
      iex> SQLiteNIF.column_count(stmt)
      3

  """
  @spec column_count(stmt) :: integer
  def column_count(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Returns the name of a column in a result set.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT 1 AS one, 2 AS two, 3 AS three")
      iex> SQLiteNIF.column_name(stmt, 0)
      "one"

  """
  @spec column_name(stmt, integer) :: String.t()
  def column_name(_stmt, _idx), do: :erlang.nif_error(:undef)

  @doc """
  Returns the names of all columns in a result set.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> {:ok, stmt} = SQLiteNIF.prepare(db, "SELECT 1 AS one, 2 AS two, 3 AS three")
      iex> SQLiteNIF.column_names(stmt)
      ["one", "two", "three"]

  """
  @spec column_names(stmt) :: [String.t() | nil]
  def column_names(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Executes an SQL statement.

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])
      iex> SQLiteNIF.exec(db, "CREATE TABLE users (name TEXT)")
      :ok

      iex> {:ok, db} = SQLiteNIF.open(":memory:", [:readonly])
      iex> SQLiteNIF.exec(db, "CREATE TABLE users (name TEXT)")
      {:error, %SQLiteNIF.Error{code: 8, message: "attempt to write a readonly database"}}

  """
  @spec exec(db, String.t()) :: :ok | error
  def exec(db, sql) do
    status(exec_nif(db, c_str(sql)), db)
  end

  defp exec_nif(_db, _sql), do: :erlang.nif_error(:undef)

  defp status(0, _handle), do: :ok
  defp status(rc, handle), do: error(rc, errmsg(handle))

  defp error(rc, message \\ nil) do
    {:error, %Error{code: rc, message: message || errstr(rc)}}
  end

  @spec errstr(integer) :: String.t()
  defp errstr(_rc), do: :erlang.nif_error(:undef)

  @spec errmsg(db | stmt) :: String.t() | nil
  defp errmsg(_db_or_stmt), do: :erlang.nif_error(:undef)

  @compile inline: [c_str: 1]
  defp c_str(b) when is_binary(b), do: [b, 0]

  defp c_str(v) do
    raise ArgumentError, message: "expected a binary, got: #{inspect(v)}"
  end

  @compile {:autoload, false}
  @on_load {:load_nif, 0}

  @doc false
  def load_nif do
    :code.priv_dir(:sqlite_nif)
    |> :filename.join(~c"sqlite_nif")
    |> :erlang.load_nif(0)
  end
end
