package quint_odin

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"

Row :: json.Object
Model :: struct($State: typeid) {
    actions: map[string]proc(state: ^State, row: Row) -> bool,
    matches: proc(state: ^State, row: Row) -> bool,
    selector: string,
}

// Decode ITF integers without passing through floating point.
integer :: proc(v: json.Value) -> (i64, bool) {
    if n, ok := v.(i64); ok { return n, true }
    obj, valid := v.(Row)
    if !valid || len(obj) != 1 { return 0, false }
    s, ok := obj["#bigint"].(string)
    if !ok || len(s) == 0 { return 0, false }
    n, parsed := strconv.parse_i64(s, 10)
    return n, parsed && fmt.tprintf("%d", n) == s
}

replay :: proc(model: Model($State), state: ^State, path: string) -> bool {
    bytes, err := os.read_entire_file(path, context.allocator)
    if err != nil {
        fmt.eprintln(path, err)
        return false
    }
    defer delete(bytes)
    root, parse_err := json.parse(bytes, .JSON, true)
    if parse_err != nil {
        fmt.eprintln(path, parse_err)
        return false
    }
    defer json.destroy_value(root)
    obj, valid := root.(Row)
    if !valid { return false }
    rows, ok := obj["states"].(json.Array)
    if !ok || len(rows) == 0 || model.matches == nil {
        fmt.eprintln(path, "missing states or comparator")
        return false
    }
    for item, index in rows {
        row, is_row := item.(Row)
        if !is_row {
            fmt.eprintln(path, "invalid state", index)
            return false
        }
        name, named := row[model.selector].(string)
        dispatch := model.actions[name]
        if !named || (index == 0) != (name == "init") || dispatch == nil ||
           !dispatch(state, row) || !model.matches(state, row) {
            fmt.eprintln(path, "step", index, "action", name, "expected", row)
            return false
        }
    }
    return true
}
