defmodule OneBRC.MeasurementsProcessor.Version14.Worker do
  @moduledoc """
  Worker for version 14.

  Version 13 used a SWAR scan to find the `;` and reused the word it had read
  as an integer key. This version gets the same two things out of a single
  pattern match instead of a scan: one generated clause per name length binds
  the key word and the rest of the name at once.

      <<w::little-48, tail::binary-size(i - 6), ?;, rest::binary>>

  The key is `first 6 bytes <<< 7 ||| length`, 55 bits, still an immediate
  small integer, so the dictionary lookup hashes a word rather than a string.
  Because the key already pins the first six bytes and the length, `tail` is
  all that is left to distinguish two names sharing a key, so it is what gets
  stored and compared - a shorter comparison than the whole name.

  Clauses are generated in ascending length, which is what makes the *first*
  `;` win: a later row's `;` can sit at a larger offset and would otherwise
  match a longer clause first.

  Names longer than the generated range, and the last few bytes of a chunk,
  fall back to a byte at a time scan and key on the name binary.
  """
  import Bitwise

  @compile inline: [
             parse_temp: 3,
             parse_temp: 4,
             process_row: 3
           ]

  # longest name that gets a generated clause
  @max_head_len 32

  def run(parent_pid) do
    :erlang.system_flag(:backtrace_depth, 0)
    send(parent_pid, {:give_work, self()})

    receive do
      {:do_work, chunk} ->
        process_chunk(chunk)
        run(parent_pid)

      :result ->
        send(parent_pid, {:result, :erlang.get()})
    end
  end

  defp process_chunk(bin) do
    process_chunk_lines(bin)
  end

  defp process_chunk_lines(<<?\n, rest::binary>>) do
    process_chunk_lines(rest)
  end

  defp process_chunk_lines(<<>>) do
    :ok
  end

  # ascending length, so the first `;` wins
  for i <- 1..@max_head_len do
    if i <= 6 do
      # the whole name fits in the key word, nothing left over
      defp process_chunk_lines(<<w::little-size(unquote(i * 8)), ?;, rest::binary>>) do
        parse_temp(rest, w <<< 7 ||| unquote(i), <<>>)
      end
    else
      defp process_chunk_lines(
             <<w::little-48, tail::binary-size(unquote(i - 6)), ?;, rest::binary>>
           ) do
        parse_temp(rest, w <<< 7 ||| unquote(i), tail)
      end
    end
  end

  # a name longer than @max_head_len, or the tail end of a chunk. Rare enough
  # (at most the last row of each 1MB chunk) that a byte at a time is fine.
  defp process_chunk_lines(bin) do
    scan_tail(bin, bin, 0)
  end

  defp scan_tail(bin, <<?;, _rest::binary>>, count) do
    <<key::binary-size(^count), _, temp_bin::binary>> = bin
    parse_temp(temp_bin, key, key)
  end

  defp scan_tail(bin, <<_c, rest::binary>>, count) do
    scan_tail(bin, rest, count + 1)
  end

  defp scan_tail(_bin, <<>>, _count) do
    :ok
  end

  # ex: 4.5
  defp parse_temp(<<?-, rest::binary>>, key, ident) do
    parse_temp(rest, key, ident, -1)
  end

  defp parse_temp(rest, key, ident) do
    parse_temp(rest, key, ident, 1)
  end

  defp parse_temp(<<_::4, d1::4, ?., _::4, d2::4, rest::binary>>, key, ident, mult) do
    process_row(key, ident, mult * (d1 * 10 + d2))
    process_chunk_lines(rest)
  end

  # ex: 45.3
  defp parse_temp(<<_::4, d1::4, _::4, d2::4, ?., _::4, d3::4, rest::binary>>, key, ident, mult) do
    process_row(key, ident, mult * (d1 * 100 + d2 * 10 + d3))
    process_chunk_lines(rest)
  end

  # `ident` is the tail under an integer key, or the whole name under a binary
  # one; either way it is what distinguishes two names sharing that key
  defp process_row(key, ident, val) do
    case :erlang.get(key) do
      {^ident, count, sum, min, max} ->
        :erlang.put(key, {ident, count + 1, sum + val, min(min, val), max(max, val)})

      :undefined ->
        # copy, otherwise the stored tail pins the whole 1MB chunk in memory
        :erlang.put(key, {:binary.copy(ident), 1, val, val, val})

      _different_name ->
        collision_row(ident, val)
    end
  end

  # two names sharing their first 6 bytes and their length
  defp collision_row(ident, val) do
    case :erlang.get(ident) do
      {stored, count, sum, min, max} ->
        :erlang.put(ident, {stored, count + 1, sum + val, min(min, val), max(max, val)})

      :undefined ->
        copy = :binary.copy(ident)
        :erlang.put(copy, {copy, 1, val, val, val})
    end
  end

  @doc """
  Rebuilds a station name from its key and stored tail.
  """
  def name_of(key, tail) when is_integer(key) do
    len = key &&& 0x7F
    head = <<key >>> 7::little-48>>
    binary_part(head, 0, min(len, 6)) <> tail
  end

  def name_of(key, _ident) when is_binary(key), do: key
