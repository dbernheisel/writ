defmodule Writ.Protocol.Mermaid do
  @moduledoc false

  # Draws a protocol's transitions as a Mermaid flowchart, one subgraph per
  # process. The table stays the source of truth; the chart is generated.

  alias Writ.Protocol
  alias Writ.Protocol.Steps

  def flowchart(%Protocol{} = p) do
    subgraphs =
      for name <- p.order do
        process = p.processes[name]
        nodes = for state <- process.states, do: ~s(    #{id(name, state)}["#{state}"])
        start = ["    #{name}__start(( )) --> #{id(name, process.initial)}"]

        edges =
          for rule <- p.rules,
              rule.process == name,
              state <- rule.states,
              target <- Steps.nexts(rule, state) do
            target_id = if target == :stopped, do: "#{name}__stop", else: id(name, target)
            ~s(    #{id(name, state)} -->|"#{label(rule)}"| #{target_id})
          end

        stop =
          if Enum.any?(p.rules, &(&1.process == name and :stopped in Steps.nexts(&1, nil))),
            do: ["    #{name}__stop(((stop)))"],
            else: []

        [
          "  subgraph #{name}[\"#{name} (#{process.kind})\"]",
          nodes,
          start,
          stop,
          Enum.uniq(edges),
          "  end"
        ]
      end

    ["flowchart LR", subgraphs]
    |> List.flatten()
    |> Enum.join("\n")
    |> Kernel.<>("\n")
  end

  defp id(process, state), do: "#{process}__#{state}"

  defp label(rule) do
    on =
      case rule.trigger do
        :spontaneous -> "start"
        {:receive, m} -> "#{m}"
        {:reply, m, r} -> "#{m} → #{Enum.join(r, " or ")}"
        {:finish, t, :any} -> "#{t} done"
        {:finish, t, r} -> "#{t} → #{Enum.join(r, " or ")}"
        {:crash, t} -> "#{t} → crash"
      end

    effects =
      Enum.flat_map(rule.actions, fn
        {:reply, _, r} -> ["reply #{Enum.join(r, " or ")}"]
        {:answer, _, message, r} -> ["#{message} → #{Enum.join(r, " or ")}"]
        {:send, _, names, to} -> ["#{Enum.join(names, " or ")} → #{to}"]
        {:call, _, to, name} -> ["call #{name} → #{to}"]
        {:decision, _, name, to} -> ["#{name} → #{to}"]
        {:start, _, task} -> ["start #{task}"]
        _ -> []
      end)

    case effects do
      [] -> on
      effects -> "#{on} / #{Enum.join(effects, ", ")}"
    end
  end
end
