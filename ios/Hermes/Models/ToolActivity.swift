import Foundation

/// One tool invocation row inside an assistant message (shared with the watch target).
struct ToolActivity: Identifiable, Hashable {
    let id: String
    var name: String
    var preview: String
    var done: Bool
    var isError: Bool = false
    var args: String = ""
    var result: String = ""
}
