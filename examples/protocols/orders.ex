defmodule Writ.Examples.Orders do
  @moduledoc "Tells whoever subscribes what happens to orders."

  @pubsub Writ.Examples.PubSub

  def subscribe, do: Phoenix.PubSub.subscribe(@pubsub, "orders")

  def place(id, cents), do: broadcast({:placed, id, cents})
  def ship(id), do: broadcast({:shipped, id})
  def cancel(id, cents), do: broadcast({:cancelled, id, cents})

  defp broadcast(event), do: Phoenix.PubSub.broadcast(@pubsub, "orders", event)
end

defmodule Writ.Examples.Packing do
  @moduledoc "The orders that have to be packed."

  use GenServer
  @writs "packing.md"
  use Writ.Protocol, process: :packing

  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, nil)
  def list(packing), do: GenServer.call(packing, :list)

  @impl true
  def init(_) do
    Writ.Examples.Orders.subscribe()
    {:ok, []}
  end

  @impl true
  def handle_call(:list, _from, ids), do: {:reply, Enum.sort(ids), ids}

  @impl true
  def handle_info({:placed, id, _cents}, ids), do: {:noreply, [id | ids]}
  def handle_info({:shipped, id}, ids), do: {:noreply, List.delete(ids, id)}
  def handle_info({:cancelled, id, _cents}, ids), do: {:noreply, List.delete(ids, id)}
end

defmodule Writ.Examples.Revenue do
  @moduledoc "What the day's orders are worth, in cents."

  use GenServer
  @writs "revenue.md"
  use Writ.Protocol, process: :revenue

  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, nil)
  def total(revenue), do: GenServer.call(revenue, :total)

  @impl true
  def init(_) do
    Writ.Examples.Orders.subscribe()
    {:ok, 0}
  end

  @impl true
  def handle_call(:total, _from, cents), do: {:reply, cents, cents}

  @impl true
  def handle_info({:placed, _id, cents}, total), do: {:noreply, total + cents}
  def handle_info({:shipped, _id}, total), do: {:noreply, total}
  def handle_info({:cancelled, _id, cents}, total), do: {:noreply, total - cents}
end
