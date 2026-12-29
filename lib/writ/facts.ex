defmodule Writ.Facts do
  @moduledoc """
  Builds a policy's facts from the data an application already has.

  `facts_from/2` declares each fact once: its name, the values it can have,
  and how to work it out. It defines the facts struct, so a policy can use
  the module as its `facts:` with no `fields:` option.

      defmodule ItemFacts do
        use Writ.Facts

        facts_from %{item: item, buyer: buyer, on: day} do
          fact :region, ["NORTH", "SOUTH"], buyer.region
          fact :gift, :boolean, item.gift == true
          band :price_band, item.cents, [:under_100, 10_000, :from_100, 250_000, :from_2500]
          effective_on day
        end
      end

      ItemFacts.new(%{item: item, buyer: buyer, on: day})
      ItemFacts.price_band(%{item: item, buyer: buyer, on: day})

  The module gets `new/1`, which returns the struct, and one function for each
  fact, which returns that fact alone. Every function takes the whole input.

  ## Entries

    * `fact name, values, expression` - `values` is a list of the values the
      fact can have, or `:boolean`.
    * `band name, expression, bands` - sorts an integer into a named band.
      `bands` alternates names and cut points. A cut point is the first
      number of the band after it, so bands can't leave a gap or overlap. The
      first and last bands have no outer limit.
    * `effective_on expression` - the date the policy is read at, kept in
      `:as_of`. Without it, pass a date to the policy's functions.

  Load any rows before calling `new/1`; expressions should only read their
  input. `new/1` doesn't check the values it works out: the policy does, and
  reports one outside its declared values as invalid facts. A band of anything
  but an integer is `nil`, which is always invalid.

  The policy still needs its own `approved:` values. That separate copy is
  what catches a change to the values declared here.
  """

  alias Writ.Schema

  @reserved [:new, :module_info, :behaviour_info]

  defmacro __using__(_opts) do
    quote do
      import Writ.Facts, only: [facts_from: 2]
    end
  end

  @doc "Declares the facts and how to work them out from an input that matches `pattern`."
  defmacro facts_from(pattern, do: block) do
    entries =
      case block do
        {:__block__, _, entries} -> entries
        entry -> [entry]
      end
      |> Enum.map(&entry!(&1, __CALLER__))

    {dates, facts} = Enum.split_with(entries, &match?({:date, _}, &1))

    if length(dates) > 1, do: error!(__CALLER__, [], "effective_on can be given once")

    names = Enum.map(facts, &elem(&1, 1))
    bands = for {:band, name, _, bands} <- facts, do: {name, bands}

    domains =
      Enum.map(facts, fn
        {:band, name, _, _} -> {name, :band}
        {:fact, name, _, values} -> {name, values}
      end)

    values =
      Enum.map(facts, fn
        {:fact, name, expression, _} ->
          {name, expression}

        {:band, name, expression, _} ->
          {name, quote(do: Writ.Facts.band(unquote(expression), @writ_bands[unquote(name)]))}
      end)

    dated = for {:date, expression} <- dates, do: {:as_of, expression}

    accessors =
      for name <- names do
        quote do
          @doc unquote("Returns the `#{name}` fact of `input`.")
          def unquote(name)(input), do: Map.fetch!(new(input), unquote(name))
        end
      end

    quote do
      @writ_bands Writ.Facts.bands!(unquote(bands))
      @writ_fields Writ.Facts.fields!(unquote(domains), @writ_bands)
      @enforce_keys unquote(names ++ Keyword.keys(dated))
      defstruct @enforce_keys

      @doc false
      def __writ_fields__, do: @writ_fields

      Code.eval_quoted(
        Writ.Schema.type_ast(@writ_fields, unquote(if dated != [], do: :as_of)),
        [],
        __ENV__
      )

      @doc "Works out the facts from `input`. The policy checks their values."
      def new(unquote(pattern)), do: %__MODULE__{unquote_splicing(values ++ dated)}

      unquote_splicing(accessors)
    end
  end

  defp entry!({:fact, meta, [name, values, expression]}, env),
    do: {:fact, name!(name, meta, env), expression, values}

  defp entry!({:band, meta, [name, expression, bands]}, env),
    do: {:band, name!(name, meta, env), expression, bands}

  defp entry!({:effective_on, _, [expression]}, _env), do: {:date, expression}

  defp entry!(other, env) do
    meta = with {_, meta, _} when is_list(meta) <- other, do: meta, else: (_ -> [])

    error!(
      env,
      meta,
      "expected fact name, values, expression; band name, expression, bands; " <>
        "or effective_on expression, got: #{Macro.to_string(other)}"
    )
  end

  defp name!(name, meta, env) do
    cond do
      not is_atom(name) -> error!(env, meta, "a fact's name must be an atom")
      name in @reserved -> error!(env, meta, "a fact can't be named #{inspect(name)}")
      true -> name
    end
  end

  defp error!(env, meta, message),
    do: raise(CompileError, file: env.file, line: meta[:line] || env.line, description: message)

  @doc false
  def fields!(domains, bands) do
    domains
    |> Enum.map(fn
      {name, :band} -> {name, band_names(bands[name])}
      {name, :boolean} -> {name, [false, true]}
      {name, values} -> {name, values}
    end)
    |> Schema.validate_fields!()
  end

  # Turns [:low, 10, :mid, 20, :high] into {[{10, :low}, {20, :mid}], :high}.
  @doc false
  def bands!(bands) do
    Enum.map(bands, fn {name, list} ->
      with true <- is_list(list) and length(list) >= 3 and rem(length(list), 2) == 1,
           pairs = list |> Enum.drop(-1) |> Enum.chunk_every(2),
           cuts = Enum.map(pairs, &List.last/1),
           true <- Enum.all?(cuts, &is_integer/1) and cuts == cuts |> Enum.sort() |> Enum.uniq(),
           names = Enum.map(pairs, &hd/1) ++ [List.last(list)],
           true <- Schema.enum?(names) do
        {name, {Enum.map(pairs, fn [band, cut] -> {cut, band} end), List.last(list)}}
      else
        _ ->
          raise ArgumentError,
                "band #{inspect(name)} must alternate distinct names with increasing integers, " <>
                  "such as [:low, 10, :middle, 20, :high]"
      end
    end)
  end

  defp band_names({below, last}), do: Enum.map(below, &elem(&1, 1)) ++ [last]

  @doc false
  def band(number, {below, last}) when is_integer(number) do
    Enum.find_value(below, last, fn {cut, name} -> if number < cut, do: name end)
  end

  def band(_other, _bands), do: nil
end
