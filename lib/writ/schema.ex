defmodule Writ.Schema do
  @moduledoc """
  Defines a dedicated facts struct for Writ when an application needs one.

  `fields:` declares finite value sets. The declaration supplies both the
  struct's typespec and the domain checked during policy compilation. The
  struct also requires an ISO `Date` in `:as_of`.

  Existing structs and Ecto schemas can also serve as facts. Use
  `Writ.fields!/2` to inspect or declare their policy domain.

      defmodule VotingFacts do
        use Writ.Schema,
          fields: [region: [:north, :south], kind: [:hoa, :association]]
      end
  """

  defmacro __using__(opts) do
    quote do
      @writ_fields Writ.Schema.validate_fields!(Keyword.fetch!(unquote(opts), :fields))
      @enforce_keys Keyword.keys(@writ_fields) ++ [:as_of]
      defstruct @enforce_keys

      def __writ_fields__, do: @writ_fields

      Code.eval_quoted(Writ.Schema.type_ast(@writ_fields), [], __ENV__)
    end
  end

  @doc false
  def type_ast(fields, date_field \\ :as_of) do
    pairs = type_pairs(fields, date_field)

    quote do
      @type t() :: %__MODULE__{unquote_splicing(pairs)}
    end
  end

  @doc false
  def type_pairs(fields, date_field) do
    pairs =
      Enum.map(fields, fn {name, values} ->
        types = Enum.map(values, &value_type/1)
        {name, types |> Enum.uniq() |> union()}
      end)

    if date_field, do: pairs ++ [{date_field, quote(do: Date.t())}], else: pairs
  end

  defp value_type(value) when is_binary(value), do: quote(do: String.t())
  defp value_type(value), do: value

  @doc false
  def union([first | rest]), do: Enum.reduce(rest, first, &{:|, [], [&2, &1]})

  @doc false
  def shape!(schema) do
    if Code.ensure_loaded?(schema) and function_exported?(schema, :__struct__, 0) do
      schema.__struct__()
    else
      raise ArgumentError, "expected a struct module, got #{inspect(schema)}"
    end
  end

  @doc false
  def fields!(schema, shape, selection) do
    reflected = reflected_fields(schema)

    fields =
      case selection do
        :all ->
          reflected

        selection when is_list(selection) ->
          Enum.map(selection, &select_field!(&1, shape, reflected))

        _ ->
          raise ArgumentError, "fields must be a list of field names or {field, values} pairs"
      end

    Enum.each(fields, fn {field, _} -> verify_field!(shape, field) end)
    validate_fields!(fields)
  end

  @doc false
  def date_field!(shape, fields, option) do
    field =
      case option do
        :auto -> if Map.has_key?(shape, :as_of), do: :as_of
        nil -> nil
        field when is_atom(field) -> field
        _ -> raise ArgumentError, "date_field must name a struct field or be nil"
      end

    if field do
      verify_field!(shape, field)

      if Keyword.has_key?(fields, field) do
        raise ArgumentError,
              "the effective date field #{inspect(field)} cannot also be a policy axis"
      end
    end

    field
  end

  defp reflected_fields(schema) do
    cond do
      function_exported?(schema, :__writ_fields__, 0) ->
        schema.__writ_fields__()

      function_exported?(schema, :__schema__, 2) ->
        Enum.flat_map(
          schema.__schema__(:fields) ++ schema.__schema__(:virtual_fields),
          fn field ->
            type = schema.__schema__(:type, field) || schema.__schema__(:virtual_type, field)

            case type do
              {:parameterized, {enum, _}} when enum == Ecto.Enum ->
                [{field, apply(enum, :values, [%{field => type}, field])}]

              :boolean ->
                [{field, [false, true]}]

              _ ->
                []
            end
          end
        )

      true ->
        []
    end
  end

  defp select_field!(field, shape, reflected) when is_atom(field) do
    verify_field!(shape, field)

    case Keyword.fetch(reflected, field) do
      {:ok, values} ->
        {field, values}

      :error ->
        raise ArgumentError, "field #{inspect(field)} needs an explicit finite set of values"
    end
  end

  defp select_field!({field, values}, shape, reflected) when is_atom(field) do
    verify_field!(shape, field)

    if Keyword.has_key?(reflected, field) do
      raise ArgumentError,
            "select #{inspect(field)} by name to use its declared domain; set approved separately"
    end

    {field, values}
  end

  defp select_field!(other, _shape, _reflected),
    do: raise(ArgumentError, "invalid policy field #{inspect(other)}")

  defp verify_field!(shape, field) do
    unless Map.has_key?(shape, field) and field not in [:__struct__, :__meta__] do
      raise ArgumentError, "#{inspect(shape.__struct__)} has no usable field #{inspect(field)}"
    end
  end

  @doc false
  def validate_fields!(fields) do
    unless Keyword.keyword?(fields) and fields != [] and
             length(Keyword.keys(fields)) == length(Enum.uniq(Keyword.keys(fields))) do
      raise ArgumentError,
            "fields must be a nonempty keyword list with unique keys and finite domains"
    end

    for {name, values} <- fields do
      unless name not in [
               :__struct__,
               :__meta__,
               :as_of,
               :rule,
               :from,
               :until,
               :output,
               :evidence
             ] and
               token?(name) and finite_values?(values) do
        raise ArgumentError, "invalid finite domain for #{inspect(name)}"
      end
    end

    fields
  end

  defp finite_values?(values) do
    is_list(values) and values != [] and Enum.all?(values, &field_value?/1) and
      length(values) == length(Enum.uniq_by(values, &value_label/1))
  end

  defp field_value?(nil), do: false
  defp field_value?(value) when is_integer(value), do: true
  defp field_value?(value) when is_atom(value), do: field_value?(Atom.to_string(value))

  defp field_value?(value) when is_binary(value) do
    String.valid?(value) and value not in ["", "*"] and value == String.trim(value) and
      not Regex.match?(~r/\||\R/u, value)
  end

  defp field_value?(_), do: false

  @doc false
  def value_label(value), do: to_string(value)

  @doc false
  def enum?(values) do
    is_list(values) and values != [] and Enum.all?(values, &token?/1) and
      length(values) == length(Enum.uniq(values))
  end

  @doc false
  def token?(value) when is_atom(value) and value not in [nil, true, false],
    do: Atom.to_string(value) =~ ~r/\A[a-z][a-z0-9_]*\z/

  def token?(_value), do: false

  @doc false
  def contexts(fields) do
    Enum.reduce(fields, [%{}], fn {name, values}, partial ->
      for context <- partial, value <- values, do: Map.put(context, name, value)
    end)
  end

  @doc false
  def key(fields, facts),
    do: fields |> Enum.map(fn {axis, _} -> Map.fetch!(facts, axis) end) |> List.to_tuple()

  @doc false
  def date(facts, field) when is_map(facts) and not is_nil(field), do: Map.get(facts, field)
  def date(_facts, _field), do: nil

  @doc false
  def normalize(schema, fields, facts, date) do
    with %{__struct__: ^schema} <- facts,
         %Date{calendar: Calendar.ISO} <- date,
         true <- valid_day?(date),
         true <- Enum.all?(fields, fn {name, values} -> Map.get(facts, name) in values end) do
      {:ok, {facts, Date.to_gregorian_days(date)}}
    else
      _ -> {:error, :invalid_facts}
    end
  end

  defp valid_day?(%Date{year: y, month: m, day: d})
       when is_integer(y) and is_integer(m) and is_integer(d),
       do: Calendar.ISO.valid_date?(y, m, d)

  defp valid_day?(_), do: false
end
