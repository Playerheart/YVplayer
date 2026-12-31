import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

struct PlaybackControlIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Управление воспроизведением"
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Команда")
    var commandRaw: String

    init() {
        self.commandRaw = PlaybackCommand.togglePlayPause.rawValue
    }

    init(command: PlaybackCommand) {
        self.commandRaw = command.rawValue
    }

    func perform() async throws -> some IntentResult {
        if let command = PlaybackCommand(rawValue: commandRaw) {
            command.postDarwinNotification()
        }
        return .result()
    }
}

struct OpenAppIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Открыть LosslessPlayer"
    static var openAppWhenRun: Bool = true

    init() {}

    func perform() async throws -> some IntentResult {
        return .result()
    }
}

@main
struct LosslessPlayerWidgetsBundle: WidgetBundle {
    var body: some Widget {
        LosslessPlayerLiveActivity()
    }
}

struct LosslessPlayerLiveActivity: Widget {
    private let openAppURL = URL(string: "losslessplayer://nowplaying")

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: PlaybackActivityAttributes.self) { context in
            LockScreenLiveActivityView(state: context.state)
                .widgetURL(openAppURL)
                .activityBackgroundTint(Color.black.opacity(0.86))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Button(intent: OpenAppIntent()) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Image(systemName: context.state.isPlaying ? "waveform" : "pause.fill")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.pink)
                                Text(context.state.formatBadge)
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                            }
                            Text(context.state.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(context.state.artist)
                                .font(.caption2)
                                .foregroundStyle(Color.white.opacity(0.68))
                                .lineLimit(1)
                        }
                        .padding(.leading, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(context.state.routeName)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(Color.white.opacity(0.75))
                            .lineLimit(1)
                        Text(formatSampleRate(context.state.sampleRate))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.green)
                        Text(String(format: "%.0f dB", context.state.peakDBFS))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(peakColor(context.state.peakDBFS))
                    }
                    .padding(.trailing, 4)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 10) {
                        ProgressView(value: context.state.progress)
                            .tint(.pink)

                        HStack {
                            Text(formatTime(context.state.currentTime))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Color.white.opacity(0.65))

                            Spacer()

                            HStack(spacing: 18) {
                                Button(intent: PlaybackControlIntent(command: .previousTrack)) {
                                    Image(systemName: "backward.fill")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(.white)
                                }
                                .buttonStyle(.plain)

                                Button(intent: PlaybackControlIntent(command: .skipBackward15)) {
                                    Image(systemName: "gobackward.15")
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.88))
                                }
                                .buttonStyle(.plain)

                                Button(intent: PlaybackControlIntent(command: .togglePlayPause)) {
                                    Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
                                        .font(.system(size: 20, weight: .bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 34, height: 34)
                                        .background(Color.pink.opacity(0.85), in: Circle())
                                }
                                .buttonStyle(.plain)

                                Button(intent: PlaybackControlIntent(command: .skipForward15)) {
                                    Image(systemName: "goforward.15")
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.88))
                                }
                                .buttonStyle(.plain)

                                Button(intent: PlaybackControlIntent(command: .nextTrack)) {
                                    Image(systemName: "forward.fill")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(.white)
                                }
                                .buttonStyle(.plain)
                            }

                            Spacer()

                            Text("-" + formatTime(max(context.state.duration - context.state.currentTime, 0)))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Color.white.opacity(0.65))
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 2)
                }
            } compactLeading: {
                Image(systemName: context.state.isPlaying ? "waveform" : "pause.fill")
                    .foregroundStyle(.pink)
                    .font(.caption.weight(.bold))
            } compactTrailing: {
                Text(context.state.formatBadge == "—" ? formatTime(context.state.currentTime) : context.state.formatBadge)
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
            } minimal: {
                Image(systemName: context.state.isPlaying ? "waveform" : "music.note")
                    .foregroundStyle(.pink)
            }
            .widgetURL(openAppURL)
        }
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let total = Int(max(seconds, 0))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func formatSampleRate(_ rate: Double) -> String {
        guard rate > 0 else { return "—" }
        return String(format: "%.1f kHz", rate / 1000.0)
    }

    private func peakColor(_ db: Float) -> Color {
        if db > -1.0 { return .red }
        if db > -6.0 { return .yellow }
        return .white.opacity(0.75)
    }
}

struct LockScreenLiveActivityView: View {
    let state: PlaybackActivityAttributes.ContentState

    var body: some View {
        VStack(spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                Button(intent: OpenAppIntent()) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color.pink.opacity(0.55), Color.purple.opacity(0.45)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                        Image(systemName: state.isPlaying ? "waveform" : "music.note")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 2) {
                    Text(state.title)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(state.artist)
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.70))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(state.formatBadge)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                        Text(state.routeName)
                            .font(.caption2)
                            .foregroundStyle(Color.white.opacity(0.65))
                            .lineLimit(1)
                        if state.sampleRate > 0 {
                            Text(String(format: "%.1f kHz", state.sampleRate / 1000.0))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.green)
                        }
                    }
                }

                Spacer()

                Text(String(format: "%.0f dB", state.peakDBFS))
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(state.peakDBFS > -1.0 ? .red : .white.opacity(0.75))
            }

            VStack(spacing: 6) {
                ProgressView(value: state.progress)
                    .tint(.pink)

                HStack {
                    Text(formatTime(state.currentTime))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Color.white.opacity(0.65))

                    Spacer()

                    HStack(spacing: 22) {
                        Button(intent: PlaybackControlIntent(command: .previousTrack)) {
                            Image(systemName: "backward.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)

                        Button(intent: PlaybackControlIntent(command: .skipBackward15)) {
                            Image(systemName: "gobackward.15")
                                .font(.system(size: 16))
                                .foregroundStyle(.white.opacity(0.88))
                        }
                        .buttonStyle(.plain)

                        Button(intent: PlaybackControlIntent(command: .togglePlayPause)) {
                            Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 20, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .background(Color.pink.opacity(0.88), in: Circle())
                        }
                        .buttonStyle(.plain)

                        Button(intent: PlaybackControlIntent(command: .skipForward15)) {
                            Image(systemName: "goforward.15")
                                .font(.system(size: 16))
                                .foregroundStyle(.white.opacity(0.88))
                        }
                        .buttonStyle(.plain)

                        Button(intent: PlaybackControlIntent(command: .nextTrack)) {
                            Image(systemName: "forward.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer()

                    Text("-" + formatTime(max(state.duration - state.currentTime, 0)))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Color.white.opacity(0.65))
                }
            }
        }
        .padding(14)
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let total = Int(max(seconds, 0))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
