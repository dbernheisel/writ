if Code.ensure_loaded?(StreamData) do
  defmodule Writ.Guarantees.Sample do
    @moduledoc false

    @doc "Runs the guarantee on random values. Returns :ok or {:error, message}."
    def sample(row, module, runs) do
      data =
        row.domains
        |> Enum.map(fn {name, domain} -> StreamData.map(generator(domain), &{name, &1}) end)
        |> StreamData.fixed_list()

      seed = ExUnit.configuration()[:seed] || 0
      options = [initial_seed: {seed, 0, 0}, max_runs: runs, max_shrinking_steps: 1_000]

      check = fn values ->
        with :ok <- Writ.Guarantees.Check.one(row, module, values), do: {:ok, nil}
      end

      case StreamData.check_all(data, options, check) do
        {:ok, _} -> :ok
        {:error, %{shrunk_failure: why}} -> {:error, why}
      end
    end

    defp generator({:values, values}), do: StreamData.member_of(values)
    defp generator({:generator, data}), do: data
    defp generator(:string), do: StreamData.string(:printable)
    defp generator({:list, domain, nil}), do: StreamData.list_of(generator(domain))

    defp generator({:list, domain, longest}),
      do: StreamData.list_of(generator(domain), max_length: longest)

    # Mostly small numbers, the limits themselves, and now and then a large one.
    defp generator({:integer, low, high}) do
      # A failure shrinks to the earlier ones.
      edges = [0, 1, -1, low, high, low && low + 1, high && high - 1]
      edges = Enum.filter(edges, &(&1 != nil and inside?(&1, low, high)))

      StreamData.frequency([
        {6, numbers(low, high)},
        {2, StreamData.member_of(Enum.uniq(edges))},
        {1, StreamData.scale(numbers(low, high), &(&1 * 10_000))}
      ])
    end

    defp numbers(nil, nil), do: StreamData.integer()

    defp numbers(low, high) when low != nil and high != nil, do: StreamData.integer(low..high)
    defp numbers(low, nil), do: StreamData.map(StreamData.non_negative_integer(), &(low + &1))
    defp numbers(nil, high), do: StreamData.map(StreamData.non_negative_integer(), &(high - &1))

    defp inside?(value, low, high),
      do: (low == nil or value >= low) and (high == nil or value <= high)
  end
end
