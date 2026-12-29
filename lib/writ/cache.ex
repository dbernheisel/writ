defmodule Writ.Cache do
  @moduledoc false

  # Keeps what was found about a function or a module for as long as nothing that it was found
  # from has changed.
  #
  # Reading code asks things about other code. Each question is noted with note/1 in the process
  # that asks:
  #
  #   * {:code, function}: what does this function do? Not in which line it is.
  #   * {:sizes, module}: what does Writ.Types.Copy.sizes/1 give for it?
  #   * {:types, function}: which type did Elixir infer for this function? With :* for its name,
  #     for all of its module.
  #   * {:leads, function}: does it lead to a call of interest?
  #
  # What was found is good again when each question still has the answer that it had. So an edit
  # elsewhere only matters when the reading came across what changed. The answers are the same for
  # everything that was found, so they're kept once.

  alias Writ.Beams

  @doc "What map/5 gets as `before` when there's nothing from an earlier time."
  def nothing, do: {%{}, %{}}

  @doc """
  What the questions are answered from: the project's modules, the functions that lead to a call
  of interest, and what Writ.Calls read.
  """
  def world(modules, leads, calls),
    do: %{modules: Map.new(modules, &{&1.name, &1}), leads: leads, calls: calls}

  def note(question), do: Process.put({:writ_asked, question}, true)

  @doc """
  Gives `{found, kept}` with what is found for each of the items, which `kept` holds for the next
  time. `key` has to identify an item and all that it's read with. The items that have to be read
  go to `read`, which gives `{item, found, asked}` for each of them, from noted/2.
  """
  def map(items, {before, answers}, world, key, read) do
    changed = changed(answers, world)

    {same, again} =
      for(item <- items, do: {item, key.(item)})
      |> Enum.split_with(fn {item, key} ->
        case before[item.name] do
          {^key, asked, _} -> changed == %{} or not Enum.any?(asked, &is_map_key(changed, &1))
          _ -> false
        end
      end)

    entries = Map.new(same, fn {item, _} -> {item.name, before[item.name]} end)

    if again == [] and changed == %{} and map_size(entries) == map_size(before) do
      {found(items, before), {before, answers}}
    else
      keys = Map.new(again, fn {item, key} -> {item.name, key} end)
      again = Enum.map(again, &elem(&1, 0))

      entries =
        for {item, found, asked} <- if(again == [], do: [], else: read.(again)),
            into: entries,
            do: {item.name, {keys[item.name], asked, found}}

      {found(items, entries), {entries, answers(entries, Map.merge(answers, changed), world)}}
    end
  end

  defp found(items, entries) do
    for item <- items, {_, _, found} <- [entries[item.name]], do: found
  end

  # The answers to all that was asked, of which some are known.
  defp answers(entries, known, world) do
    asked = for {_, {_, asked, _}} <- entries, question <- asked, into: %{}, do: {question, true}
    {old, new} = asked |> Map.keys() |> Enum.split_with(&is_map_key(known, &1))

    written =
      for {:types, {module, _, _}} <- Map.keys(asked), into: %{} do
        question = {:written, module}
        {question, answer(question, world)}
      end

    known |> Map.take(old) |> Map.merge(answer_all(new, world)) |> Map.merge(written)
  end

  @doc "Reads one item, and gives it with what was found and the questions that it took."
  def noted(item, read) do
    for {{:writ_asked, _} = key, _} <- Process.get(), do: Process.delete(key)
    found = read.(item)
    {item, found, for({{:writ_asked, question}, true} <- Process.get(), do: question)}
  end

  # The questions that have another answer now, with that answer.
  defp changed(answers, world) do
    # The types of a module are only read when its file was written with others.
    same =
      for {{:written, module} = question, answer} <- answers,
          answer(question, world) == answer,
          into: MapSet.new(),
          do: module

    now =
      answers
      |> Map.keys()
      |> Enum.reject(fn
        {:written, _} -> true
        {:types, {module, _, _}} -> module in same
        _ -> false
      end)
      |> answer_all(world)

    :maps.filter(fn question, answer -> answers[question] != answer end, now)
  end

  # It takes some time to read the types of a module.
  defp answer_all(questions, world) do
    {types, others} = Enum.split_with(questions, &match?({:types, _}, &1))

    types =
      types
      |> Enum.group_by(fn {:types, {module, _, _}} -> module end)
      |> Enum.map(fn {module, questions} -> {stamp(module, world), questions} end)
      |> Task.async_stream(
        fn {stamp, questions} ->
          types = Beams.types(stamp)

          for {:types, {_, name, arity}} = question <- questions,
              do: {question, types.({name, arity})}
        end,
        ordered: false,
        timeout: :infinity
      )
      |> Enum.flat_map(fn {:ok, answers} -> answers end)

    Map.new(for(question <- others, do: {question, answer(question, world)}) ++ types)
  end

  defp answer({:leads, function}, world), do: function in world.leads
  defp answer({:written, module}, world), do: stamp(module, world).written

  defp answer({:code, {module, name, arity}}, world) do
    case world.calls[module] do
      %{functions: %{} = functions} -> functions[{name, arity}][:hash]
      _ -> stamp(module, world).code
    end
  end

  # Of a dependency, only the whole module is known.
  defp answer({:sizes, module}, world),
    do: world.calls[module][:sizes] || stamp(module, world).code

  defp stamp(module, %{modules: modules}),
    do: Map.take(modules[module] || Beams.stamp(module), [:path, :code, :written])

  @doc "Identifies any term, whichever order a map in it is in."
  def hash(term), do: :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))

  @doc "Identifies what does the reading: Writ itself and Elixir."
  def reader do
    writ =
      case :code.which(Writ) do
        path when is_list(path) ->
          for file <-
                path |> Path.dirname() |> Path.join("*.beam") |> Path.wildcard() |> Enum.sort(),
              do: :erlang.md5(File.read!(file))

        # Never the same.
        _ ->
          make_ref()
      end

    hash({writ, System.build_info(), :erlang.system_info(:otp_release)})
  end
end
