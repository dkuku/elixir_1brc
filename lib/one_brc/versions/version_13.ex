defmodule OneBRC.MeasurementsProcessor.Version13.Worker do
  @moduledoc """
  Worker for version 13.

  Two ideas, neither of which assumes anything about the station set.

  1. SWAR scan for the `;`. Seven bytes are read as one integer and tested for
     a `;` with the classic zero-byte trick. Seven and not eight, because eight
     would push the `0x80..` mask past the 60-bit small integer limit and
     allocate a bignum per comparison.

  2. An integer key instead of an atom one. Hashing the station name once per
     row is the single biggest cost in the loop, and it is paid whether the
     name becomes an atom (`String.to_atom/1` hashes into the atom table) or is
     used as a binary map/dictionary key (hashes into the table). So we never
     hash it: the first word the SWAR scan already read is reused as the key,
     as `first 6 bytes <<< 7 ||| length` - 55 bits, still an immediate small
     integer, so the dictionary lookup hashes a word instead of a string.

  Two names sharing their first six bytes *and* their length collide. The name
  is stored alongside the stats and compared on every hit, so a collision is
  detected and falls back to keying on the name binary itself.
  """
  import Bitwise

  @compile inline: [
             parse_temp: 3,
             parse_temp: 4,
             process_row: 3,
             swar_offset: 1,
             name_mask: 1
           ]

  # 7 bytes of ';' / 0x01 / 0x80, all still small integers
  @semis 0x3B3B3B3B3B3B3B
  @ones 0x01010101010101
  @highs 0x80808080808080

  # names up to this length get an integer key; longer ones key on the binary
  @max_int_key_len 128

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

  # first word is special cased so the scan loop does not have to keep asking
  # whether it is on its first iteration
  defp process_chunk_lines(<<word::little-56, rest::binary>> = bin) do
    x = bxor(word, @semis)
    mask = x - @ones &&& bnot(x) &&& @highs

    if mask == 0 do
      scan_weather_station(bin, rest, 7, word)
    else
      finish_weather_station(bin, swar_offset(mask), word)
    end
  end

  # fewer than 7 bytes left in the chunk
  defp process_chunk_lines(bin) do
    scan_tail(bin, bin, 0)
  end

  defp scan_weather_station(bin, <<word::little-56, rest::binary>>, count, first_word) do
    x = bxor(word, @semis)
    mask = x - @ones &&& bnot(x) &&& @highs

    if mask == 0 do
      scan_weather_station(bin, rest, count + 7, first_word)
    else
      finish_weather_station(bin, count + swar_offset(mask), first_word)
    end
  end

  defp scan_weather_station(bin, tail, count, _first_word) do
    scan_tail(bin, tail, count)
  end

  defp finish_weather_station(bin, len, first_word) when len < @max_int_key_len do
    <<key::binary-size(^len), _, temp_bin::binary>> = bin
    int_key = (first_word &&& name_mask(len)) <<< 7 ||| len
    parse_temp(temp_bin, int_key, key)
  end

  # absurdly long name: key on the binary itself
  defp finish_weather_station(bin, len, _first_word) do
    <<key::binary-size(^len), _, temp_bin::binary>> = bin
    parse_temp(temp_bin, key, key)
  end

  # tail of a chunk, byte at a time, keyed on the binary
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

  # offset of the lowest flagged byte in the SWAR mask
  defp swar_offset(mask) do
    cond do
      (mask &&& 0x80) != 0 -> 0
      (mask &&& 0x8000) != 0 -> 1
      (mask &&& 0x800000) != 0 -> 2
      (mask &&& 0x80000000) != 0 -> 3
      (mask &&& 0x8000000000) != 0 -> 4
      (mask &&& 0x800000000000) != 0 -> 5
      true -> 6
    end
  end

  # keep only the first min(len, 6) bytes of the first word
  for i <- 0..6 do
    defp name_mask(unquote(i)), do: unquote((1 <<< (i * 8)) - 1)
  end

  defp name_mask(_len), do: 0xFFFFFFFFFFFF

  # ex: 4.5
  defp parse_temp(<<?-, rest::binary>>, int_key, key) do
    parse_temp(rest, int_key, key, -1)
  end

  defp parse_temp(rest, int_key, key) do
    parse_temp(rest, int_key, key, 1)
  end

  defp parse_temp(<<_::4, d1::4, ?., _::4, d2::4, rest::binary>>, int_key, key, mult) do
    process_row(int_key, key, mult * (d1 * 10 + d2))
    process_chunk_lines(rest)
  end

  # ex: 45.3
  defp parse_temp(<<_::4, d1::4, _::4, d2::4, ?., _::4, d3::4, rest::binary>>, int_key, key, mult) do
    process_row(int_key, key, mult * (d1 * 100 + d2 * 10 + d3))
    process_chunk_lines(rest)
  end

  defp process_row(int_key, key, val) do
    case :erlang.get(int_key) do
      {^key, count, sum, min, max} ->
        :erlang.put(int_key, {key, count + 1, sum + val, min(min, val), max(max, val)})

      :undefined ->
        # copy, otherwise the stored name pins the whole 1MB chunk in memory
        :erlang.put(int_key, {:binary.copy(key), 1, val, val, val})

      _different_name ->
        collision_row(key, val)
    end
  end

  # two names sharing their first 6 bytes and their length: key on the binary
  defp collision_row(key, val) do
    case :erlang.get(key) do
      {name, count, sum, min, max} ->
        :erlang.put(key, {name, count + 1, sum + val, min(min, val), max(max, val)})

      :undefined ->
        copy = :binary.copy(key)
        :erlang.put(copy, {copy, 1, val, val, val})
    end
  end
end

defmodule OneBRC.MeasurementsProcessor.Version13 do
  @moduledoc """
  diff from version 7 (the fastest of the earlier versions):
  1. SWAR scan for the `;` instead of a byte at a time
  2. integer key derived from the bytes the scan already read, so the station
     name is never hashed on the hot path
  3. no intermediate list of lines per chunk

  Both parsing changes are independent of the station set.
  """
  import OneBRC.MeasurementsProcessor
  alias OneBRC.MeasurementsProcessor.Version13.Worker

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

    # merged on the station name, not on the integer key: a name that collided
    # in one worker may not have collided in another
    result =
      for outer <- results, {_key, {name, count_1, sum_1, min_1, max_1}} <- outer, reduce: %{} do
        %{^name => {count_2, sum_2, min_2, max_2}} = acc ->
          Map.put(acc, name, {
            count_1 + count_2,
            sum_1 + sum_2,
            min(min_1, min_2),
            max(max_1, max_2)
          })

        acc ->
          Map.put(acc, name, {count_1, sum_1, min_1, max_1})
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

  # One worker per physical core, minus one for the reader process. Running a
  # worker per scheduler (16 here, 8 cores with SMT) is roughly 3x slower: the
  # chunks stop fitting in L3 and the reader has to fight a worker for a core.
  defp worker_count do
    case System.get_env("WORKER_COUNT") do
      nil -> max(div(System.schedulers_online(), 2) - 1, 1)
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
