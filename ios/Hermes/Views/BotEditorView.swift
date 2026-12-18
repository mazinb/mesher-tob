import SwiftUI
import PhotosUI

/// Everything about one bot: look, identity, SOUL, model, skills, memory and
/// routines. Saves through `profiles.configure` / `profiles.set_asset` / `pet.*`,
/// the same calls the Webapp's bot editor makes.
struct BotEditorView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let bot: Bot

    @State private var title = ""
    @State private var description = ""
    @State private var soul = ""
    @State private var shape: AvatarShape = .circle
    @State private var color: String = AvatarRGB.swatches[8]
    @State private var loaded = false
    @State private var saving = false
    @State private var error: String?
    @State private var photoItem: PhotosPickerItem?
    @State private var showPortrait = false
    @State private var showPets = false
    @State private var showModels = false
    @State private var showRoutines = false

    private var machine: Machine? { store.machine(bot.machineID) }
    private var current: Bot { store.bot(bot) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 14) {
                        BotAvatar(bot: current, size: 96)
                        HStack(spacing: 10) {
                            PhotosPicker(selection: $photoItem, matching: .images) {
                                chip("Photo", "photo")
                            }
                            Button { showPortrait = true } label: { chip("AI portrait", "wand.and.stars") }
                            Button { showPets = true } label: { chip("Pet", "pawprint") }
                        }
                        .buttonStyle(.plain)
                        AvatarStylePicker(shape: shape, color: color) { sh, c in Task { await useFace(sh, c) } }
                        Text("Picking a shape or colour replaces any photo or pet.")
                            .font(.caption2).foregroundStyle(Theme.textTertiary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }

                Section("About") {
                    LabeledContent("Handle", value: "@\(bot.name)")
                    TextField("Title (e.g. Research analyst)", text: $title)
                    TextField("What this bot is for", text: $description, axis: .vertical).lineLimit(2...4)
                }

                Section {
                    TextEditor(text: $soul)
                        .font(.system(.footnote, design: .monospaced))
                        .frame(minHeight: 160)
                        .scrollContentBackground(.hidden)
                } header: {
                    Text("Personality (SOUL.md)")
                } footer: {
                    Text("Who the bot is and how it speaks. It applies to every new turn.")
                }

                Section("Brains") {
                    Button { showModels = true } label: {
                        LabeledContent("Model") {
                            Text(current.model ?? "Profile default").foregroundStyle(Theme.textSecondary)
                        }
                    }
                    NavigationLink { SkillsView(bot: current) } label: { Label("Skills", systemImage: "puzzlepiece.extension") }
                    NavigationLink { MemoryView(bot: current) } label: { Label("Memory", systemImage: "brain") }
                    Button { showRoutines = true } label: { Label("Routines", systemImage: "clock.arrow.circlepath") }
                }

                if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
            }
            .listRowBackground(Theme.surface)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle(current.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { Task { await save() } } label: {
                        if saving { ProgressView() } else { Text("Save").fontWeight(.semibold) }
                    }
                    .disabled(!loaded || saving)
                }
            }
            .sheet(isPresented: $showPortrait) { PortraitSheet(bot: current) }
            .sheet(isPresented: $showPets) { PetPickerSheet(bot: current) }
            .sheet(isPresented: $showModels) { ModelPickerSheet(bot: current) }
            .sheet(isPresented: $showRoutines) { RoutinesView(bot: current) }
        }
        .tint(Theme.textPrimary)
        .presentationBackground(Theme.background)
        .task { await load() }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                defer { photoItem = nil }
                guard let data = try? await item.loadTransferable(type: Data.self),
                      let img = UIImage(data: data)?.squareCropped(to: 512),
                      let jpeg = img.jpegData(compressionQuality: 0.88) else { return }
                do { try await machine?.setAvatar(current, jpeg: jpeg); Haptics.success() }
                catch { self.error = error.localizedDescription }
            }
        }
    }

    private func chip(_ t: String, _ icon: String) -> some View {
        Label(t, systemImage: icon)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 12).frame(height: 32)
            .overlay(Capsule().stroke(Theme.strokeStrong))
            .foregroundStyle(Theme.textPrimary)
    }

    private func load() async {
        guard let machine, !loaded else { return }
        title = current.title
        shape = current.shape
        color = current.colorHex.flatMap { AvatarRGB($0) != nil ? $0 : nil }
            ?? AvatarRGB.swatches[Int(avatarNameHash(current.name) % 12)]
        do {
            let d = try await machine.describe(current)
            description = d["description"]?.string ?? current.description
            soul = d["soul"]?.string ?? ""
            loaded = true
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func save() async {
        guard let machine else { return }
        saving = true
        defer { saving = false }
        do {
            try await machine.configure(current, ["description": description, "soul": soul])
            if title != current.title { try await machine.saveBotMeta(current.name, ["title": title]) }
            Haptics.success()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func useFace(_ sh: AvatarShape, _ c: String) async {
        guard let machine else { return }
        shape = sh
        color = c
        do {
            try await machine.setLook(current, shape: sh, color: c)
            Haptics.tap()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - AI portrait

private struct PortraitSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let bot: Bot
    @State private var prompt = ""
    @State private var image: UIImage?
    @State private var data: Data?
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("A friendly owl librarian, soft studio light", text: $prompt, axis: .vertical).lineLimit(2...4)
                    Button { Task { await generate() } } label: {
                        HStack { Text(image == nil ? "Generate" : "Try again"); Spacer(); if busy { ProgressView() } }
                    }
                    .disabled(prompt.isEmpty || busy)
                } footer: {
                    Text("Uses the image generator configured on \(store.machine(bot.machineID)?.label ?? "your machine").")
                }
                if let image {
                    Section {
                        Image(uiImage: image).resizable().scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
                if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
            }
            .listRowBackground(Theme.surface)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("AI portrait")
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Use") { Task { await use() } }.fontWeight(.semibold).disabled(data == nil || busy)
                }
            }
        }
        .tint(Theme.textPrimary)
        .presentationBackground(Theme.background)
        .onAppear { if prompt.isEmpty { prompt = "Portrait avatar of \(bot.displayName)\(bot.title.isEmpty ? "" : ", \(bot.title)"), friendly, simple background" } }
    }

    private func generate() async {
        guard let m = store.machine(bot.machineID) else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            let jpeg = try await m.generatePortrait(prompt: prompt)
            data = UIImage(data: jpeg)?.squareCropped(to: 512)?.jpegData(compressionQuality: 0.88) ?? jpeg
            image = data.flatMap(UIImage.init(data:))
        } catch { self.error = error.localizedDescription }
    }

    private func use() async {
        guard let m = store.machine(bot.machineID), let data else { return }
        busy = true
        defer { busy = false }
        do { try await m.setAvatar(bot, jpeg: data); Haptics.success(); dismiss() }
        catch { self.error = error.localizedDescription }
    }
}

