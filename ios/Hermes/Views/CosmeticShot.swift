
#if DEBUG
import SwiftUI

/// Screenshot harness for the cosmetic pass: -CosmeticShot chat | chat-collapsed.
/// Draws the real Bot Chat chrome (back, title, options) over the real pinned artifact panel,
/// fed from files in the simulator's tmp folder, so no machine is needed.
enum CosmeticShot {
    static var mode: String? { UserDefaults.standard.string(forKey: "CosmeticShot") }
    static var active: Bool { mode?.hasPrefix("chat") == true }
    static let dir = "/tmp/cosmetic-shot"

    static func localText(_ path: String) -> String? {
        guard active, path.hasPrefix(dir) else { return nil }
        return try? String(contentsOfFile: path, encoding: .utf8)
    }

    @MainActor static func book() -> ArtifactBook {
        let b = ArtifactBook()
        let now = Date().timeIntervalSince1970
        let names = ["s.md", "recon-g.md", "gmail-workflows.md"]
        var arts: [Artifact] = []
        for (i, n) in names.enumerated() {
            let path = dir + "/" + n
            var a = Artifact(path: path, kind: .markdown, firstSeen: now + Double(i))
            let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            if n == "gmail-workflows.md" {
                a.versions = [ArtifactVersion(id: "v1", at: now - 900, byPhone: false, content: text),
                              ArtifactVersion(id: "v2", at: now - 600, byPhone: true, content: text),
                              ArtifactVersion(id: "v3", at: now - 300, byPhone: false, content: text),
                              ArtifactVersion(id: "v4", at: now, byPhone: false, content: text)]
            } else {
                a.versions = [ArtifactVersion(id: "v1", at: now, byPhone: false, content: text)]
            }
            a.current = text
            a.currentAt = now
            arts.append(a)
        }
        b.seedForShot(arts, selected: dir + "/gmail-workflows.md", expanded: mode != "chat-collapsed")
        return b
    }
}

extension ArtifactBook {
    func seedForShot(_ arts: [Artifact], selected: String, expanded: Bool) {
        state.artifacts = arts
        state.selected = selected
        state.expanded = expanded
    }
}

struct CosmeticChatShot: View {
    @State private var book = CosmeticShot.book()
    private let machine = Machine(saved: SavedMachine(id: UUID(), label: "Main", url: URL(string: "http://127.0.0.1:9")!))

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ArtifactPanel(book: book, source: MediaSource(machine: machine, profile: "default"),
                              merged: book.expanded,
                              leading: {
                                  Image(systemName: "chevron.left").font(.system(size: 17, weight: .semibold))
                                      .foregroundStyle(Theme.textPrimary)
                                      .frame(width: 36, height: 36)
                                      .background(Theme.surfaceRaised, in: Circle())
                              },
                              trailing: {
                                  Image(systemName: "ellipsis.circle").font(.system(size: 17, weight: .medium))
                                      .foregroundStyle(Theme.textPrimary)
                              })
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack { Spacer(); Text("Continue the Gmail workflows plan").padding(12).background(Theme.userBubble, in: RoundedRectangle(cornerRadius: 18)) }
                        Text("Working through the plan. Next ticks take S4 (meeting to calendar draft).")
                            .foregroundStyle(Theme.textPrimary)
                    }
                    .padding(16)
                }
                HStack {
                    Image(systemName: "plus").frame(width: 36, height: 36).background(Theme.surfaceRaised, in: Circle())
                    Text("Message Hermes").foregroundStyle(Theme.textTertiary)
                    Spacer()
                    Image(systemName: "mic.fill").foregroundStyle(Theme.textSecondary)
                }
                .padding(10)
                .background(Theme.surface, in: Capsule())
                .padding(12)
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(book.expanded ? .hidden : .visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Image(systemName: "chevron.left").font(.system(size: 17, weight: .semibold))
                }
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 8).fill(Color.purple).frame(width: 28, height: 28)
                        VStack(alignment: .leading, spacing: 0) {
                            Text("Hermes").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                            Text("GLM-5.3-Flash-EXL3").font(.caption2).foregroundStyle(Theme.textTertiary)
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Image(systemName: "ellipsis.circle").font(.system(size: 17, weight: .medium))
                }
            }
        }
        .tint(Theme.background == Color.clear ? .primary : Theme.textPrimary)
    }
}
#endif
