defmodule Writ.Policy do
  @moduledoc "An immutable policy prepared from Markdown and a finite facts schema."

  alias Writ.{Contract, Diagnostic, Markdown, Result, Schema, Source}

  @enforce_keys [:schema, :date_field, :contract, :rows, :cuts, :revision]
  defstruct @enforce_keys

  @opaque t() :: %__MODULE__{
            schema: module(),
            date_field: atom() | nil,
            contract: map(),
            rows: map(),
            cuts: [integer()],
            revision: String.t()
          }

  @doc false
  def prepare!(schema, sources, opts), do: prepare!(schema, sources, opts, Schema.shape!(schema))

  @doc false
  def prepare!(schema, sources, opts, shape) do
    {selection, opts} = Keyword.pop(opts, :fields, :all)
    {date_option, opts} = Keyword.pop(opts, :date_field, :auto)
    fields = Schema.fields!(schema, shape, selection)
    date_field = Schema.date_field!(shape, fields, date_option)
    contract = Contract.new!(fields, opts)
    sources = sources!(sources)

    rows =
      Enum.flat_map(sources, fn source ->
        {name, markdown} = text(source)
        Markdown.parse!(name, markdown, contract)
      end)

    unique_ids!(rows)

    cuts =
      rows
      |> Enum.flat_map(&[&1.from, &1.until])
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.sort()

    indexed = Enum.group_by(rows, &{&1.decision, &1.scope})

    revision_contract =
      if date_field == :as_of, do: contract, else: Map.put(contract, :date_field, date_field)

    revision =
      {1, revision_contract, Enum.map(sources, &content/1)}
      |> :erlang.term_to_binary([:deterministic])
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    %__MODULE__{
      schema: schema,
      date_field: date_field,
      contract: contract,
      rows: indexed,
      cuts: cuts,
      revision: "writ-v1:" <> revision
    }
  end

  @doc false
  def cases(policy) do
    fields = policy.contract.fields
    contexts = Schema.contexts(fields)
    bands = Enum.with_index([representative(policy.cuts) | policy.cuts])

    Stream.flat_map(policy.contract.decisions, fn {decision, {mode, _}} ->
      Stream.flat_map(contexts, fn fields_map ->
        Stream.map(bands, fn {day, band} ->
          result = resolve!(policy, decision, mode, fields_map, day)
          {key(decision, Schema.key(fields, fields_map), band), result}
        end)
      end)
    end)
  end

  @doc false
  def key(decision, fields, band), do: {decision, fields, band}

  @doc false
  def decide(%__MODULE__{} = policy, decision, facts),
    do: decide(policy, decision, facts, Schema.date(facts, policy.date_field))

  @doc false
  def decide(%__MODULE__{} = policy, decision, facts, date) do
    with {:ok, {mode, _}} <- fetch_decision(policy.contract.decisions, decision),
         {:ok, {facts, day}} <-
           Schema.normalize(policy.schema, policy.contract.fields, facts, date) do
      {:ok, resolve!(policy, decision, mode, facts, day)}
    end
  end

  defp fetch_decision(decisions, decision) when is_atom(decision) do
    case Keyword.fetch(decisions, decision) do
      {:ok, definition} -> {:ok, definition}
      :error -> {:error, :unknown_decision}
    end
  end

  defp fetch_decision(_decisions, _decision), do: {:error, :unknown_decision}

  defp sources!(sources) do
    unless is_list(sources) and sources != [] and Enum.all?(sources, &source?/1) do
      raise ArgumentError,
            "sources must be a nonempty list of {source name, UTF-8 Markdown} pairs"
    end

    # One module can have several in its code.
    if Enum.uniq_by(
         sources,
         &with(%Source{} <- &1, do: {&1.file, &1.line}, else: ({name, _} -> name))
       ) !=
         sources do
      Diagnostic.fail!(:duplicate_source, "policy source names must be unique")
    end

    Enum.sort_by(sources, &(&1 |> content() |> elem(0)))
  end

  defp source?(%Source{} = source), do: source |> content() |> source?()

  defp source?({name, markdown}) when is_binary(name) and is_binary(markdown),
    do: name != "" and String.valid?(name) and String.valid?(markdown)

  defp source?(_), do: false

  # What a revision stands for. It doesn't change when only the code around the Markdown does.
  defp content(%Source{file: file, markdown: markdown}), do: {file, markdown}
  defp content(source), do: source

  defp text(%Source{} = source), do: {source.file, Source.read!(source)}
  defp text(source), do: source

  defp unique_ids!(rows) do
    Enum.reduce(rows, %{}, fn %{evidence: evidence}, seen ->
      case Map.fetch(seen, evidence.rule) do
        {:ok, first} ->
          Diagnostic.fail!(
            :duplicate_rule,
            "duplicate rule #{evidence.rule} already defined at #{first.source}:#{first.line}",
            evidence.source,
            evidence.line
          )

        :error ->
          Map.put(seen, evidence.rule, evidence)
      end
    end)
  end

  defp representative([]), do: Date.to_gregorian_days(~D[2000-01-01])
  defp representative([first | _]), do: first - 1

  defp resolve!(policy, decision, mode, facts, day) do
    scope = Map.fetch!(facts, policy.contract.scope)
    regional = hits(policy.rows, decision, scope, facts, day)
    common = hits(policy.rows, decision, :common, facts, day)

    context = {decision, policy.contract.fields, facts, day}

    {{status, value}, supporting} =
      case mode do
        :scalar ->
          regional_output = combine!(regional, :scalar, context)
          common_output = combine!(common, :scalar, context)

          cond do
            regional_output != nil -> {regional_output, regional}
            common_output != nil -> {common_output, common}
            true -> missing!(context)
          end

        :collect ->
          supporting = regional ++ common
          {combine!(supporting, :collect, context) || missing!(context), supporting}
      end

    evidence = supporting |> Enum.map(& &1.evidence) |> Enum.sort_by(& &1.rule)

    %Result{
      decision: decision,
      status: status,
      value: value,
      evidence: evidence,
      revision: policy.revision
    }
  end

  defp hits(rows, decision, scope, facts, day) do
    rows
    |> Map.get({decision, scope}, [])
    |> Enum.filter(fn row ->
      (is_nil(row.from) or day >= row.from) and
        (is_nil(row.until) or day < row.until) and
        Enum.all?(row.predicates, fn {axis, value} ->
          value == :* or Map.fetch!(facts, axis) == value
        end)
    end)
  end

  defp combine!([], _mode, _context), do: nil

  defp combine!(rows, mode, context) do
    case {mode, Enum.uniq_by(rows, & &1.output) |> Enum.map(& &1.output)} do
      {_, [{:status, status}]} ->
        {status, nil}

      {:scalar, [{:value, value}]} ->
        {:decided, value}

      {:collect, outputs} ->
        if Enum.all?(outputs, &match?({:value, _}, &1)) do
          {:decided, outputs |> Enum.map(&elem(&1, 1)) |> Enum.sort()}
        else
          conflict!(rows, context)
        end

      _ ->
        conflict!(rows, context)
    end
  end

  defp missing!(context) do
    Diagnostic.fail!(
      :coverage_gap,
      "missing policy coverage for #{describe(context)}; add a rule or an explicit uncovered outcome"
    )
  end

  defp conflict!(rows, context) do
    evidence =
      Enum.map_join(Enum.sort_by(rows, & &1.evidence.rule), ", ", fn row ->
        {_, output} = row.output
        "#{row.evidence.rule}=#{inspect(output)} (#{row.evidence.source}:#{row.evidence.line})"
      end)

    Diagnostic.fail!(
      :conflicting_rules,
      "conflicting rules for #{describe(context)}: #{evidence}"
    )
  end

  defp describe({decision, fields, facts, day}) do
    inputs = Enum.map_join(fields, ", ", fn {name, _} -> "#{name}=#{Map.fetch!(facts, name)}" end)
    "#{decision} (#{inputs}, as_of=#{Date.from_gregorian_days(day)})"
  end
end
