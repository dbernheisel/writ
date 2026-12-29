defmodule Writ.Beams do
  @moduledoc false

  alias Writ.Cache

  # Reads what the :writ compiler needs from a project's .beam files, without
  # loading the modules.

  def read(ebin) do
    ebin
    |> Path.join("*.beam")
    |> Path.wildcard()
    |> Task.async_stream(&module/1, ordered: true, timeout: :infinity)
    |> Enum.flat_map(fn {:ok, module} -> List.wrap(module) end)
  end

  @doc "What read/1 gives for one module on the code path, or nil."
  def named(module) do
    with path when is_list(path) <- which(module),
         do: module(List.to_string(path)),
         else: (_ -> nil)
  end

  @doc false
  def definitions(%{name: name, path: path}) do
    with {:ok, {^name, [debug_info: {:debug_info_v1, backend, data}]}} <-
           :beam_lib.chunks(to_charlist(path), [:debug_info]),
         {:ok, %{definitions: definitions, file: file}} <-
           backend.debug_info(:elixir_v1, name, data, []) do
      {:ok, Enum.map(definitions, &defaults/1), file}
    else
      _ -> :error
    end
  end

  @doc false
  # A function that only fills in defaults calls the other one as `super`.
  def defaults({function, kind, meta, [{at, params, guards, {:super, call, args}}]} = definition) do
    case call[:super] do
      {_kind, name} -> {function, kind, meta, [{at, params, guards, {name, call, args}}]}
      _ -> definition
    end
  end

  def defaults(definition), do: definition

  @doc "Definitions by function, as `{kind, meta, clauses}`."
  def index(%{} = definitions), do: definitions

  def index(definitions) do
    Map.new(definitions, fn definition ->
      {function, kind, meta, clauses} = defaults(definition)
      {function, {kind, meta, clauses}}
    end)
  end

  @doc """
  Code with `line` in place of each line, and without what differs from one compilation to the
  next.
  """
  def lines({left, meta, right}, line) when is_list(meta),
    do: {lines(left, line), meta(meta, line), lines(right, line)}

  def lines({left, right}, line), do: {lines(left, line), lines(right, line)}

  # A clause of a definition.
  def lines({meta, params, guards, body}, line),
    do: {meta(meta, line), lines(params, line), lines(guards, line), lines(body, line)}

  def lines([first | rest], line), do: [lines(first, line) | lines(rest, line)]
  def lines(other, _line), do: other

  defp meta([{:line, at} | rest], line) when is_integer(at),
    do: [{:line, line.(at)} | meta(rest, line)]

  defp meta([{key, _} | rest], line)
       when key in [:column, :counter, :closing, :do, :end, :end_of_expression],
       do: meta(rest, line)

  defp meta([other | rest], line), do: [other | meta(rest, line)]
  defp meta([], _line), do: []

  @doc "The definitions of a module on the code path, or nil without debug info."
  def loaded(module) do
    with path when is_list(path) <- which(module),
         do: at(module, path),
         else: (_ -> nil)
  end

  def at(module, path) do
    with {:ok, definitions, _file} <- definitions(%{name: module, path: path}),
         do: index(definitions),
         else: (_ -> nil)
  end

  @doc """
  Where a module on the code path is and what identifies its code. Those of Elixir and OTP are
  all the same, and so are those that don't exist.
  """
  def stamp(module) do
    remember({:writ_stamp, module}, fn ->
      path = which(module)

      with true <- is_list(path) and not stdlib?(path),
           {:ok, binary} <- File.read(path) do
        stamp(List.to_string(path), binary)
      else
        _ -> %{path: nil, code: is_list(path), written: nil}
      end
    end)
  end

  # Only what is read of the code. The rest of the file can differ for the same code.
  defp stamp(path, binary) do
    code =
      case :beam_lib.chunks(binary, [~c"Dbgi", ~c"Attr", ~c"ImpT"]) do
        {:ok, {_, chunks}} -> :erlang.md5(for({_, chunk} <- chunks, do: chunk))
        _ -> :erlang.md5(binary)
      end

    # Elixir can infer other types for the same code, from what that calls.
    written =
      case :beam_lib.chunks(binary, [~c"ExCk"]) do
        {:ok, {_, [{_, chunk}]}} -> :erlang.md5(chunk)
        _ -> nil
      end

    %{path: path, code: {Path.dirname(path), code}, written: written}
  end

  @doc """
  What Elixir's type checker reads of a module, from its stamp: a function that identifies it for
  each of the module's functions.
  """
  def types(%{path: nil, code: code}), do: fn _function -> code end

  def types(%{path: path, code: code}) do
    with {:ok, {_, [{_, chunk}]}} <- :beam_lib.chunks(to_charlist(path), [~c"ExCk"]),
         {version, %{exports: exports} = all} <- :erlang.binary_to_term(chunk) do
      exports = Map.new(exports)
      rest = Map.delete(all, :exports)

      fn
        {:*, 0} -> Cache.hash({version, all})
        function -> Cache.hash({version, rest, exports[function]})
      end
    else
      _ -> fn _function -> code end
    end
  end

  defp remember(key, fun) do
    with nil <- Process.get(key) do
      value = fun.()
      Process.put(key, value)
      value
    end
  end

  # Mix puts consolidated protocols first on the code path, except while it compiles. They're read
  # where they were defined, so that it doesn't matter.
  defp which(module) do
    path = :code.which(module)

    if is_list(path) and consolidated?(Path.dirname(path)) do
      file = Path.basename(path)

      Enum.find_value(:code.get_path(), path, fn dir ->
        defined = :filename.join(dir, file)
        if not consolidated?(dir) and File.exists?(defined), do: to_charlist(defined)
      end)
    else
      path
    end
  end

  defp consolidated?(dir), do: Path.basename(dir) == "consolidated"

  @doc "Whether a module belongs to Elixir or OTP."
  def stdlib?(module) when is_atom(module) do
    remember({:writ_stdlib, module}, fn ->
      case which(module) do
        path when is_list(path) -> stdlib?(path)
        # One that isn't there now may be there the next time.
        :non_existing -> false
        _ -> true
      end
    end)
  end

  def stdlib?(path) do
    path = List.to_string(path)

    String.starts_with?(path, List.to_string(:code.root_dir())) or
      String.starts_with?(
        path,
        :elixir |> :code.lib_dir() |> List.to_string() |> Path.dirname()
      )
  end

  # A persisted attribute that holds one value.
  def attribute(chunks, name) do
    case chunks[:attributes][name] do
      [value] -> value
      _ -> nil
    end
  end

  defp module(path) do
    with {:ok, binary} <- File.read(path),
         {:ok, {name, chunks}} <- :beam_lib.chunks(binary, [:imports, :attributes]) do
      behaviours = for {:behaviour, names} <- chunks[:attributes], name <- names, do: name

      path
      |> stamp(binary)
      |> Map.merge(%{
        name: name,
        calls: chunks[:imports],
        outcomes: attribute(chunks, :writ_outcomes) || %{},
        protocol: attribute(chunks, :writ_protocol),
        behaviours: behaviours,
        server?: GenServer in behaviours,
        endpoint?: Phoenix.Endpoint in behaviours
      })
    else
      _ -> nil
    end
  end
end
