defmodule Writ.Source do
  @moduledoc false

  # Where a module's Markdown is: a string is always the path of a file, and Markdown in the
  # code itself is this struct, from `Writ.Sigil`.

  @enforce_keys [:file, :line, :markdown]
  defstruct [:file, :line, :markdown]

  @doc "What `@writs` names, one item or a list, unless the options do."
  def named(opts, key, module) do
    with false <- Keyword.has_key?(opts, key),
         writs when writs != nil <- Module.get_attribute(module, :writs),
         do: Keyword.put(opts, key, writs),
         else: (_ -> opts)
  end

  @doc "The sources of a policy, with paths relative to `root`."
  def many!(named, root) do
    case List.wrap(named) do
      [] ->
        raise ArgumentError, ~s(name the policy's files with @writs ["common.md"] above use Writ)

      sources ->
        for source <- sources do
          with path when is_binary(path) <- valid!(source),
               do: path |> Path.expand(root) |> Path.relative_to(root, force: true)
        end
    end
  end

  @doc "The one source of a protocol or a table, from the options or `@writs`."
  def one!(opts, env, use) do
    case opts |> named(:file, env.module) |> Keyword.get(:file) |> List.wrap() do
      [source] ->
        with path when is_binary(path) <- valid!(source),
             do: path |> Path.expand(Path.dirname(env.file)) |> Path.relative_to_cwd()

      [] ->
        raise ArgumentError, ~s(name the Markdown file with @writs "file.md" above use #{use})

      many ->
        raise ArgumentError, "use #{use} takes one Markdown file, got #{length(many)}"
    end
  end

  defp valid!(%__MODULE__{} = source), do: source

  defp valid!(path) when is_binary(path) and path != "" do
    if path =~ ~r/\A\s*#.*\R/,
      do:
        raise(
          ArgumentError,
          "a string names a file; for Markdown in the code, import Writ.Sigil and write ~WRIT"
        )

    path
  end

  defp valid!(other),
    do:
      raise(
        ArgumentError,
        "expected the path of a Markdown file or ~WRIT, got: #{inspect(other)}"
      )

  @doc "The file that a finding names."
  def name(%__MODULE__{file: file}), do: file
  def name(path), do: path

  @doc "The Markdown, with each line where it is in its file."
  def read(%__MODULE__{line: line, markdown: markdown}),
    do: {:ok, String.duplicate("\n", line - 1) <> markdown}

  def read(path), do: File.read(path)

  def read!(source, root \\ File.cwd!())
  def read!(%__MODULE__{} = source, _root), do: source |> read() |> elem(1)
  def read!(path, root), do: path |> Path.expand(root) |> File.read!()
end
