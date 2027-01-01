defmodule SQLiteNIF.OutOfMemoryError do
  @moduledoc """
  Raised when SQLite cannot allocate memory for a result column name.

  Both `SQLiteNIF.column_name/2` and `SQLiteNIF.column_names/1` raise this
  exception. If any name is unavailable, `SQLiteNIF.column_names/1` raises
  without returning a partial list.
  """

  defexception message: "could not allocate memory for column name"
end
