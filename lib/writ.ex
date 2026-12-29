defmodule Writ do
  @external_resource readme = Path.expand("../README.md", __DIR__)
  @moduledoc readme |> File.read!() |> String.replace_prefix("# Writ\n\n", "")

  alias Writ.{Diagnostic, Emitter, Policy, Result, Schema, Source}

  @typedoc "A name and its Markdown, or `~WRIT` from `Writ.Sigil`."
  @type source() :: {String.t(), String.t()} | struct()
  @type output() :: :boolean | :non_neg_integer | {:enum, [atom(), ...]}
  @type definition() :: {:scalar, output()} | {:collect, {:enum, [atom(), ...]}}
  @type field_value() :: atom() | String.t() | integer()
  @type field_selection() :: :all | [atom() | {atom(), [field_value()]}]
  @type opts() :: [
          approved: [{atom(), [field_value()]}],
          fields: field_selection(),
          date_field: atom() | nil,
          decisions: [{atom(), definition()}],
          scope: atom()
        ]

  @doc """
  Returns selected policy fields and their finite domains for a facts module.

  With no selection, Writ reflects all fields declared by `Writ.Schema` or
  all scalar Ecto enums and booleans. Select named reflected fields with
  atoms and describe other fields with `{field, values}` pairs. Keep an
  independent `:approved` snapshot in the policy configuration.
  """
  @spec fields!(module(), field_selection()) :: [{atom(), [field_value()]}]
  def fields!(schema, selection \\ :all),
    do: Schema.fields!(schema, Schema.shape!(schema), selection)

  @doc """
  Validates named Markdown sources and prepares an in-memory policy.

  Pass the approved enum snapshot and the decision output definitions. The
  default scope axis is `:region`. Source and coverage failures return a
  `Writ.Diagnostic`. Invalid application configuration raises.
  """
  @spec compile(module(), [source()], opts()) :: {:ok, Policy.t()} | {:error, Diagnostic.t()}
  def compile(schema, sources, opts) do
    {:ok, compile!(schema, sources, opts)}
  rescue
    diagnostic in Diagnostic -> {:error, diagnostic}
  end

  @doc "Like `compile/3`, with policy diagnostics raised as exceptions."
  @spec compile!(module(), [source()], opts()) :: Policy.t()
  def compile!(schema, sources, opts) do
    policy = Policy.prepare!(schema, sources, opts)
    Enum.each(Policy.cases(policy), fn _ -> :ok end)
    policy
  end

  @doc """
  Evaluates facts against a prepared policy. Invalid dynamic inputs are
  reported as `:invalid_facts` or `:unknown_decision`.
  """
  @spec decide(Policy.t(), atom(), struct()) ::
          {:ok, Result.t()} | {:error, :invalid_facts | :unknown_decision}
  defdelegate decide(policy, decision, facts), to: Policy

  @doc "Evaluates a prepared policy with an effective date supplied by the caller."
  @spec decide(Policy.t(), atom(), struct(), Date.t()) ::
          {:ok, Result.t()} | {:error, :invalid_facts | :unknown_decision}
  defdelegate decide(policy, decision, facts, effective_date), to: Policy

  @doc """
  Produces ordinary Elixir module source for a validated policy.

  The emitted module uses Writ's compile-time clause checks and the original
  facts struct. Use a fresh module name to inspect or compile the source
  without replacing the active policy module.
  """
  @spec emit_source(Policy.t(), module()) :: String.t()
  def emit_source(%Policy{} = policy, module) when is_atom(module) do
    body = Emitter.ast(policy)

    quote do
      defmodule unquote(module) do
        unquote(body)
      end
    end
    |> Macro.to_string()
    |> Code.format_string!()
    |> IO.iodata_to_binary()
    |> Kernel.<>("\n")
  end

  @doc """
  Compiles a release into the calling module.

  Name the policy's files with `@writs` above `use Writ`, one path or a list, and
  provide `:facts`, `:approved`, and `:decisions`:

      @writs ["policy/common.md", "policy/north.md"]
      use Writ, facts: Sale, approved: [...], decisions: [...]

  File paths are relative to the calling source file and tracked as external
  resources. The `:files` option does the same as `@writs`, and wins over it.
  `Writ.Sigil` puts the Markdown in the module itself.
  The generated module provides `decide/3`, `decide_checked/3`, and
  `revision/0`. When the struct supplies the effective date, it also provides
  `decide/2` and `decide_checked/2`. Set `date_field:` to select a different
  field or `nil` to require a date argument.

  Each decision also gets a function that returns its answer. A decision that
  always has a value gets one with its own name, such as `rate(input)`. One
  that can be `:uncovered` or `:not_applicable` gets `fetch_rate(input)`
  instead, which returns `{:ok, value}` or that status. `explain(:rate, input)`
  returns the full `Writ.Result`. The input is the facts struct, or whatever a
  `Writ.Facts` module builds it from. These functions raise `ArgumentError` on
  facts outside the approved values, so use `decide_checked` for untrusted data.
  """
  defmacro __using__(opts) do
    quote do
      {writ_facts, writ_paths, writ_opts} =
        unquote(opts) |> Writ.Source.named(:files, __MODULE__) |> Writ.release_options!(__DIR__)

      @writ_facts writ_facts
      @writ_paths writ_paths
      @writ_opts writ_opts

      for path <- @writ_paths, is_binary(path) do
        @external_resource Path.expand(path, __DIR__)
      end

      # A direct module-body call tracks the facts module even when only its field types change.
      @writ_shape @writ_facts.__struct__()
      @writ_sources Writ.read_sources!(@writ_paths, __DIR__)
      @writ_policy Writ.Policy.prepare!(@writ_facts, @writ_sources, @writ_opts, @writ_shape)
      Code.eval_quoted(Writ.Emitter.ast(@writ_policy), [], __ENV__)
    end
  end

  @doc false
  def release_options!(opts, root) do
    {facts, opts} = Keyword.pop!(opts, :facts)
    {files, opts} = Keyword.pop(opts, :files)
    {facts, Source.many!(files, root), opts}
  end

  @doc false
  def read_sources!(sources, root) do
    for source <- sources,
        do: if(is_binary(source), do: {source, Source.read!(source, root)}, else: source)
  end
end
