defmodule FormSending do
  use GenServer

  def init({owner, send}) do
    Process.flag(:trap_exit, true)
    {:ok, %{owner: owner, task: Task.async(send), result: nil, pages: []}}
  end

  def handle_call(:find, {page, _tag}, %{owner: owner} = state) when page != owner,
    do: {:reply, :nothing, state}

  def handle_call(:find, _from, %{result: nil} = state), do: {:reply, :underway, state}
  def handle_call(:find, _from, state), do: {:reply, :over, state}

  def handle_call(:await, from, %{result: nil} = state),
    do: {:noreply, %{state | pages: [from | state.pages]}}

  def handle_call(:await, _from, state), do: {:reply, {:result, state.result}, state}

  def handle_info({ref, result}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    done(state, result)
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{task: %{ref: ref}} = state),
    do: done(state, :failed)

  def handle_info(:forget, state), do: {:stop, :normal, state}
  def handle_info(_message, state), do: {:noreply, state}

  defp done(state, result) do
    {last, before} = Enum.split(state.pages, 1)
    Enum.each(last, &GenServer.reply(&1, {:result, result}))
    Enum.each(before, &GenServer.reply(&1, {:elsewhere, result}))
    Process.send_after(self(), :forget, 1_000)
    {:noreply, %{state | result: result, pages: []}}
  end
end
