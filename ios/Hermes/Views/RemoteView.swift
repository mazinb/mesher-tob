import SwiftUI
import UIKit
import WebKit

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
    @State private var showFocusScreen = false
    @State private var screen: UIImage?
    @State private var screenNote = ""
    @State private var screenTask: Task<Void, Never>?
    @State private var pendingCommand = ""
    @State private var pendingKind = ""
    @State private var assistStatus = "Tap the mic and say what to run."
    @State private var query = ""
    @State private var tvStatus = "TV"
    @State private var tvOn = true
    @State private var tvSearch = ""
    @State private var handsfreeLive = false
    @State private var handsfreeMuted = false
    @State private var tvPoll: Task<Void, Never>?
    @FocusState private var focused: Bool
    @State private var voice = Voice.shared
    @State private var zoomRegion: CGRect? = nil
    @State private var agentDraft = ""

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
                switch face(host) {
                case "tv": tvSession
                case "gui": guiSession(host)
                case "agent": agentSession(host)
                default: terminalSession(host)
                }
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
                                Image(systemName: hostIcon(host))
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(host.label).font(.body.weight(.semibold))
                                    Text(hostSubtitle(host))
                                        .font(.caption).foregroundStyle(Theme.textSecondary)
                                }
                                Spacer()
                                Circle().fill(host.ready ? Theme.success : Theme.textTertiary).frame(width: 8, height: 8)
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(!host.ready)
                        if face(host) != "tv" {
                            Picker("View", selection: faceBinding(host)) {
                                Text("GUI").tag("gui")
                                Text("Terminal").tag("terminal")
                                Text("Cursor").tag("agent")
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                        }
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
                Button("Devices") { close() }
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
                Button {
                    setForcedOrientation(landscape: true)
                    if !showScreen { showScreen = true; startScreenPreview() }
                    showFocusScreen = true
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel("Focus screen")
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
                        ZoomableScreen(image: screen, region: $zoomRegion)
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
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
                .frame(maxHeight: showScreen ? 64 : .infinity)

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
        .fullScreenCover(isPresented: $showFocusScreen) {
            ZStack {
                Theme.background.ignoresSafeArea()
                if let screen {
                    ZoomableScreen(image: screen, region: $zoomRegion)
                } else if !screenNote.isEmpty {
                    Text(screenNote)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                } else {
                    ProgressView()
                }
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    HStack(spacing: 10) {
                        Text(voice.isListening ? (voice.transcript.isEmpty ? "Listening" : voice.transcript) : reply)
                            .font(.caption.weight(.semibold))
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button { Task { await dictate(host) } } label: {
                            Image(systemName: voice.isListening ? "stop.fill" : "mic.fill")
                                .frame(width: 34, height: 34)
                                .background(Theme.textPrimary, in: Circle())
                                .foregroundStyle(Theme.onPrimary)
                        }
                        .accessibilityLabel("Talk")
                        Button { showFocusScreen = false } label: {
                            Image(systemName: "xmark")
                                .frame(width: 34, height: 34)
                        }
                        .accessibilityLabel("Close")
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    HStack(spacing: 8) {
                        TextField("Or type", text: $draft)
                            .textFieldStyle(.roundedBorder)
                            .textInputAutocapitalization(.sentences)
                            .onSubmit { Task { await sendGUI(host) } }
                        Button("Send") { Task { await sendGUI(host) } }
                            .disabled(busy || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                    .background(.ultraThinMaterial)
                }
            }
            .onChange(of: showFocusScreen) { _, shown in
                if !shown { setForcedOrientation(landscape: false) }
            }
        }
    }

    private func terminalSession(_ host: RemoteHost) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button("Devices") { close() }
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
            Text("Cursor").tag("agent")
        }
        .pickerStyle(.segmented)
        .frame(width: 230)
    }

    private func hostIcon(_ host: RemoteHost) -> String {
        switch face(host) {
        case "tv": return "tv"
        case "gui": return "hand.raised.fill"
        case "agent": return "cpu"
        default: return "terminal"
        }
    }

    private func hostSubtitle(_ host: RemoteHost) -> String {
        switch face(host) {
        case "tv": return "Samsung apps, D-pad, Handsfree"
        case "gui": return "Talk, and Handsfree acts on this Mac"
        case "agent": return "Cursor agent, talk or type"
        default: return "Terminal"
        }
    }

    private func face(_ host: RemoteHost) -> String {
        if host.face == "tv" || host.id == "tv" { return "tv" }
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
                    busy = false
                    transcript = ""
                    agentDraft = ""
                    zoomRegion = nil
                    stopScreenPreview()
                    showScreen = false
                    stopScreenPreview()
                    reply = next == "gui" ? "Talk. Handsfree acts on this Mac." : (next == "agent" ? "Type or talk. The Cursor agent works here." : host.cwd)
                }
            }
        )
    }

    private func open(_ host: RemoteHost) {
        selected = host
        busy = false
        draft = ""
        transcript = ""
        said = ""
        pendingCommand = ""
        pendingKind = ""
        assistStatus = "Tap the mic and say what to run."
        showScreen = false
        showFocusScreen = false
        switch face(host) {
        case "tv":
            reply = "Samsung remote and Handsfree for the TV."
        case "gui":
            reply = "Talk. Handsfree acts on this Mac."
        case "agent":
            reply = "Type or talk. The Cursor agent works on this machine."
        default:
            reply = host.cwd
        }
        focused = face(host) == "terminal" || face(host) == "agent"
    }

    private func close() {
        voice.cancelListening()
        voice.stopSpeaking()
        stopScreenPreview()
        tvPoll?.cancel()
        tvPoll = nil
        selected = nil
        showScreen = false
        showFocusScreen = false
        Task { await refresh() }
    }

    private func refresh() async {
        do {
            hosts = try await RemoteBridge.hosts().sorted { hostRank($0) < hostRank($1) }
            for host in hosts where faces[host.id] == nil {
                faces[host.id] = UserDefaults.standard.string(forKey: "remote.face." + host.id) ?? host.face
            }
            status = "Choose a machine"
        } catch {
            status = error.localizedDescription
        }
    }

    private func hostRank(_ host: RemoteHost) -> Int {
        switch host.id {
        case "mac": return 0
        case "tv": return 1
        default: return 2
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
            let started = try await RemoteBridge.runHandsfree(line, region: zoomRegion)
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

    /// The focus overlay reads best landscape while it is up; the device
    /// snaps back to portrait when it closes.
    private func setForcedOrientation(landscape: Bool) {
        let raw = landscape
            ? UIInterfaceOrientation.landscapeRight.rawValue
            : UIInterfaceOrientation.portrait.rawValue
        UIDevice.current.setValue(raw, forKey: "orientation")
        UIViewController.attemptRotationToDeviceOrientation()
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

    private func agentSession(_ host: RemoteHost) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button("Devices") { close() }
                Spacer()
                facePicker(host)
                Button("Stop") { Task { await stop(host) } }.disabled(!busy)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            ScrollViewReader { proxy in
                ScrollView {
                    Text(transcript.isEmpty ? "Type or talk. The Cursor agent runs on \(host.label): it edits files and runs commands on its own, and its answers land here." : transcript)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(transcript.isEmpty ? Theme.textTertiary : Theme.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(16)
                        .id("agent-end")
                }
                .onChange(of: transcript) { _, _ in proxy.scrollTo("agent-end", anchor: .bottom) }
            }

            VStack(spacing: 8) {
                HStack(spacing: 10) {
                    Text(voice.isListening ? (voice.transcript.isEmpty ? "Listening" : voice.transcript) : "Cursor agent · \(host.label)")
                        .font(.caption.weight(.semibold))
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { Task { await dictateAgent(host) } } label: {
                        Image(systemName: voice.isListening ? "stop.fill" : "mic.fill")
                            .frame(width: 34, height: 34)
                            .background(Theme.textPrimary, in: Circle())
                            .foregroundStyle(Theme.onPrimary)
                    }
                    .accessibilityLabel("Talk")
                }
                HStack(spacing: 8) {
                    TextField("Ask the agent", text: $agentDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await sendAgent(host) } }
                    Button("Send") { Task { await sendAgent(host) } }
                        .disabled(busy || agentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(12)
        }
    }

    private func sendAgent(_ host: RemoteHost) async {
        let line = agentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !busy else { return }
        agentDraft = ""
        busy = true
        transcript += (transcript.isEmpty ? "" : "\n\n") + "▶ " + line + "\n"
        defer { busy = false }
        do {
            let code = try await RemoteBridge.agent(host: host.id, prompt: line) { chunk in
                Task { @MainActor in transcript += chunk }
            }
            try? await Task.sleep(for: .milliseconds(200))
            transcript += "\n(exit \(code))\n"
        } catch {
            transcript += error.localizedDescription + "\n"
        }
    }

    private func dictateAgent(_ host: RemoteHost) async {
        if voice.isListening {
            voice.stopListening()
            return
        }
        await voice.startListening(autoStopAfterPause: true, partial: { agentDraft = $0 }, finished: { text in
            agentDraft = text
            Task { await sendAgent(host) }
        })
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

    private var tvSession: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Devices") { close() }
                Spacer()
                Text("Living-room TV").font(.caption).foregroundStyle(Theme.textSecondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            TVRemotePage(url: RemoteBridge.tvRemoteURL)
        }
        .task { startTVPoll() }
        .onDisappear { tvPoll?.cancel() }
    }

    private var tvNativeSession: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button("Devices") { close() }
                    Spacer()
                    Text(tvStatus).font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(2)
                }

                HStack(spacing: 10) {
                    Text(voice.isListening ? (voice.transcript.isEmpty ? "Listening" : voice.transcript) : reply)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { Task { await dictateTV() } } label: {
                        Image(systemName: voice.isListening ? "stop.fill" : "mic.fill")
                            .frame(width: 36, height: 36)
                            .background(Theme.textPrimary, in: Circle())
                            .foregroundStyle(Theme.onPrimary)
                    }
                    .accessibilityLabel("Talk")
                    if busy {
                        Button("Stop") { Task { await stopTV() } }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Theme.surface, in: Capsule())

                if !tvOn {
                    tvButton("Turn on", prominent: true) { await powerTV(true) }
                } else {
                HStack(spacing: 8) {
                    tvButton("Power") { await powerTV(false) }
                    tvButton("TV") { await pressTV("tv") }
                    tvButton("Home") { await pressTV("home") }
                }

                HStack(spacing: 8) {
                    tvButton("Netflix") { await openTV("netflix") }
                    tvButton("Prime") { await openTV("prime") }
                    tvButton("Disney+") { await openTV("disney") }
                }

                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Color.clear.frame(maxWidth: .infinity, minHeight: 48)
                        tvButton("Up") { await pressTV("up") }
                        Color.clear.frame(maxWidth: .infinity, minHeight: 48)
                    }
                    HStack(spacing: 8) {
                        tvButton("Left") { await pressTV("left") }
                        tvButton("OK", prominent: true) { await pressTV("enter") }
                        tvButton("Right") { await pressTV("right") }
                    }
                    HStack(spacing: 8) {
                        Color.clear.frame(maxWidth: .infinity, minHeight: 48)
                        tvButton("Down") { await pressTV("down") }
                        Color.clear.frame(maxWidth: .infinity, minHeight: 48)
                    }
                }

                HStack(spacing: 8) {
                    tvButton("Return") { await pressTV("return") }
                    tvButton("Exit") { await pressTV("exit") }
                    tvButton("Home") { await pressTV("home") }
                }
                HStack(spacing: 8) {
                    tvButton("Menu") { await pressTV("menu") }
                    tvButton("Source") { await pressTV("source") }
                    tvButton("Search") { await pressTV("search") }
                }
                HStack(spacing: 8) {
                    tvButton("Rewind") { await pressTV("rewind") }
                    tvButton("Play") { await pressTV("play") }
                    tvButton("Pause") { await pressTV("pause") }
                }
                HStack(spacing: 8) {
                    tvButton("Forward") { await pressTV("forward") }
                    tvButton("Stop") { await pressTV("stop") }
                    tvButton("YouTube") { await openTV("youtube") }
                }
                HStack(spacing: 8) {
                    tvButton("Vol −") { await pressTV("voldown") }
                    tvButton("TV mute") { await pressTV("mute") }
                    tvButton("Vol +") { await pressTV("volup") }
                }

                HStack {
                    TextField("Search in the app", text: $tvSearch)
                        .textInputAutocapitalization(.never)
                        .onSubmit { Task { await typeTV() } }
                    Button("Type") { Task { await typeTV() } }
                        .disabled(tvSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(12)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                HStack(spacing: 8) {
                    tvButton("Mac / HDMI") { await hdmiTV() }
                    tvButton("Wallpaper") { await wallpaperTV(true) }
                }
                HStack(spacing: 8) {
                    tvButton(handsfreeLive ? "Stop Live" : "Start Handsfree", prominent: true) {
                        await setLiveTV(!handsfreeLive)
                    }
                    tvButton(handsfreeMuted ? "Unmute" : "Mute Handsfree") {
                        await muteTV(!handsfreeMuted)
                    }
                }

                HStack {
                    TextField("Or type a command", text: $draft)
                        .focused($focused)
                        .textInputAutocapitalization(.sentences)
                        .onSubmit { Task { await sendTV() } }
                    Button("Send") { Task { await sendTV() } }
                        .disabled(busy || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                replyText
                }
            }
            .padding(16)
        }
        .task { startTVPoll() }
        .onDisappear { tvPoll?.cancel() }
    }

    private func tvButton(_ title: String, prominent: Bool = false, action: @escaping () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            Text(title)
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(prominent ? Theme.textPrimary : Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .foregroundStyle(prominent ? Theme.onPrimary : Theme.textPrimary)
        }
        .buttonStyle(.plain)
        .disabled(busy && prominent)
    }

    private func startTVPoll() {
        tvPoll?.cancel()
        tvPoll = Task {
            while !Task.isCancelled && selected?.id == "tv" {
                await refreshTV()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    private func refreshTV() async {
        do {
            let tv = try await RemoteBridge.tvStatus()
            let hf = try await RemoteBridge.settings()
            handsfreeLive = hf["live"]?.bool ?? false
            handsfreeMuted = hf["muted"]?.bool ?? false
            tvOn = (tv["power"]?.string ?? "on") == "on"
            if !tvOn {
                tvStatus = "TV is off"
                return
            }
            let watching = tv["watching"]?.string
            let wall = tv["wallpaper"]?["visible"]?.bool ?? false
            let whereNow = (watching?.isEmpty == false) ? watching! : (wall ? "wallpaper" : "Mac HDMI")
            let live = handsfreeLive ? (handsfreeMuted ? "Handsfree muted" : "Handsfree listening") : "Handsfree idle"
            tvStatus = "\(whereNow) · \(live)"
        } catch {
            tvStatus = error.localizedDescription
        }
    }

    private func openTV(_ app: String) async {
        tvStatus = "Opening \(app)…"
        do {
            _ = try await RemoteBridge.tvOpen(app)
            await refreshTV()
        } catch {
            tvStatus = error.localizedDescription
        }
    }

    private func pressTV(_ key: String) async {
        do {
            let result = try await RemoteBridge.tvKey(key)
            tvStatus = "Pressed \(key) → \(result["key"]?.string ?? key)"
        } catch {
            tvStatus = error.localizedDescription
        }
    }

    private func typeTV() async {
        let text = tvSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        do {
            _ = try await RemoteBridge.tvKey("search")
            _ = try await RemoteBridge.tvType(text)
            tvStatus = "Typed \(text)"
        } catch {
            tvStatus = error.localizedDescription
        }
    }

    private func hdmiTV() async {
        do {
            _ = try await RemoteBridge.tvHDMI()
            await refreshTV()
        } catch {
            tvStatus = error.localizedDescription
        }
    }

    private func wallpaperTV(_ visible: Bool) async {
        do {
            _ = try await RemoteBridge.tvWallpaper(visible)
            await refreshTV()
        } catch {
            tvStatus = error.localizedDescription
        }
    }

    private func powerTV(_ on: Bool) async {
        tvStatus = on ? "Turning TV on…" : "Turning TV off…"
        do {
            _ = try await RemoteBridge.tvPower(on)
            await refreshTV()
        } catch {
            tvStatus = error.localizedDescription
        }
    }

    private func setLiveTV(_ live: Bool) async {
        do {
            _ = try await RemoteBridge.updateSettings(["live": live])
            await refreshTV()
        } catch {
            tvStatus = error.localizedDescription
        }
    }

    private func muteTV(_ muted: Bool) async {
        do {
            if muted && !handsfreeLive {
                _ = try await RemoteBridge.updateSettings(["live": true])
            }
            _ = try await RemoteBridge.muteHandsfree(muted)
            await refreshTV()
        } catch {
            tvStatus = error.localizedDescription
        }
    }

    private func dictateTV() async {
        if voice.isListening {
            voice.stopListening()
            return
        }
        await voice.startListening(autoStopAfterPause: true, partial: { draft = $0 }, finished: { text in
            draft = text
            Task { await sendTV() }
        })
    }

    private func sendTV() async {
        let line = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !busy else { return }
        draft = ""
        said = line
        reply = "Working"
        busy = true
        defer { busy = false }
        do {
            let started = try await RemoteBridge.runHandsfree(line, region: zoomRegion)
            let taskID = Int(started["task_id"]?.double ?? 0)
            if taskID > 0 { await follow(taskID) }
            await refreshTV()
        } catch {
            reply = error.localizedDescription
        }
    }

    private func stopTV() async {
        try? await RemoteBridge.stopHandsfree()
        reply = "Stopped"
        busy = false
    }
}


/// The Mac screen the phone watches: pinch zooms 1-6x, drag pans while zoomed,
/// double-tap jumps between 1x and 2.5x. Zoom state is local, so opening the
/// view always starts fit-to-screen.
/// The Mac screen the phone watches: pinch zooms 1-6x, drag pans WITHIN the
/// zoom bounds (accumulated across gestures, so every corner stays reachable),
/// double-tap zooms toward the tapped point and back out.
private struct ZoomableScreen: View {
    let image: UIImage
    @Binding var region: CGRect?
    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var basePan: CGSize = .zero

    private func clamp(_ o: CGSize, _ size: CGSize) -> CGSize {
        let maxX = max(0, (scale - 1) * size.width / 2)
        let maxY = max(0, (scale - 1) * size.height / 2)
        return CGSize(width: min(maxX, max(-maxX, o.width)),
                      height: min(maxY, max(-maxY, o.height)))
    }

    var body: some View {
        GeometryReader { geo in
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .scaleEffect(scale)
                .offset(clamp(pan, geo.size))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onChange(of: scale) { _, value in reportRegion(geo, value, pan) }
                .onChange(of: pan) { _, value in reportRegion(geo, scale, value) }
                .gesture(
                    SimultaneousGesture(
                        MagnifyGesture()
                            .onChanged { value in
                                scale = min(6, max(1, baseScale * value.magnification))
                            }
                            .onEnded { _ in
                                baseScale = scale
                                basePan = clamp(pan, geo.size)
                                if scale <= 1.01 { scale = 1; pan = .zero; basePan = .zero }
                            },
                        DragGesture()
                            .onChanged { value in
                                pan = CGSize(width: basePan.width + value.translation.width,
                                             height: basePan.height + value.translation.height)
                            }
                            .onEnded { _ in
                                if scale <= 1.01 {
                                    pan = .zero
                                    basePan = .zero
                                } else {
                                    basePan = clamp(pan, geo.size)
                                    pan = basePan
                                }
                            }
                    )
                )
                .gesture(
                    SpatialTapGesture(count: 2).onEnded { event in
                        withAnimation(.snappy) {
                            if scale > 1.05 {
                                scale = 1
                                baseScale = 1
                                pan = .zero
                                basePan = .zero
                            } else {
                                let s2: CGFloat = 2.5
                                let cx = geo.size.width / 2
                                let cy = geo.size.height / 2
                                // keep the tapped point under the finger while zooming in
                                let rel = CGSize(width: event.location.x - cx - pan.width,
                                                 height: event.location.y - cy - pan.height)
                                let factor = 1 - s2 / max(scale, 0.001)
                                pan = CGSize(width: pan.width + rel.width * factor,
                                             height: pan.height + rel.height * factor)
                                scale = s2
                                baseScale = s2
                                basePan = clamp(pan, geo.size)
                            }
                        }
                    }
                )
        }
    }

    private func reportRegion(_ geo: GeometryProxy, _ scale: CGFloat, _ pan: CGSize) {
        guard scale > 1.02 else { region = nil; return }
        let fit = min(geo.size.width / image.size.width, geo.size.height / image.size.height)
        guard fit > 0, image.size.width > 0, image.size.height > 0 else { return }
        let sw = image.size.width * fit * scale
        let sh = image.size.height * fit * scale
        let hx = geo.size.width / 2 / sw
        let hy = geo.size.height / 2 / sh
        let cx = 0.5 - pan.width / sw
        let cy = 0.5 - pan.height / sh
        region = CGRect(x: cx - hx, y: cy - hy, width: hx * 2, height: hy * 2)
    }
}

/// Loads the Mac-hosted TV remote page so layout and logos can change without a new app build.
private struct TVRemotePage: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        // Lock the layout scale so taps never turn into double-tap / pinch zoom,
        // and taps fire immediately instead of waiting out double-tap detection.
        let viewportScript = WKUserScript(source: """
            var meta = document.querySelector('meta[name=viewport]');
            if (!meta) { meta = document.createElement('meta'); meta.name = 'viewport'; document.head.appendChild(meta); }
            meta.content = 'width=device-width, initial-scale=1.0, maximum-scale=1.0, minimum-scale=1.0, user-scalable=no, viewport-fit=cover';
            """, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        cfg.userContentController.addUserScript(viewportScript)
        let view = WKWebView(frame: .zero, configuration: cfg)
        view.scrollView.minimumZoomScale = 1.0
        view.scrollView.maximumZoomScale = 1.0
        view.scrollView.bouncesZoom = false
        view.scrollView.delaysContentTouches = false
        view.isUserInteractionEnabled = true
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        // Re-assert: navigation can reset zoom bounds on some pages.
        view.scrollView.minimumZoomScale = 1.0
        view.scrollView.maximumZoomScale = 1.0
        view.scrollView.bouncesZoom = false
        if view.url?.path != url.path {
            view.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        }
    }
}