// MARK: - Pets

private struct PetPickerSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let bot: Bot
    @State private var pets: [PetInfo] = []
    @State private var active = ""
    @State private var query = ""
    @State private var thumbs: [String: UIImage] = [:]
    @State private var loading: Set<String> = []
    @State private var busy: String?
    @State private var error: String?

    private var machine: Machine? { store.machine(bot.machineID) }
    private var filtered: [PetInfo] {
        let list = query.isEmpty ? pets : pets.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.slug.contains(query.lowercased()) }
        return Array(list.sorted { ($0.installed ? 0 : 1) < ($1.installed ? 0 : 1) }.prefix(300))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger).padding() }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 12)], spacing: 14) {
                    ForEach(filtered) { p in
                        Button { Task { await pick(p) } } label: {
                            VStack(spacing: 6) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.surface)
                                    if let img = thumbs[p.slug] {
                                        Image(uiImage: img).resizable().interpolation(.none).scaledToFit().padding(10)
                                    } else {
                                        Image(systemName: "pawprint").foregroundStyle(Theme.textTertiary)
                                    }
                                    if busy == p.slug { ProgressView() }
                                }
                                .frame(width: 84, height: 84)
                                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(active == p.slug ? Theme.textPrimary : .clear, lineWidth: 2))
                                Text(p.name).font(.caption2).foregroundStyle(Theme.textSecondary).lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                        .task { await loadThumb(p) }
                    }
                }
                .padding(16)
            }
            .searchable(text: $query, prompt: "Search pets")
            .background(Theme.background)
            .navigationTitle("Pick a pet")
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    if !active.isEmpty {
                        Button("Remove pet") { Task { try? await machine?.selectPet(nil, bot: bot); active = "" } }
                    }
                }
            }
        }
        .tint(Theme.textPrimary)
        .presentationBackground(Theme.background)
        .task {
            do {
                let g = try await machine?.petGallery(for: bot)
                pets = g?.pets ?? []
                active = g?.active ?? ""
            } catch { self.error = error.localizedDescription }
            await preloadThumbs()
        }
    }

    /// Pull the gallery's art in as soon as the list lands, in small parallel batches, so cells
    /// render the actual pets instead of sitting on the pawprint placeholder until scrolled to.
    private func preloadThumbs() async {
        let due = filtered.prefix(48).filter { thumbs[$0.slug] == nil }
        for start in stride(from: 0, to: due.count, by: 6) {
            await withTaskGroup(of: Void.self) { group in
                for p in due[start..<min(start + 6, due.count)] {
                    group.addTask { await loadThumb(p) }
                }
            }
        }
    }

    private func loadThumb(_ p: PetInfo) async {
        guard thumbs[p.slug] == nil, !loading.contains(p.slug) else { return }
        loading.insert(p.slug)
        defer { loading.remove(p.slug) }
        guard let img = await machine?.petThumb(p.slug, bot: bot) else { return }
        thumbs[p.slug] = img
    }

    private func pick(_ p: PetInfo) async {
        busy = p.slug
        defer { busy = nil }
        do {
            if bot.hasAvatar { try await machine?.setAvatar(bot, jpeg: nil) }
            try await machine?.selectPet(p.slug, bot: bot)
            active = p.slug
            Haptics.success()
        } catch { self.error = error.localizedDescription }
    }
}

