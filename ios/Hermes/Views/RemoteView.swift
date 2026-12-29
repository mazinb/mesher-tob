import SwiftUI

struct RemoteView: View {
    let menu: () -> Void
    let selectTab: (RootView.Tab) -> Void
    let capabilities: () -> Void

    @State private var hosts: [RemoteHost] = []
    @State private var selected: RemoteHost?
    @State private var faces: [String: String] = [:]
    @State private var draft = ""
    @State private var said = ""
    @State private var reply = "Listening"
    @State private var transcript = ""
    @State private var status = "Connecting…"
    @State private var busy = false
    @State private var showScreen = false
    @State private var screen: UIImage?
    @State private var screenNote = ""
    @State private var screenTask: Task<Void, Never>?
    @State private var pendingCommand = ""
    @State private var pendingKind = ""
    @State private var assistStatus = "Tap the mic and say what to run."
    @State private var query = ""
    @FocusState private var focused: Bool
    @State private var voice = Voice.shared

    private var shown: [RemoteHost] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !term.isEmpty else { return hosts }
        return hosts.filter { $0.label.lowercased().contains(term) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                MenuToggle(action: menu)
                Spacer()
                Text(selected?.label ?? "Remote").font(.headline)
                Spacer()
                Color.clear.frame(width: 36, height: 40)
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)

            if let host = selected {
                if face(host) == "gui" { guiSession(host) }
                else { terminalSession(host) }
            } else {
                machineList
            }

