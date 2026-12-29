defmodule Cart do
  use GenServer

  defstruct [:payment, :shopper, status: :open]

  def init({payment, shopper}), do: {:ok, %__MODULE__{payment: payment, shopper: shopper}}

  def handle_call(:checkout, _from, %{status: :open} = state) do
    GenServer.cast(state.payment, {:pay, self()})
    {:reply, :accepted, %{state | status: :paying}}
  end

  def handle_cast(:charged, %{status: :paying} = state) do
    send(state.shopper, :receipt)
    {:noreply, %{state | status: :closed}}
  end

  def handle_cast({:declined, _reason}, %{status: :paying} = state) do
    send(state.shopper, :retry)
    {:noreply, %{state | status: :open}}
  end
end
