defmodule Mix.Tasks.Compile.Writ do
  @shortdoc "Checks policy callers and protocol servers"
  @moduledoc """
  Checks compiled code against its Writ policies and protocols:

    * each `case` on a policy's answer handles every outcome that the policy
      can return
    * no run of a protocol that a module names can deadlock, or fail in
      another way that `Writ.Protocol.check/2` finds
    * each GenServer with `use Writ.Protocol` covers every transition of the
      process it implements
    * each message that the project sends to such a server has a shape that its
      protocol declares

  Add it after the other compilers in `mix.exs`:

      def project do
        [
          compilers: Mix.compilers() ++ [:writ],
          ...
        ]
      end

  Then a `case` that forgets an outcome is a compilation error:

      lib/checkout.ex:42: Policy.treatment/1 can return :holiday_exempt, but this case doesn't handle it

  It runs on every compilation, and checks a function again when something that
  its result depends on has changed: the function itself, one that it calls, a
  policy, or a protocol. Code that only moved to another line isn't checked again. A caller is therefore checked again when only the
  policy changed, although Elixir doesn't recompile the caller then. The other
  results come from the last time. `mix compile --force` checks everything.

  In a project without a policy or a protocol there is nothing to compare the code with. The
  compiler then says so, and lists the GenServers that could have a protocol.

  ## Callers

  It follows the answer functions of a policy, such as `rate/1` and
  `fetch_rate/1`, into a `case` that matches on the call or on a variable that
  holds its result. A case it can't work out, for example because of a guard
  that calls a function on the result, gets a warning.

  It doesn't follow a result that is passed to another function, stored, or
  matched in a `with`. It doesn't check `decide` or `explain`, nor a policy
  function that the policy module replaced with its own.

  The project's modules need debug information, which Mix includes by default.

  ## Servers

  A GenServer that lacks a transition of its protocol fails too:

      lib/checkout.md:47: MyApp.Cart has no clause for declined while paying

  The protocol itself is explored too, and an error lists the steps that lead
  to it:

      lib/checkout.md:44: deadlock: cart waits for bank to answer charge, and bank waits for cart to answer total, so none of them can continue

  The protocol file is read on every compilation. It's explored again, and its
  servers are compared again, when it or a policy it names has changed. See `Writ.Protocol` for how a
  module names its protocol, and `Writ.Protocol.check_module/4` for what is
  compared.

  ## Messages to servers

  Every `GenServer.call/3`, `GenServer.cast/2`, and `send/2` in the project is
  compared with the protocol of the server that gets it:

      lib/page.ex:12: Page.run/1 calls MyApp.Cart {:checkout}, but lib/checkout.md has no such call to cart

  A message is followed back through the functions that pass it on, so the
  error is where the message is made. A `case` on a server's reply has to handle each reply
  that the protocol lists, also when a client function such as
  `Cart.checkout/1` makes the call.

  The receiver is known when the code names the module, when the pid comes from
  the module's `start_link`, when the call is in the server's own module, or when only one of the
  project's servers takes such a message.

  A broadcast through `Phoenix.PubSub`, `Registry`, or `:pg` is compared with the protocols that
  have its topic, also through a Phoenix endpoint, and each server has to join its topics. See [Topics](protocols.md#topics).

  ## Servers of dependencies

  A dependency's server can have a protocol as well. Name it in `mix.exs`, with the options of
  `use Writ.Protocol`. The file is relative to `mix.exs`:

      writ: [protocols: [{Ticker, file: "protocols/ticker.md", process: :ticker}]]

  Your calls and casts to that server are then compared with the protocol. So is the dependency's
  compiled code, again each time it changes: when an upgrade sends or takes
  another message, compilation fails instead of your server. It isn't reported when Writ can't
  tell whether a clause of the dependency always takes a message. With `strict: false`, a message that it
  newly sends, or that can't be found any more, is a warning.

  A dependency that has `use Writ.Protocol` itself needs nothing in `mix.exs`, as long as its
  package includes the protocol file. Your calls are compared with that, and its own
  code isn't checked again.

  ## Configuration

  A clause that matches anything handles every outcome, including one that is
  added to the policy later. To get a warning for each such clause, with the
  outcomes that only it handles, add this to the project in `mix.exs`:

      writ: [catch_all: :warn]

  A `GenServer` call or cast passes when Writ can't tell which server gets it or what it
  sends, or when the server has no protocol. To make each of those an error:

      writ: [calls: :all]

  `:inbox_limit` and `:max_states` are the options of `Writ.Protocol.check/2`,
  for every protocol in the project.
  """

  use Mix.Task.Compiler

  alias Mix.Task.Compiler.Diagnostic
  alias Writ.Protocol.Servers
  alias Writ.Source

  @nothing %{
    calls: %{},
    callers: Writ.Cache.nothing(),
    servers: {%{}, Writ.Cache.nothing()},
    unchecked: nil
  }

  @impl true
  def manifests, do: [manifest()]

  @impl true
  def clean, do: File.rm(manifest())

  @impl true
  def run(args) do
    options =
      Mix.Project.config()
      |> Keyword.get(:writ, [])
      |> Keyword.validate!(
        catch_all: :allow,
        calls: :declared,
        protocols: [],
        inbox_limit: 3,
        max_states: 200_000
      )

    unless options[:catch_all] in [:allow, :warn],
      do: Mix.raise("expected writ: [catch_all: :allow | :warn] in mix.exs")

    unless options[:calls] in [:declared, :all],
      do: Mix.raise("expected writ: [calls: :declared | :all] in mix.exs")

    protocols = Enum.map(options[:protocols], &named/1)
    options = Keyword.put(options, :protocols, protocols)
    reader = Writ.Cache.reader()
    before = if "--force" in args, do: @nothing, else: known(reader)
    ebin = Mix.Project.compile_path()
    # `mix compile` does this before it runs a compiler, but `mix compile.writ` alone doesn't.
    Code.prepend_path(ebin)

    # What is read of other modules is remembered by the process that reads it. This one can
    # outlive a compilation, as in Phoenix's code reloader.
    {findings, now} =
      Task.await(Task.async(fn -> check(ebin, before, reader, options) end), :infinity)

    if now != before,
      do: File.write!(manifest(), :erlang.term_to_binary({reader, now}, [:compressed]))

    # Said again only when it changes, since it isn't a problem to fix.
    if now.unchecked && now.unchecked != before.unchecked,
      do: Mix.shell().info(unchecked(now.unchecked))

    diagnostics = Enum.map(findings, &diagnostic/1)

    # What only a test can check isn't a problem to fix.
    problems = Enum.reject(diagnostics, &(&1.severity == :information))
    Enum.each(problems, &print/1)
    strict? = "--warnings-as-errors" in args

    cond do
      diagnostics == [] ->
        {:noop, []}

      (strict? and problems != []) or Enum.any?(diagnostics, &(&1.severity == :error)) ->
        {:error, diagnostics}

      true ->
        {:ok, diagnostics}
    end
  end

  defp check(ebin, before, reader, options) do
    modules = Writ.Beams.read(ebin)
    {protocols, options} = Keyword.pop!(options, :protocols)
    {named, missing} = named(protocols, modules)
    calls = Writ.Callers.calls(modules ++ named, before.calls)

    {shipped, broken} =
      calls |> shipped(modules ++ named) |> Enum.split_with(&is_nil(&1[:broken]))

    calls =
      if shipped == [],
        do: calls,
        else: Writ.Callers.calls(modules ++ named ++ shipped, before.calls)

    options =
      Keyword.merge(options, dependencies: named ++ shipped, endpoints: endpoints(modules))

    limits = Keyword.take(options, [:inbox_limit, :max_states])
    {servers, compared} = Servers.check(modules ++ named, before.servers, calls, reader, limits)
    {callers, read} = Writ.Callers.check(modules, before.callers, calls, reader, options)

    # Without a rule to compare with, no findings doesn't mean that anything is right.
    rules? =
      options[:calls] == :all or protocols != [] or shipped != [] or broken != [] or
        Enum.any?(modules, & &1.protocol) or Writ.Callers.policies(modules) != %{}

    unchecked = if not rules?, do: for(%{name: name, server?: true} <- modules, do: name)

    {missing ++ Enum.map(broken, & &1.broken) ++ callers ++ Enum.map(servers, &located/1),
     %{calls: calls, callers: read, servers: compared, unchecked: unchecked}}
  end

  @listed 10

  defp unchecked(servers) do
    {listed, rest} = Enum.split(servers, @listed)
    more = if rest != [], do: ["\n  and #{length(rest)} more"], else: []
    names = for name <- listed, do: "\n  #{inspect(name)}"

    [
      "Writ: no policies and no protocols, so nothing was checked.",
      if(servers == [], do: [], else: [" These GenServers have no protocol:", names, more])
    ]
  end

  # The PubSub of each Phoenix endpoint, from its configuration.
  defp endpoints(modules) do
    app = Mix.Project.config()[:app]

    for %{name: name, endpoint?: true} <- modules,
        config = Application.get_env(app, name, []),
        Keyword.keyword?(config),
        pubsub = config[:pubsub_server],
        into: %{},
        do: {name, pubsub}
  end

  ## The servers of dependencies

  defp named({module, opts}) when is_atom(module) and is_list(opts) do
    opts = Keyword.validate!(opts, [:file, :process, :state, :init, strict: true])
    {file, opts} = Keyword.pop(opts, :file)
    {process, opts} = Keyword.pop(opts, :process)

    unless is_binary(file) and is_atom(process) and process != nil,
      do:
        Mix.raise(
          "writ: [protocols: ...] in mix.exs needs :file and :process for #{inspect(module)}"
        )

    {module, {file, process, opts, "mix.exs", 1}}
  end

  defp named(other) do
    Mix.raise(
      "expected writ: [protocols: [{Module, file: \"...\", process: :name}]] in mix.exs, " <>
        "got: #{inspect(other)}"
    )
  end

  defp named(protocols, modules) do
    project = MapSet.new(modules, & &1.name)

    Enum.reduce(protocols, {[], []}, fn {name, protocol}, {named, missing} ->
      found = if name not in project, do: Writ.Beams.named(name)

      cond do
        name in project ->
          text = "#{inspect(name)} is in this project; put use Writ.Protocol in it instead"
          {named, [misnamed(text) | missing]}

        found == nil ->
          {named, [misnamed("no dependency has the module #{inspect(name)}") | missing]}

        true ->
          {[Map.merge(found, %{protocol: protocol, dependency?: true}) | named], missing}
      end
    end)
  end

  defp misnamed(text) do
    text = "writ: [protocols: ...]: " <> text
    %{severity: :error, message: text, file: Path.expand("mix.exs"), line: 1}
  end

  # The protocols that the dependencies themselves name, for the modules that the project calls.
  # Their paths are relative to the dependency.
  defp shipped(calls, known) do
    known = MapSet.new(known, & &1.name)
    folders = Mix.Project.deps_paths()

    for name <- Writ.Calls.others(calls),
        name not in known,
        %{protocol: {source, process, opts, file, line}} = module <- [Writ.Beams.named(name)],
        folder = folders[application(module.path)],
        path = source |> Source.name() |> Path.expand(folder) |> Path.relative_to_cwd(),
        is_struct(source) or File.regular?(path) do
      source = if is_struct(source), do: %{source | file: path}, else: path
      protocol = {source, process, opts, file, line}
      Map.merge(module, %{protocol: protocol, dependency?: true, broken: broken(name, source)})
    end
    |> Enum.sort_by(& &1.name)
  end

  defp broken(name, source) do
    path = Source.name(source)

    with {:ok, markdown} <- Source.read(source),
         {:error, [finding | _]} <- Writ.Protocol.parse(path, markdown) do
      text = "#{inspect(name)}'s protocol can't be used: #{finding.message}"
      %{severity: :warning, message: text, file: Path.expand(path), line: finding.line || 1}
    else
      _ -> nil
    end
  end

  # From _build/dev/lib/ticker/ebin/Elixir.Ticker.beam
  defp application(path) do
    name = path |> Path.dirname() |> Path.dirname() |> Path.basename()
    Enum.find(Mix.Project.deps_apps(), &(Atom.to_string(&1) == name))
  end

  defp manifest, do: Path.join(Mix.Project.manifest_path(), "compile.writ")

  # An unreadable file only means reading everything again, and so does another Writ or Elixir.
  defp known(reader) do
    with {:ok, binary} <- File.read(manifest()),
         {^reader, before} <- :erlang.binary_to_term(binary) do
      before
    else
      _ -> @nothing
    end
  rescue
    ArgumentError -> @nothing
  end

  defp located(finding) do
    steps =
      for {step, index} <- Enum.with_index(finding.trace, 1), do: "\n  #{index}. #{step}"

    %{
      severity: finding.severity,
      message: IO.iodata_to_binary([finding.message | steps]),
      file: Path.expand(finding.source),
      line: finding.line || 0
    }
  end

  defp diagnostic(finding) do
    %Diagnostic{
      compiler_name: "Writ",
      file: finding.file,
      source: finding.file,
      position: finding.line,
      severity: if(finding.severity == :note, do: :information, else: finding.severity),
      message: finding.message
    }
  end

  defp print(%{severity: severity} = diagnostic) do
    color = if severity == :error, do: :red, else: :yellow
    file = Path.relative_to_cwd(diagnostic.file)

    Mix.shell().error([
      [color, "#{severity}: ", :reset],
      "#{file}:#{diagnostic.position}: #{diagnostic.message}"
    ])
  end
end
