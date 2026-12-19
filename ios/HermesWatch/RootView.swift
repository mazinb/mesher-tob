import SwiftUI

/// S2 placeholder shell. The real surfaces — push-to-talk, live transcript / agent reply,
/// quick task capture, tasks + pinned-plan glance — land in S3 (plan `hermes-watch-companion`).
struct RootView: View {
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "waveform.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(.green)
            Text("Hermes")
                .font(.headline)
        }
    }
}

#Preview {
    RootView()
}
