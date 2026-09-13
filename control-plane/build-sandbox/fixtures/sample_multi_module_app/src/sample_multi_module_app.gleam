import gleam/io
import sample_multi_module_app/greeter
import sample_multi_module_app/task_list
import simplifile

pub fn main() {
  let tasks =
    task_list.new()
    |> task_list.add("Verify erlang-shipment boots")
    |> task_list.add("Confirm multi-module linking works")

  io.println(greeter.greet("Gooey"))
  io.println(task_list.render(tasks))

  // Calling into simplifile's own (Erlang-FFI-backed) code here proves
  // the shipment actually bundled and can load a real Hex dependency's
  // compiled beam files, not just this app's own - the exact thing a
  // single-module sample wouldn't exercise.
  case simplifile.current_directory() {
    Ok(cwd) -> io.println("cwd: " <> cwd)
    Error(_) -> io.println("cwd: unavailable")
  }
}
