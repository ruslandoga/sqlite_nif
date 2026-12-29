# Run the same script on both revisions with MIX_ENV=bench mix run bench/insert_all_validation.exs.
# Time only insert_all/3. Each batch starts with an empty table.
for {types, columns, row} <- [
      {[:integer, :text], "i integer, t text", fn i -> [i, "name-#{i}"] end},
      {[:integer, :float, :text, :blob], "i integer, f real, t text, b blob",
       fn i -> [i, i / 3, "name-#{i}", if(rem(i, 7) != 0, do: <<i::64>>)] end}
    ] do
  {:ok, db} = SQLiteNIF.open(":memory:", [:readwrite])
  :ok = SQLiteNIF.exec(db, "create table t(#{columns}) strict")
  params = Enum.map_join(types, ",", fn _ -> "?" end)
  {:ok, insert} = SQLiteNIF.prepare(db, "insert into t values (#{params})")
  {:ok, query} = SQLiteNIF.prepare(db, "select * from t order by rowid")

  for count <- [3, 4096, 100_000] do
    rows = Enum.map(1..count, row)
    :ok = SQLiteNIF.exec(db, "begin immediate")
    :done = SQLiteNIF.insert_all(insert, types, rows)
    {:ok, ^rows} = SQLiteNIF.fetch_all(query)
    :ok = SQLiteNIF.exec(db, "rollback")

    samples =
      for _ <- 1..56 do
        :ok = SQLiteNIF.exec(db, "begin immediate")
        {ns, :done} = :timer.tc(fn -> SQLiteNIF.insert_all(insert, types, rows) end, :nanosecond)
        :ok = SQLiteNIF.exec(db, "rollback")
        ns
      end

    median = samples |> Enum.drop(5) |> Enum.sort() |> Enum.at(25)
    IO.puts("#{count} rows × #{length(types)} values, median #{median / 1000} µs")
  end

  :ok = SQLiteNIF.finalize(query)
  :ok = SQLiteNIF.finalize(insert)
  :ok = SQLiteNIF.close(db)
end
