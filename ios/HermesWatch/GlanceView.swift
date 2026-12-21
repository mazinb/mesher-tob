import SwiftUI

/// The glance surface (watch-companion S5): today's tasks and the pinned-plan
/// checklist, both rendered from the snapshot the PHONE pushes over WatchConnectivity
/// — the engine's own state, never seeded locally. Toggles and quick-adds ride the
/// watch→phone relay; no gateway traffic originates here (architecture doc §1).
struct GlanceView: View {
    @EnvironmentObject var store: WatchStore
    @State private var draft = ""

    var body: some View {
        List {
            Section("Today") {
                ForEach(store.glance.tasks) { task in
                    Button {
                        store.toggleTask(task.id)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: task.done ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(task.done ? Color.green : Color.secondary)
                            Text(task.title)
                                .font(.footnote)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .buttonStyle(.plain)
                }
                HStack(spacing: 6) {
                    TextField("New task", text: $draft)
                        .font(.footnote)
                    Button {
                        store.addTask(draft)
                        draft = ""
                    } label: {
                        Image(systemName: "plus.circle.fill")
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if store.glance.tasks.isEmpty {
                    Text("Your phone shares tasks here.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if !store.glance.plans.isEmpty {
                Section("Plans") {
                    ForEach(store.glance.plans) { plan in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(plan.title)
                                .font(.footnote.weight(.semibold))
                                .lineLimit(1)
                            ForEach(plan.steps) { step in
                                HStack(spacing: 6) {
                                    Image(systemName: Self.glyph(step.status))
                                        .foregroundStyle(Self.tint(step.status))
                                        .font(.caption2)
                                    Text(step.title)
                                        .font(.caption2)
                                        .foregroundStyle(step.status == "done" ? Color.secondary : Color.primary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle("Tasks")
    }

    /// Checklist glyph per plan-step status (PlanStepStatus raw values).
    static func glyph(_ status: String) -> String {
        switch status {
        case "done": return "checkmark.circle.fill"
        case "running": return "circle.dotted"
        case "blocked", "needs-approval": return "exclamationmark.circle.fill"
        case "skipped": return "minus.circle"
        default: return "circle"
        }
    }

    static func tint(_ status: String) -> Color {
        switch status {
        case "done": return .green
        case "running": return .blue
        case "blocked", "needs-approval": return .orange
        default: return .secondary
        }
    }
}