// MARK: - Skills

struct SkillsView: View {
    @Environment(AppStore.self) private var store
    let bot: Bot
    @State private var skills: [SkillInfo] = []
    @State private var hubQuery = ""
    @State private var hits: [SkillInfo] = []
    @State private var installing: String?
    @State private var loading = true
    @State private var error: String?

    private var machine: Machine? { store.machine(bot.machineID) }

    var body: some View {
        List {
            Section {
                HStack {
                    TextField("Search the Skills Hub", text: $hubQuery)
                        .textInputAutocapitalization(.never)
                        .onSubmit { Task { await search() } }
                    Button("Search") { Task { await search() } }.disabled(hubQuery.isEmpty)
                }
                ForEach(hits) { h in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(h.name)
                            if !h.description.isEmpty { Text(h.description).font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(2) }
                        }
                        Spacer()
                        if installing == h.name { ProgressView() }
                        else if skills.contains(where: { $0.name == h.name }) { Image(systemName: "checkmark").foregroundStyle(Theme.success) }
                        else { Button("Install") { Task { await install(h.name) } }.buttonStyle(.bordered) }
                    }
                }
            } header: { Text("Add skills") }

            Section {
                if loading { ProgressView() }
                ForEach($skills) { $s in
                    Toggle(s.name, isOn: $s.enabled)
                        .tint(Theme.success)
                        .onChange(of: s.enabled) { _, _ in Task { await saveToggles() } }
                }
            } header: {
                Text("Installed (\(skills.count))")
            } footer: {
                Text("Turned-off skills stay installed but \(bot.displayName) won't use them.")
            }
            if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
        }
        .listRowBackground(Theme.surface)
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Skills")
        .workspaceBar()
        .task { await load() }
    }

    private func load() async {
        defer { loading = false }
        do { skills = try await machine?.installedSkills(for: bot) ?? [] }
        catch { self.error = error.localizedDescription }
    }

    private func saveToggles() async {
        guard let machine else { return }
        do { try await machine.configure(bot, ["disabled_skills": skills.filter { !$0.enabled }.map(\.name)]) }
        catch { self.error = error.localizedDescription }
    }

    private func search() async {
        do { hits = try await machine?.searchSkillHub(hubQuery, bot: bot) ?? [] }
        catch { self.error = error.localizedDescription }
    }

    private func install(_ name: String) async {
        installing = name
        defer { installing = nil }
        do { try await machine?.installSkill(name, bot: bot); await load(); Haptics.success() }
        catch { self.error = error.localizedDescription }
    }
}