            HomeDock(query: $query, selected: .remote, placeholder: "Search machines", selectTab: selectTab, capabilities: capabilities)
        }
        .background(Theme.background)
        .task { await refresh() }
    }

    private var machineList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(status).font(.subheadline).foregroundStyle(Theme.textSecondary)
                ForEach(shown) { host in
                    HStack(spacing: 12) {
                        Button { open(host) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: face(host) == "gui" ? "hand.raised.fill" : "terminal")
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(host.label).font(.body.weight(.semibold))
                                    Text(face(host) == "gui" ? "Talk, and Handsfree acts" : "Terminal")
                                        .font(.caption).foregroundStyle(Theme.textSecondary)
                                }
                                Spacer()
                                Circle().fill(host.ready ? Theme.success : Theme.textTertiary).frame(width: 8, height: 8)
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(!host.ready)
                        Picker("View", selection: faceBinding(host)) {
                            Text("GUI").tag("gui")
                            Text("Terminal").tag("terminal")
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                    }
                    .padding(14)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .foregroundStyle(Theme.textPrimary)
                    .opacity(host.ready ? 1 : 0.45)
                }
            }
            .padding(16)
        }
    }

    private func guiSession(_ host: RemoteHost) -> some View {
        VStack(spacing: 12) {
            HStack {
                Button("Machines") { close() }
                Spacer()
                facePicker(host)
            }
            .padding(.horizontal, 16)

            HStack(spacing: 10) {
                Text(voice.isListening ? (voice.transcript.isEmpty ? "Listening" : voice.transcript) : reply)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    showScreen.toggle()
                    if showScreen { startScreenPreview() } else { stopScreenPreview() }
                } label: {
                    Image(systemName: showScreen ? "rectangle.on.rectangle.slash" : "rectangle.on.rectangle")
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel(showScreen ? "Hide screen" : "See screen")
                Button { Task { await dictate(host) } } label: {
                    Image(systemName: voice.isListening ? "stop.fill" : "mic.fill")
                        .frame(width: 36, height: 36)
                        .background(Theme.textPrimary, in: Circle())
                        .foregroundStyle(Theme.onPrimary)
                }
                .accessibilityLabel("Talk")
                if busy {
                    Button("Stop") { Task { await stop(host) } }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Theme.surface, in: Capsule())
            .padding(.horizontal, 16)

            if showScreen {
                Group {
                    if let screen {
                        Image(uiImage: screen).resizable().scaledToFit()
                    } else if !screenNote.isEmpty {
                        Text(screenNote).foregroundStyle(Theme.textSecondary).padding(16)
                    } else {
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 12)
            }
            replyText
                .frame(maxHeight: showScreen ? 140 : .infinity)

            HStack {
                TextField("Or type", text: $draft)
                    .focused($focused)
                    .textInputAutocapitalization(.sentences)
                    .onSubmit { Task { await sendGUI(host) } }
                Button("Send") { Task { await sendGUI(host) } }
                    .disabled(busy || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
    }

    private func terminalSession(_ host: RemoteHost) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button("Machines") { close() }
                Spacer()
                facePicker(host)
                Button("Stop") { Task { await stop(host) } }.disabled(!busy)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            ScrollViewReader { proxy in
                ScrollView {
                    Text(transcript.isEmpty ? "Listen. The assistant types the command here and runs it on \(host.label)." : transcript)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(transcript.isEmpty ? Theme.textTertiary : Theme.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(16)
                        .id("end")
                }
                .onChange(of: transcript) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Text(host.cwd).font(.caption.monospaced()).foregroundStyle(.white.opacity(0.8)).lineLimit(1)
                    Text(voice.isListening ? (voice.transcript.isEmpty ? "Listening" : voice.transcript) : assistStatus)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { Task { await listenTerminal(host) } } label: {
                        Image(systemName: voice.isListening ? "stop.fill" : "mic.fill")
                            .frame(width: 36, height: 36)
                            .background(.white, in: Circle())
                            .foregroundStyle(Color.blue)
                    }
                    .accessibilityLabel("Listen")
                    .disabled(busy && !voice.isListening)
                }
                if !pendingCommand.isEmpty {
                    Text(pendingCommand)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.white)
                    Text("New command type: \(pendingKind)")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                    HStack(spacing: 8) {
                        Button("Allow once") { Task { await decide(host, "once") } }
                        Button("Allow always") { Task { await decide(host, "always") } }
                        Button("Disallow") { Task { await decide(host, "deny") } }
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .tint(.white)
                    .foregroundStyle(Color.blue)
                    .disabled(busy)
                }
            }
            .padding(12)
            .background(Color.blue, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .padding(12)
        }
    }

    private func facePicker(_ host: RemoteHost) -> some View {
        Picker("View", selection: faceBinding(host)) {
            Text("GUI").tag("gui")
            Text("Terminal").tag("terminal")
        }
        .pickerStyle(.segmented)
        .frame(width: 160)
    }

    private func face(_ host: RemoteHost) -> String {
        let saved = faces[host.id] ?? host.face
        return saved == "settings" ? host.face : saved
    }

    private func faceBinding(_ host: RemoteHost) -> Binding<String> {
        Binding(
            get: { face(host) },
            set: { next in
                faces[host.id] = next
                UserDefaults.standard.set(next, forKey: "remote.face." + host.id)
                if selected?.id == host.id {
                    transcript = ""
                    stopScreenPreview()
                    showScreen = false
                    stopScreenPreview()
                    reply = next == "gui" ? "Talk. Handsfree acts on this Mac." : host.cwd
                }
            }
        )
    }

    private func open(_ host: RemoteHost) {
        selected = host
        draft = ""
        transcript = ""
        said = ""
        pendingCommand = ""
        pendingKind = ""
        assistStatus = "Tap the mic and say what to run."
        showScreen = false
        reply = face(host) == "gui" ? "Talk. Handsfree acts on this Mac." : host.cwd
        focused = face(host) != "gui"
    }

    private func close() {
        voice.cancelListening()
        voice.stopSpeaking()
        stopScreenPreview()
        selected = nil
        showScreen = false
        Task { await refresh() }
    }

    private func refresh() async {
        do {
            hosts = try await RemoteBridge.hosts()
            for host in hosts where faces[host.id] == nil {
                faces[host.id] = UserDefaults.standard.string(forKey: "remote.face." + host.id) ?? host.face
            }
            status = "Choose a machine"
        } catch {
            status = error.localizedDescription
        }
    }

    private func dictate(_ host: RemoteHost) async {
        if voice.isListening {
            voice.stopListening()
            return
        }
        await voice.startListening(autoStopAfterPause: true, partial: { draft = $0 }, finished: { text in
            draft = text
            Task { await sendGUI(host) }
        })
    }

    private func sendGUI(_ host: RemoteHost) async {
        let line = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !busy else { return }
        draft = ""
        said = line
        reply = "Working"
        busy = true
        defer { busy = false }
        do {
            let started = try await RemoteBridge.runHandsfree(line)
            let taskID = Int(started["task_id"]?.double ?? 0)
            if taskID > 0 { await follow(taskID) }
            if showScreen { await loadScreen() }
        } catch {
            reply = error.localizedDescription
        }
    }

    private var replyText: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if !said.isEmpty {
                    Text(said).foregroundStyle(Theme.textSecondary)
                }
                Text(reply).foregroundStyle(Theme.textPrimary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
    }

    private func follow(_ taskID: Int) async {
        for _ in 0..<180 {
            try? await Task.sleep(for: .seconds(1))
            guard let snap = try? await RemoteBridge.handsfreeStatus(taskID) else { continue }
            if let text = handsfreeReply(snap) {
                reply = text
            }
            if snap["outcome"]?.string != nil {
                if reply == "Working" { reply = handsfreeReply(snap) ?? "Done." }
                voice.speak(reply)
                return
            }
        }
        reply = "Still working on the Mac."
    }

    private func handsfreeReply(_ snap: JSONValue) -> String? {
        if let text = snap["reply"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return text
        }
        if let note = snap["notes"]?.array?.compactMap(\.string).last?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
            return note
        }
        return nil
    }

    private func startScreenPreview() {
        screenTask?.cancel()
        screenNote = ""
        screenTask = Task {
            while !Task.isCancelled && showScreen {
                await loadScreen()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func stopScreenPreview() {
        screenTask?.cancel()
        screenTask = nil
    }

    private func loadScreen() async {
        do {
            screen = try await RemoteBridge.screen()
            screenNote = ""
        } catch {
            if screen == nil { screenNote = error.localizedDescription }
        }
    }

    private func listenTerminal(_ host: RemoteHost) async {
        if voice.isListening {
            voice.stopListening()
            return
        }
        pendingCommand = ""
        pendingKind = ""
        assistStatus = "Listening"
        await voice.startListening(autoStopAfterPause: true, partial: { assistStatus = $0 }, finished: { text in
            Task { await planTerminal(host, text) }
        })
    }

    private func planTerminal(_ host: RemoteHost, _ text: String) async {
        let heard = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !heard.isEmpty, !busy else { return }
        busy = true
        assistStatus = "Writing the command"
        defer { busy = false }
        do {
            let plan = try await RemoteBridge.assist(host: host.id, text: heard)
            let command = plan["command"]?.string ?? ""
            let kind = plan["kind"]?.string ?? ""
            guard !command.isEmpty else {
                assistStatus = "No command came back."
                return
            }
            await typeOver(host, command)
            if plan["allowed"]?.bool == true {
                await runTerminal(host, command)
            } else {
                pendingCommand = command
                pendingKind = kind
                assistStatus = "Allow this command type?"
            }
        } catch {
            assistStatus = error.localizedDescription
            transcript += error.localizedDescription + "\n"
        }
    }

    private func typeOver(_ host: RemoteHost, _ command: String) async {
        transcript += (transcript.isEmpty ? "" : "\n") + "\(host.cwd) $ "
        for character in command {
            transcript.append(character)
            try? await Task.sleep(for: .milliseconds(16))
        }
        transcript += "\n"
    }

    private func decide(_ host: RemoteHost, _ decision: String) async {
        let command = pendingCommand
        guard !command.isEmpty, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await RemoteBridge.decide(host: host.id, command: command, decision: decision)
            pendingCommand = ""
            pendingKind = ""
            if decision == "deny" {
                transcript += "disallowed\n"
                assistStatus = "Tap the mic and say what to run."
                return
            }
            await runTerminal(host, command)
        } catch {
            assistStatus = error.localizedDescription
        }
    }

    private func runTerminal(_ host: RemoteHost, _ line: String) async {
        assistStatus = "Running"
        do {
            let (code, cwd) = try await RemoteBridge.shell(host: host.id, line: line) { chunk in
                transcript += chunk
            }
            if let index = hosts.firstIndex(where: { $0.id == host.id }) {
                hosts[index].cwd = cwd
                selected = hosts[index]
            }
            if code != 0 { transcript += "exit \(code)\n" }
            assistStatus = "Tap the mic and say what to run."
        } catch {
            transcript += error.localizedDescription + "\n"
            assistStatus = error.localizedDescription
        }
    }

    private func stop(_ host: RemoteHost) async {
        if face(host) == "gui" {
            try? await RemoteBridge.stopHandsfree()
            reply = "Stopped"
        } else {
            try? await RemoteBridge.stopShell(host: host.id)
        }
        busy = false
    }
}
