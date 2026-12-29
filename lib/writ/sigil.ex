defmodule Writ.Sigil do
  @moduledoc ~S'''
  Markdown in the module itself, instead of in a file.

      defmodule MyApp.Cart do
        use GenServer
        import Writ.Sigil

        @writs ~WRIT"""
        # Cart

        ## Processes
        ...
        """
        use Writ.Protocol, process: :cart, state: :status
      end

  `@writs` takes it wherever it takes the path of a file: a policy, a protocol, or a table of
  guarantees. A string is always a path, and `~WRIT` is always Markdown. A policy's list can have both:

      @writs ["policy/common.md", ~WRIT"""
      # NORTH
      ...
      """]

  Errors point at the line in the module. Nothing in the Markdown is interpolated or escaped, so
  it means the same as in a file. Use a file when several modules need the same Markdown, such as
  two servers of one protocol, or when someone who doesn't read Elixir has to review it.
  '''

  @doc "Markdown for `@writs`. See the module's documentation."
  defmacro sigil_WRIT({:<<>>, meta, [markdown]}, []) when is_binary(markdown) do
    # The text of a heredoc starts on the line after the sigil.
    line = if meta[:indentation], do: 1, else: 0

    Macro.escape(%Writ.Source{
      file: Path.relative_to_cwd(__CALLER__.file),
      line: (meta[:line] || __CALLER__.line) + line,
      markdown: markdown
    })
  end
end
