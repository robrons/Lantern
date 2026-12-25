import AVFoundation
import AVKit
import SwiftUI

@main
struct ContinuityCheck: App {
    var body: some Scene {
        WindowGroup {
            if CommandLine.arguments.contains("--remote") {
                RemoteCheck().ignoresSafeArea().preferredColorScheme(.dark)
            } else {
                CheckScreen()
            }
        }
    }
}

struct CheckScreen: View {
    @StateObject private var mic = MicProbe()
    @Environment(\.scenePhase) private var phase

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.04, green: 0.16, blue: 0.21), .black],
                           startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 30) {
                HStack {
                    Text("Mic Check").font(.largeTitle.bold())
                    Spacer()
                    Label(mic.available ? "iPhone mic available" : "No Continuity mic",
                          systemImage: mic.available ? "checkmark.circle.fill" : "iphone")
                        .foregroundStyle(mic.available ? Color.mint : .white.opacity(0.75))
                }
                Text("Click once, speak, then try again with your iPhone locked.")
                    .font(.title3)
                Button(action: mic.click) {
                    HStack {
                        Image(systemName: mic.listening ? "waveform" : "magnifyingglass")
                        Text(mic.busy ? "Stop test" : "Search or enter website")
                        Spacer()
                    }.padding(.vertical, 12)
                }
                .padding(.vertical, 12)
                ProgressView(value: mic.level).tint(.mint).accessibilityLabel("Microphone level")
                Text(mic.status).font(.headline).foregroundStyle(.mint)
                    .lineLimit(1).minimumScaleFactor(0.7)
                Divider()
                Text("Recent activity").font(.headline)
                VStack(alignment: .leading, spacing: 8) {
                    let recent = Array(mic.history.suffix(5).reversed())
                    ForEach(0..<5, id: \.self) { i in
                        Text(i < recent.count ? recent[i] : " ")
                            .font(.system(size: 30, design: .monospaced)).lineLimit(1)
                            .foregroundStyle(.white.opacity(i == 0 ? 1 : 0.7))
                    }
                }
                Text("Direct means the mic worked without setup. Only test events are saved on this TV.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .frame(maxWidth: 1460)
        }
        .preferredColorScheme(.dark)
        .continuityDevicePicker(isPresented: $mic.showPicker) { mic.pickerResult($0) }
        .onChange(of: phase, initial: true) { _, next in mic.scene(next) }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: RunLoop.main)) { _ in mic.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: RunLoop.main)) { _ in mic.interrupt() }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in mic.refresh() }
    }
}