// MARK: - Memory

struct MemoryView: View {
    @Environment(AppStore.self) private var store
    let bot: Bot
    @State private var file = "MEMORY.md"
    @State private var texts: [String: String] = [:]
    @State private var original: [String: String] = [:]
    @State private var loading = true
    @State private var saving = false
    @State private var error: String?

    private var machine: Machine? { store.machine(bot.machineID) }
    private var dirty: Bool { texts[file] != original[file] }

    var body: some View {
        VStack(spacing: 10) {
            Picker("File", selection: $file) {
                Text("What it knows").tag("MEMORY.md")
                Text("About you").tag("USER.md")
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)

            ZStack {
                TextEditor(text: Binding(get: { texts[file] ?? "" }, set: { texts[file] = $0 }))
                    .font(.system(.footnote, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(10)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                if loading { ProgressView() }
                if !loading && (texts[file] ?? "").isEmpty {
                    Text("Nothing remembered here yet.").font(.footnote).foregroundStyle(Theme.textTertiary)
                        .allowsHitTesting(false)
                }
            }
            .padding(.horizontal)

            if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger).padding(.horizontal) }
            Text(file == "MEMORY.md" ? "Notes \(bot.displayName) has saved about its work and environment."
                                     : "What \(bot.displayName) has learned about you.")
                .font(.caption).foregroundStyle(Theme.textTertiary)
        }
        .padding(.vertical)
        .background(Theme.background)
        .navigationTitle("Memory")
        .workspaceBar()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { Task { await save() } } label: {
                    if saving { ProgressView() } else { Text("Save").fontWeight(.semibold) }
                }
                .disabled(!dirty || saving)
            }
        }
        .task { await load() }
    }

    private func load() async {
        guard let machine else { return }
        defer { loading = false }
        for f in ["MEMORY.md", "USER.md"] {
            do {
                let t = try await machine.readMemory(f, bot: bot)
                texts[f] = t; original[f] = t
            } catch { self.error = error.localizedDescription }
        }
    }

    private func save() async {
        guard let machine else { return }
        saving = true
        defer { saving = false }
        do {
            try await machine.writeMemory(file, text: texts[file] ?? "", bot: bot)
            original[file] = texts[file]
            Haptics.success()
        } catch { self.error = error.localizedDescription }
    }
}

extension UIImage {
    func squareCropped(to side: CGFloat) -> UIImage? {
        let s = min(size.width, size.height)
        let origin = CGPoint(x: (size.width - s) / 2, y: (size.height - s) / 2)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side))
        return renderer.image { _ in
            draw(in: CGRect(x: -origin.x * side / s, y: -origin.y * side / s,
                            width: size.width * side / s, height: size.height * side / s))
        }
    }
}
