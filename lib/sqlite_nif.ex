defmodule SQLiteNIF do
  @moduledoc "SQLite bindings for Elixir"

  @type db :: reference
  @type stmt :: reference
  @type value :: binary | number | nil
  @type row :: [value]

  defmodule Error do
    @moduledoc "SQLite3 error"
    defexception [:code, :message]
    @type t :: %__MODULE__{code: integer, message: String.t()}
  end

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

      iex> _writer = SQLiteNIF.open("test.db", [:readwrite, :create, :wal, :exrescode])
      iex> _reader = SQLiteNIF.open("test.db", [:readonly, :exrescode])
      iex> _memory = SQLiteNIF.open(":memory:", [:readwrite])

  """
  @spec open(Path.t(), [open_flag]) :: db
  def open(path, flags) do
    flags = bor_open_flags(flags, 0)

    case dirty_io_open_nif(c_str(path), flags) do
      db when is_reference(db) -> db
      rc -> raise Error, code: rc, message: errstr(rc)
    end
  end

  defp dirty_io_open_nif(_path, _flags), do: :erlang.nif_error(:undef)

  @doc """
  Closes a connection using [sqlite3_close()](https://www.sqlite.org/c3ref/close.html).

  Call `finalize/1` on every prepared statement before closing the connection.
  An outstanding statement causes `close/1` to raise `SQLiteNIF.Error` with
  code 5 (`SQLITE_BUSY`), even if the statement has finished or been reset.
  The connection and its statements remain usable. Finalize the outstanding
  statements and retry.

  A successful close rolls back any open transaction. Closing the same
  connection again returns `:ok`.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT 1")
      iex> SQLiteNIF.finalize(stmt)
      :ok
      iex> SQLiteNIF.close(db)
      :ok

  If the garbage collector releases the connection first, SQLite defers
  cleanup until the last outstanding statement is finalized.
  """
  @spec close(db) :: :ok
  def close(db) do
    case dirty_io_close_nif(db) do
      :ok = ok -> ok
      rc -> raise Error, code: rc, message: errmsg(db) || errstr(rc)
    end
  end

  defp dirty_io_close_nif(_db), do: :erlang.nif_error(:undef)

  @doc "Same as `prepare/3` but with no flags."
  @spec prepare(db, binary) :: stmt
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
  Prepares a statement using [sqlite3_prepare_v3()](https://www.sqlite.org/c3ref/prepare.html)

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> SQLiteNIF.prepare(db, "SELECT ?", [:persistent])

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> SQLiteNIF.prepare(db, "SEL 42")
      ** (SQLiteNIF.Error) near "SEL": syntax error

  """
  @spec prepare(db, binary, [prepare_flag]) :: stmt
  def prepare(db, sql, flags) do
    flags = bor_prepare_flags(flags, 0)

    case prepare_nif(db, sql, flags) do
      stmt when is_reference(stmt) -> stmt
      rc -> raise Error, code: rc, message: errmsg(db) || errstr(rc)
    end
  end

  defp prepare_nif(_db, _sql, _flags), do: :erlang.nif_error(:undef)

  @doc """
  Returns number of SQL parameters in a prepared statement.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT ?, ?")
      iex> SQLiteNIF.bind_parameter_count(stmt)
      2

  """
  @spec bind_parameter_count(stmt) :: integer
  def bind_parameter_count(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Returns the index of a named parameter in a prepared statement.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT sql FROM sqlite_master WHERE name = :name")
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

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT sql FROM sqlite_master WHERE name = :name")
      iex> SQLiteNIF.bind_parameter_name(stmt, 1)
      ":name"

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT ?")
      iex> SQLiteNIF.bind_parameter_name(stmt, 1)
      nil

  """
  @spec bind_parameter_name(stmt, integer) :: String.t() | nil
  def bind_parameter_name(_stmt, _idx), do: :erlang.nif_error(:undef)

  @doc """
  Binds a text value to a prepared statement.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT ?")
      iex> SQLiteNIF.bind_text(stmt, 1, "Alice")
      :ok

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT 1")
      iex> SQLiteNIF.bind_text(stmt, 1, "Alice")
      ** (SQLiteNIF.Error) column index out of range

  """
  @spec bind_text(stmt, integer, String.t()) :: :ok
  def bind_text(stmt, index, text) do
    case bind_text_nif(stmt, index, text) do
      0 = _SQLITE_OK -> :ok
      rc -> raise Error, code: rc, message: errmsg(stmt) || errstr(rc)
    end
  end

  defp bind_text_nif(_stmt, _index, _text), do: :erlang.nif_error(:undef)

  @doc """
  Binds a blob value to a prepared statement.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT ?")
      iex> SQLiteNIF.bind_blob(stmt, 1, <<0, 0, 0>>)
      :ok

  """
  @spec bind_blob(stmt, integer, binary) :: :ok
  def bind_blob(stmt, index, blob) do
    case bind_blob_nif(stmt, index, blob) do
      0 = _SQLITE_OK -> :ok
      rc -> raise Error, code: rc, message: errmsg(stmt) || errstr(rc)
    end
  end

  defp bind_blob_nif(_stmt, _index, _blob), do: :erlang.nif_error(:undef)

  @doc """
  Binds an integer value to a prepared statement.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT ?")
      iex> SQLiteNIF.bind_integer(stmt, 1, 42)
      :ok

  """
  @spec bind_integer(stmt, integer, integer) :: :ok
  def bind_integer(stmt, index, integer) do
    case bind_integer_nif(stmt, index, integer) do
      0 = _SQLITE_OK -> :ok
      rc -> raise Error, code: rc, message: errmsg(stmt) || errstr(rc)
    end
  end

  defp bind_integer_nif(_stmt, _index, _integer), do: :erlang.nif_error(:undef)

  @doc """
  Binds a float value to a prepared statement.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT ?")
      iex> SQLiteNIF.bind_float(stmt, 1, 3.14)
      :ok

  """
  @spec bind_float(stmt, integer, float) :: :ok
  def bind_float(stmt, index, float) do
    case bind_float_nif(stmt, index, float) do
      0 = _SQLITE_OK -> :ok
      rc -> raise Error, code: rc, message: errmsg(stmt) || errstr(rc)
    end
  end

  defp bind_float_nif(_stmt, _index, _float), do: :erlang.nif_error(:undef)

  @doc """
  Binds a null value to a prepared statement.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT ?")
      iex> SQLiteNIF.bind_null(stmt, 1)
      :ok

  """
  @spec bind_null(stmt, integer) :: :ok
  def bind_null(stmt, index) do
    case bind_null_nif(stmt, index) do
      0 = _SQLITE_OK -> :ok
      rc -> raise Error, code: rc, message: errmsg(stmt) || errstr(rc)
    end
  end

  defp bind_null_nif(_stmt, _index), do: :erlang.nif_error(:undef)

  @doc """
  Resets a prepared statement using [sqlite3_reset()](https://www.sqlite.org/c3ref/reset.html)

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT ?")
      iex> SQLiteNIF.bind_integer(stmt, 1, 42)
      iex> SQLiteNIF.step(stmt)
      iex> :ok = SQLiteNIF.reset(stmt)
      iex> SQLiteNIF.bind_text(stmt, 1, "answer")
      iex> SQLiteNIF.step(stmt)
      {:row, ["answer"]}

  """
  @spec reset(stmt) :: :ok
  def reset(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Releases resources associated with a prepared statement.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT ?")
      iex> SQLiteNIF.finalize(stmt)
      :ok

  """
  @spec finalize(stmt) :: :ok
  def finalize(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Executes a prepared statement once.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT 1")
      iex> {:row, [1]} = SQLiteNIF.step(stmt)
      iex> SQLiteNIF.step(stmt)
      :done

  """
  @spec step(stmt) :: {:row, row} | :done
  def step(stmt) do
    case step_nif(stmt) do
      row when is_list(row) -> {:row, row}
      101 = _SQLITE_DONE -> :done
      rc -> raise Error, code: rc, message: errmsg(stmt) || errstr(rc)
    end
  end

  defp step_nif(_stmt), do: :erlang.nif_error(:undef)

  @doc "Same as `step/1` but runs on a regular scheduler."
  @spec unsafe_step(stmt) :: {:row, row} | :done
  def unsafe_step(stmt) do
    case unsafe_step_nif(stmt) do
      row when is_list(row) -> {:row, row}
      101 = _SQLITE_DONE -> :done
      rc -> raise Error, code: rc, message: errmsg(stmt) || errstr(rc)
    end
  end

  defp unsafe_step_nif(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Executes a prepared statement `count` times.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "select 1")
      iex> SQLiteNIF.step(stmt, 2)
      {:done, [[1]]}

  """
  @spec step(stmt, non_neg_integer) :: {:rows | :done, [row]}
  def step(stmt, count) do
    case dirty_io_step_nif(stmt, count) do
      {tag, rows} -> {tag, :lists.reverse(rows)}
      rc -> raise Error, code: rc, message: errmsg(stmt) || errstr(rc)
    end
  end

  defp dirty_io_step_nif(_stmt, _count), do: :erlang.nif_error(:undef)

  @doc "Same as `step/2` but runs on a regular scheduler."
  @spec unsafe_step(stmt, non_neg_integer) :: {:rows | :done, [row]}
  def unsafe_step(stmt, count) do
    case step_nif(stmt, count) do
      {tag, rows} -> {tag, :lists.reverse(rows)}
      rc -> raise Error, code: rc, message: errmsg(stmt) || errstr(rc)
    end
  end

  defp step_nif(_stmt, _count), do: :erlang.nif_error(:undef)

  @doc """
  Causes any pending operation to stop at its earliest opportunity.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> cte = \"""
      ...> with recursive c(x) as (
      ...>   values(1) union all
      ...>   select x+1 from c where x < 10000000000000
      ...> ) select sum(x) from c
      ...> \"""
      iex> stmt = SQLiteNIF.prepare(db, cte)
      iex> spawn(fn ->
      ...>   :timer.sleep(10)
      ...>   :ok = SQLiteNIF.interrupt(db)
      ...> end)
      iex> SQLiteNIF.step(stmt)
      ** (SQLiteNIF.Error) interrupted

  """
  @spec interrupt(db) :: :ok
  def interrupt(_db), do: :erlang.nif_error(:undef)

  @doc """
  Returns all rows from a prepared statement.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT 1")
      iex> SQLiteNIF.fetch_all(stmt)
      [[1]]

  """
  @spec fetch_all(stmt) :: [row]
  def fetch_all(stmt) do
    case dirty_io_fetch_all_nif(stmt) do
      rows when is_list(rows) -> :lists.reverse(rows)
      rc -> raise Error, code: rc, message: errmsg(stmt) || errstr(rc)
    end
  end

  defp dirty_io_fetch_all_nif(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Bulk-inserts rows into a prepared statement. Must be called inside a transaction.

      iex> db = SQLiteNIF.open(":memory:", [:readwrite])
      iex> SQLiteNIF.exec(db, "CREATE TABLE users (name TEXT)")
      iex> insert = SQLiteNIF.prepare(db, "INSERT INTO users (name) VALUES (?)")
      iex> SQLiteNIF.exec(db, "BEGIN IMMEDIATE")
      iex> try do
      ...>   SQLiteNIF.insert_all(insert, [:text], [["Alice"], [nil], ["Bob"]])
      ...> rescue
      ...>   e ->
      ...>     SQLiteNIF.exec(db, "ROLLBACK")
      ...>     reraise(e, __STACKTRACE__)
      ...> else
      ...>   _ ->
      ...>     SQLiteNIF.exec(db, "COMMIT")
      ...> end

  """
  @spec insert_all(stmt, [:integer | :float | :text | :blob], [row]) :: :done
  def insert_all(stmt, types, rows) do
    case dirty_io_insert_all_nif(stmt, process_types(types), rows) do
      :done = done -> done
      rc -> raise Error, code: rc, message: errmsg(stmt) || errstr(rc)
    end
  end

  defp process_types([type | types]) do
    [process_type(type) | process_types(types)]
  end

  defp process_types([] = done), do: done

  defp process_type(:integer), do: 1
  defp process_type(:float), do: 2
  defp process_type(:text), do: 3
  defp process_type(:blob), do: 4

  defp dirty_io_insert_all_nif(_stmt, _types, _rows), do: :erlang.nif_error(:undef)

  @doc """
  Returns the number of rows changed by the most recent statement.

      iex> db = SQLiteNIF.open(":memory:", [:readwrite])
      iex> SQLiteNIF.exec(db, "CREATE TABLE users (name TEXT)")
      iex> SQLiteNIF.exec(db, "INSERT INTO users (name) VALUES ('Alice'), ('Bob')")
      iex> SQLiteNIF.changes(db)
      2

  """
  @spec changes(db) :: integer
  def changes(_db), do: :erlang.nif_error(:undef)

  @doc """
  Returns the total number of rows changed since the database connection was open.

      iex> db = SQLiteNIF.open(":memory:", [:readwrite])
      iex> SQLiteNIF.exec(db, "CREATE TABLE users (name TEXT)")
      iex> SQLiteNIF.exec(db, "INSERT INTO users (name) VALUES ('Alice'), ('Bob')")
      iex> SQLiteNIF.exec(db, "INSERT INTO users (name) VALUES ('Charlie')")
      iex> SQLiteNIF.total_changes(db)
      3

  """
  @spec total_changes(db) :: integer
  def total_changes(_db), do: :erlang.nif_error(:undef)

  @doc """
  Resets all bindings on a prepared statement.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT ?")
      iex> SQLiteNIF.bind_integer(stmt, 1, 42)
      iex> :ok = SQLiteNIF.clear_bindings(stmt)
      iex> SQLiteNIF.step(stmt)
      {:row, [nil]}

  """
  @spec clear_bindings(stmt) :: :ok
  def clear_bindings(stmt) do
    case clear_bindings_nif(stmt) do
      0 = _SQLITE_OK -> :ok
      rc -> raise Error, code: rc, message: errmsg(stmt) || errstr(rc)
    end
  end

  defp clear_bindings_nif(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Enables or disables extension loading.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> SQLiteNIF.enable_load_extension(db, true)
      iex> SQLiteNIF.enable_load_extension(db, false)
      :ok

  """
  @spec enable_load_extension(db, boolean) :: :ok
  def enable_load_extension(db, onoff) do
    case enable_load_extension_nif(db, onoff) do
      0 = _SQLITE_OK -> :ok
      rc -> raise Error, code: rc, message: errmsg(db) || errstr(rc)
    end
  end

  defp enable_load_extension_nif(_db, _onoff), do: :erlang.nif_error(:undef)

  @doc """
  Returns the SQL text used to create a prepared statement.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "select ?")
      iex> SQLiteNIF.bind_integer(stmt, 1, 42)
      iex> SQLiteNIF.sql(stmt)
      "select ?"

  """
  @spec sql(stmt) :: String.t()
  def sql(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Returns the SQL text used to create a prepared statement with bound parameters expanded.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "select ?")
      iex> SQLiteNIF.bind_integer(stmt, 1, 42)
      iex> SQLiteNIF.expanded_sql(stmt)
      "select 42"

  """
  @spec expanded_sql(stmt) :: String.t()
  def expanded_sql(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Tests for auto-commit mode.

      iex> db = SQLiteNIF.open(":memory:", [:readwrite])
      iex> SQLiteNIF.get_autocommit(db)
      1

      iex> db = SQLiteNIF.open(":memory:", [:readwrite])
      iex> SQLiteNIF.exec(db, "begin")
      iex> SQLiteNIF.get_autocommit(db)
      0

  """
  @spec get_autocommit(db) :: integer
  def get_autocommit(_db), do: :erlang.nif_error(:undef)

  @doc """
  Returns the rowid of the most recent successful INSERT.

      iex> db = SQLiteNIF.open(":memory:", [:readwrite])
      iex> SQLiteNIF.exec(db, "CREATE TABLE users (name TEXT)")
      iex> SQLiteNIF.exec(db, "INSERT INTO users (name) VALUES ('Alice'), ('Bob')")
      iex> SQLiteNIF.last_insert_rowid(db)
      2

  """
  @spec last_insert_rowid(db) :: integer
  def last_insert_rowid(_db), do: :erlang.nif_error(:undef)

  @doc """
  Returns the number of bytes of memory currently outstanding (malloced but not freed).

      iex> SQLiteNIF.memory_used()
      0

      iex> SQLiteNIF.open(":memory:", [:readonly])
      iex> memory_used = SQLiteNIF.memory_used()
      iex> memory_used > 0
      true

  """
  @spec memory_used :: integer
  def memory_used, do: :erlang.nif_error(:undef)

  @doc """
  Returns number of columns in a result set.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT 1, 2, 3")
      iex> SQLiteNIF.column_count(stmt)
      3

  """
  @spec column_count(stmt) :: integer
  def column_count(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Returns the name of a column in a result set.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT 1 AS one, 2 AS two, 3 AS three")
      iex> SQLiteNIF.column_name(stmt, 0)
      "one"

  """
  @spec column_name(stmt, integer) :: String.t()
  def column_name(_stmt, _idx), do: :erlang.nif_error(:undef)

  @doc """
  Returns the names of all columns in a result set.

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> stmt = SQLiteNIF.prepare(db, "SELECT 1 AS one, 2 AS two, 3 AS three")
      iex> SQLiteNIF.column_names(stmt)
      ["one", "two", "three"]

  """
  @spec column_names(stmt) :: [String.t() | nil]
  def column_names(_stmt), do: :erlang.nif_error(:undef)

  @doc """
  Executes an SQL statement.

      iex> db = SQLiteNIF.open(":memory:", [:readwrite])
      iex> SQLiteNIF.exec(db, "CREATE TABLE users (name TEXT)")
      :ok

      iex> db = SQLiteNIF.open(":memory:", [:readonly])
      iex> SQLiteNIF.exec(db, "CREATE TABLE users (name TEXT)")
      ** (SQLiteNIF.Error) attempt to write a readonly database

  """
  @spec exec(db, String.t()) :: :ok
  def exec(db, sql) do
    case exec_nif(db, c_str(sql)) do
      0 = _SQLITE_OK -> :ok
      rc -> raise Error, code: rc, message: errmsg(db) || errstr(rc)
    end
  end

  defp exec_nif(_db, _sql), do: :erlang.nif_error(:undef)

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
