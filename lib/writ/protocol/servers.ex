defmodule Writ.Protocol.Servers do
  @moduledoc false

  # Explores each protocol that a compiled module names with `use Writ.Protocol`,
  # and compares the module with the process it implements. The protocol is read again every time, because its file, or
  # a policy it names, can change without the module being recompiled.

  alias Writ.{Beams, Cache, Calls, Protocol, Source}
  alias Writ.Protocol.{Conformance, Finding}
  alias Writ.Types.Copy

  # Both can take seconds, so `before` holds what they found the last time, as `{explored,
  # compared}`. Returns what is still in use. `calls` is from Writ.Calls.
  def check(modules, {explored, compared}, calls, reader, opts) do
    servers = Enum.filter(modules, & &1.protocol)

    explored =
      for source <- servers |> Enum.map(&elem(&1.protocol, 0)) |> Enum.uniq(),
          {:ok, markdown} <- [Source.read(source)],
          {:ok, protocol} <- [Protocol.parse(Source.name(source), markdown)],
          key = Cache.hash({reader, protocol, Enum.sort(opts)}),
          into: %{} do
        {key, Map.get_lazy(explored, key, fn -> explore(protocol, opts) end)}
      end

    leads = if servers == [], do: MapSet.new(), else: Conformance.leads(calls)

    {found, compared} =
      servers
      |> Enum.map(&Map.put(&1, :parsed, parse(&1)))
      |> Cache.map(
        compared,
        Cache.world(modules, leads, calls),
        fn %{name: name} = server ->
          %{file: file, functions: functions} = calls[name]
          protocol = put_elem(server.protocol, 4, nil)
          Cache.hash({reader, protocol, server.parsed, file, functions == nil})
        end,
        &read(&1, leads, calls)
      )

    found =
      for {%{protocol: {_, _, _, _, line}}, findings} <- Enum.zip(servers, found),
          finding <- findings do
        if finding.line == :use, do: %{finding | line: line}, else: Calls.located(finding, calls)
      end

    findings = Enum.concat(Map.values(explored)) ++ Enum.uniq(found)
    {findings, {explored, compared}}
  end

  # Each in a process of its own, which keeps what it reads.
  defp read(servers, leads, calls) do
    files = for %{name: name} <- servers, into: %{}, do: {name, calls[name].file}

    servers
    |> Task.async_stream(
      fn server ->
        Copy.moves()

        Cache.noted(server, fn _ ->
          for finding <- server(server, files[server.name], leads),
              do: %{finding | line: Copy.place(finding.line)}
        end)
      end,
      timeout: :infinity
    )
    |> Enum.map(fn {:ok, read} -> read end)
  end

  defp explore(protocol, opts) do
    {_, report} = Protocol.check(protocol, opts)
    report.findings
  end

  # Includes what the protocol's policies can decide.
  defp parse(%{protocol: {source, _process, _opts, file, _line}}) do
    with {:ok, markdown} <- read_source(source, file),
         do: Protocol.parse(Source.name(source), markdown)
  end

  # The line of `use Writ.Protocol` can change without anything else, so it's filled in later.
  defp server(%{name: name, protocol: {source, process, opts, file, _}} = module, compiled, leads) do
    with {:ok, protocol} <- module.parsed,
         {:ok, definitions, _} <- Beams.definitions(module) do
      definitions = Beams.index(definitions)
      # One of a dependency is named in mix.exs, which isn't where its code is.
      {file, opts} =
        if module[:dependency?],
          do: {Path.relative_to_cwd(compiled), [sends: :declared] ++ opts},
          else: {file, opts}

      found =
        Conformance.compare(protocol, process, name, definitions, file, leads, opts).findings

      if module[:dependency?], do: Enum.map(found, &theirs/1), else: found
    else
      {:error, findings} ->
        findings

      :error ->
        text =
          "couldn't compare #{inspect(name)} with #{Source.name(source)}, " <>
            "because #{if module[:dependency?], do: "it isn't Elixir or ", else: "it "}was compiled without debug information"

        finding = if opts[:strict], do: &Finding.error/4, else: &Finding.warning/4
        [finding.(:unread, text, file, :use)]
    end
  rescue
    error in ArgumentError -> [Finding.error(:invalid_options, error.message, file, :use)]
  end

  # Nobody can add a clause to a dependency to settle what can't be decided.
  defp theirs(%{code: :uncovered} = finding), do: %{finding | severity: :note}
  defp theirs(finding), do: finding

  defp read_source(source, file) do
    with {:error, reason} <- Source.read(source) do
      text = "couldn't read the protocol #{source}: #{:file.format_error(reason)}"
      {:error, [Finding.error(:invalid_source, text, file, :use)]}
    end
  end
end