end

defmodule OneBRC.MeasurementsProcessor.Version14 do
  @moduledoc """
  diff from version 13:
  1. the `;` is found by a generated clause per name length instead of a SWAR
     scan, with the key word bound by the same pattern so the bytes are read
     once

  Nothing here assumes anything about the station set.
  """
  import OneBRC.MeasurementsProcessor
  alias OneBRC.MeasurementsProcessor.Version14.Worker

  require Logger

  def process(count) do
    t1 = System.monotonic_time(:millisecond)
    file_path = measurements_file(count)
    worker_count = worker_count()
    parent = self()

    wpids =
      Enum.map(1..worker_count, fn _ ->
        spawn_link(fn ->
          Worker.run(parent)
        end)
      end)

    {:ok, file} = :prim_file.open(file_path, [:raw, :binary, :read])
    :ok = read_and_process(file)
    :prim_file.close(file)

    results =
      wpids
      |> Enum.map(fn wpid ->
        send(wpid, :result)

        receive do
          {:result, result} -> result
        end
      end)

    t2 = System.monotonic_time(:millisecond)

    # merged on the station name, not on the key: a name that collided in one
    # worker may not have collided in another
    result =
      for outer <- results, {key, {ident, count_1, sum_1, min_1, max_1}} <- outer, reduce: %{} do
        acc ->
          name = Worker.name_of(key, ident)

          case acc do
            %{^name => {count_2, sum_2, min_2, max_2}} ->
              Map.put(acc, name, {
                count_1 + count_2,
                sum_1 + sum_2,
                min(min_1, min_2),
                max(max_1, max_2)
              })

            _ ->
              Map.put(acc, name, {count_1, sum_1, min_1, max_1})
          end
      end
      |> Enum.sort_by(fn {name, _} -> name end, :desc)

    t3 = System.monotonic_time(:millisecond)

    result_txt =
      result
      |> Enum.reduce([], fn {name, {count, sum, min, max}}, acc ->
        [
          name,
          ?;,
          Float.to_string(min / 10.0),
          ?;,
          Float.to_string(round_to_single_decimal(sum / count / 10.0)),
          ?;,
          Float.to_string(max / 10.0),
          ?\n | acc
        ]
      end)

    t4 = System.monotonic_time(:millisecond)

    Logger.info("Processing data, stage 1 (processing) took: #{t2 - t1} ms")
    Logger.info("Processing data, stage 2 (aggregating) took: #{t3 - t2} ms")
    Logger.info("Processing data, stage 3 (sorting & txt creation) took: #{t4 - t3} ms")

    result_txt
  end

  # One worker per physical core. Running a worker per scheduler (16 here, 8
  # cores with SMT) is roughly 3x slower: the chunks stop fitting in L3.
  # Measured best at 8 on this machine, against 7 for version 13.
  defp worker_count do
    case System.get_env("WORKER_COUNT") do
      nil -> max(div(System.schedulers_online(), 2), 1)
      n -> String.to_integer(n)
    end
  end

  defp read_and_process(file) do
    chunk_size = 1024 * 1024 * 1

    case :prim_file.read(file, chunk_size) do
      :eof ->
        :ok

      {:ok, data} ->
        data =
          case :prim_file.read_line(file) do
            {:ok, line} -> <<data::binary, line::binary>>
            :eof -> data
          end

        receive do
          {:give_work, worker_pid} ->
            send(worker_pid, {:do_work, data})
        end

        read_and_process(file)
    end
  end

  defp round_to_single_decimal(number) do
    round(number * 10) / 10.0
  end
end
