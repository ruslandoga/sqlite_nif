resource = fn input ->
  path = Keyword.fetch!(input, :path)
  flags = Keyword.fetch!(input, :flags)
  create = Keyword.fetch!(input, :create)
  insert = Keyword.fetch!(input, :insert)
  types = Keyword.fetch!(input, :types)
  rows = Keyword.fetch!(input, :rows)

  if File.exists?(path), do: File.rm!(path)
  if File.exists?(path <> "-wal"), do: File.rm!(path <> "-wal")
  if File.exists?(path <> "-shm"), do: File.rm!(path <> "-shm")

  {:ok, db} = SQLiteNIF.open(path, flags)
  :ok = SQLiteNIF.exec(db, create)

  {:ok, begin} = SQLiteNIF.prepare(db, "begin immediate", [:persistent])
  {:ok, insert} = SQLiteNIF.prepare(db, insert, [:persistent])
  {:ok, rollback} = SQLiteNIF.prepare(db, "rollback", [:persistent])

  %{
    before_scenario: fn ->
      :done = SQLiteNIF.step(begin)
    end,
    db: db,
    insert: insert,
    types: types,
    rows: rows,
    after_scenario: fn ->
      :done = SQLiteNIF.step(rollback)
      :ok = SQLiteNIF.finalize(begin)
      :ok = SQLiteNIF.finalize(insert)
      :ok = SQLiteNIF.finalize(rollback)
      :ok = SQLiteNIF.close(db)
    end
  }
end

inputs = [
  [
    path: ":memory:",
    flags: [:readwrite, :nomutex],
    create: "create table test(id integer, name text) strict",
    insert: "insert into test(id, name) values(?, ?)",
    types: [:integer, :text],
    rows: [[1, "Alice"], [2, "Bob"], [3, "Charlie"]]
  ],
  [
    path: ":memory:",
    flags: [:readwrite, :nomutex],
    create: "create table test(id integer, name text) strict",
    insert: "insert into test(id, name) values(?, ?)",
    types: [:integer, :text],
    rows: Stream.cycle([[1, "Alice"], [2, "Bob"], [3, "Charlie"]]) |> Enum.take(1000)
  ],
  [
    path: "./bench/exec_each.db",
    flags: [:create, :readwrite, :nomutex],
    create: "create table test(id integer, name text) strict",
    insert: "insert into test(id, name) values(?, ?)",
    types: [:integer, :text],
    rows: Stream.cycle([[1, "Alice"], [2, "Bob"], [3, "Charlie"]]) |> Enum.take(3)
  ],
  [
    path: "./bench/exec_each.db",
    flags: [:create, :readwrite, :nomutex, :wal],
    create: "create table test(id integer, name text) strict",
    insert: "insert into test(id, name) values(?, ?)",
    types: [:integer, :text],
    rows: Stream.cycle([[1, "Alice"], [2, "Bob"], [3, "Charlie"]]) |> Enum.take(1000)
  ]
]

Benchee.run(
  %{
    "exec_each" => fn input ->
      %{insert: insert, types: types, rows: rows} = input
      :done = SQLiteNIF.exec_each(insert, types, rows)
    end
  },
  inputs:
    Map.new(inputs, fn input ->
      name =
        input
        |> Keyword.take([:path, :types, :rows])
        |> Keyword.update!(:rows, &length/1)
        |> Keyword.update!(:types, &length/1)
        |> Enum.map(fn {key, value} -> "#{key}: #{inspect(value)}" end)
        |> Enum.join(", ")

      {name, input}
    end),
  before_scenario: fn input ->
    resource = resource.(input)
    resource.before_scenario.()
    resource
  end,
  after_scenario: fn resource ->
    resource.after_scenario.()
  end
)
