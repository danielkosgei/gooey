import gleam/list
import gleam/string

pub opaque type TaskList {
  TaskList(items: List(String))
}

pub fn new() -> TaskList {
  TaskList([])
}

pub fn add(tasks: TaskList, item: String) -> TaskList {
  TaskList([item, ..tasks.items])
}

pub fn render(tasks: TaskList) -> String {
  tasks.items
  |> list.reverse
  |> list.index_map(fn(item, i) { string.inspect(i + 1) <> ". " <> item })
  |> string.join("\n")
}
