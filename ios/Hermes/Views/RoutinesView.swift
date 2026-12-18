import SwiftUI

/// A bot's Routines: its Hermes cron jobs (Bot Mode scopes them to the bot).
struct RoutinesView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let bot: Bot

    @State private var routines: [Routine] = []
    @State private var loading = true
    @State private var error: String?
    @State private var showAdd = false

    var body: some View {
        NavigationStack {
            List {
                if loading && routines.isEmpty {
                    HStack { Spacer(); ProgressView(); Spacer() }.listRowBackground(Color.clear)
                } else if routines.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 34, weight: .light))
                            .foregroundStyle(Theme.textTertiary)
                        Text("No routines yet").font(.headline)
                        Text("Routines run \(bot.displayName) on a schedule, like a morning briefing or a weekly report.")
                            .font(.footnote)
                            .foregroundStyle(Theme.textSecondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 30)
                    .listRowBackground(Color.clear)
                }
                ForEach(routines) { r in
                    RoutineRow(routine: r) { on in Task { await toggle(r, on) } }
                        .listRowBackground(Theme.surface)
                        .swipeActions {
                            Button(role: .destructive) { Task { await remove(r) } } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                }
                if let error {
                    Text(error).font(.footnote).foregroundStyle(Theme.danger).listRowBackground(Theme.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .refreshable { await load() }
            .navigationTitle("Routines")
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showAdd = true } label: { Image(systemName: "plus") }
                        .accessibilityLabel("New routine")
                }
            }
            .sheet(isPresented: $showAdd) {
                NewRoutineSheet(bot: bot) { await load() }
            }
        }
        .tint(Theme.textPrimary)
        .presentationBackground(Theme.background)
        .task { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do { routines = try await store.machine(bot.machineID)?.routines(for: bot) ?? []; error = nil }
        catch { self.error = error.localizedDescription }
    }

    private func toggle(_ r: Routine, _ on: Bool) async {
        do { try await store.machine(bot.machineID)?.setRoutine(r, enabled: on, bot: bot); Haptics.tap() }
        catch { self.error = error.localizedDescription }
        await load()
    }

    private func remove(_ r: Routine) async {
        do { try await store.machine(bot.machineID)?.removeRoutine(r, bot: bot) }
        catch { self.error = error.localizedDescription }
        await load()
    }
}

private struct RoutineRow: View {
    let routine: Routine
    let onToggle: (Bool) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(routine.name.isEmpty ? routine.prompt : routine.name)
                    .font(.body.weight(.medium))
                    .lineLimit(2)
                Text(routine.schedule)
                    .font(.caption.monospaced())
                    .foregroundStyle(Theme.textSecondary)
                if let next = routine.nextRun, routine.enabled {
                    Text("Next: \(next)").font(.caption).foregroundStyle(Theme.textTertiary)
                }
                if let s = routine.lastStatus, s != "ok" {
                    Text("Last run: \(s)").font(.caption).foregroundStyle(Theme.danger)
                }
            }
            Spacer()
            Toggle("", isOn: Binding(get: { routine.enabled }, set: onToggle))
                .labelsHidden()
                .tint(Theme.success)
        }
        .padding(.vertical, 4)
    }
}

private struct NewRoutineSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let bot: Bot
    let onDone: () async -> Void

    @State private var name = ""
    @State private var schedule = "every day at 8am"
    @State private var prompt = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("What should \(bot.displayName) do?") {
                    TextField("Summarise my unread email and today's calendar", text: $prompt, axis: .vertical)
                        .lineLimit(3...6)
                }
                Section {
                    TextField("Name", text: $name)
                    TextField("Schedule", text: $schedule)
                        .textInputAutocapitalization(.never)
                } footer: {
                    Text("Plain words (\"every weekday at 9am\", \"every 2h\") or cron (\"0 9 * * 1-5\").")
                }
                if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("New routine")
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { Task { await save() } } label: {
                        if busy { ProgressView() } else { Text("Add").fontWeight(.semibold) }
                    }
                    .disabled(prompt.isEmpty || schedule.isEmpty || busy)
                }
            }
        }
        .tint(Theme.textPrimary)
        .presentationBackground(Theme.background)
    }

    private func save() async {
        busy = true
        defer { busy = false }
        do {
            let n = name.isEmpty ? String(prompt.prefix(40)) : name
            try await store.machine(bot.machineID)?.addRoutine(bot: bot, name: n, schedule: schedule, prompt: prompt)
            await onDone()
            Haptics.success()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
