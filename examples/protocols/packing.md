# Packing

The packing list shows the orders that still have to be packed. It hears about
them on the topic `orders`.

## Processes

| Process | Kind   | States                | Starts in |
| ------- | ------ | --------------------- | --------- |
| shop    | client | new, placed, over     | new       |
| packer  | client | asking, waiting, done | asking    |
| packing | server | running               | running   |

## Messages

| Message   | Kind | From   | To      | Pattern                         | Replies |
| --------- | ---- | ------ | ------- | ------------------------------- | ------- |
| placed    | info | shop   | packing | `{:placed, string, integer}`    |         |
| shipped   | info | shop   | packing | `{:shipped, string}`            |         |
| cancelled | info | shop   | packing | `{:cancelled, string, integer}` |         |
| list      | call | packer | packing |                                 | ids     |

## Patterns

| Name | Pattern |
| ---- | ------- |
| ids  | `list`  |

## Topics

| Topic      | In                     | To      |
| ---------- | ---------------------- | ------- |
| `"orders"` | `Writ.Examples.PubSub` | packing |

## Transitions

| Process | In      | On         | Reply | Send                | Next    |
| ------- | ------- | ---------- | ----- | ------------------- | ------- |
| shop    | new     |            |       | placed → packing    | placed  |
| shop    | placed  |            |       | shipped → packing   | over    |
| shop    | placed  |            |       | cancelled → packing | over    |
| packer  | asking  |            |       | list → packing      | waiting |
| packer  | waiting | list → ids |       |                     | done    |
| packing | running | placed     |       |                     |         |
| packing | running | shipped    |       |                     |         |
| packing | running | cancelled  |       |                     |         |
| packing | running | list       | ids   |                     |         |
