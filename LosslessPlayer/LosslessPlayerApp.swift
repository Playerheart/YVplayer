import SwiftUI
import UIKit
import AVKit
import MediaPlayer
import UniformTypeIdentifiers

@main
struct LosslessPlayerApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}

struct DocumentPickerView: UIViewControllerRepresentable {
    let contentTypes: [UTType]
    let onPick: ([URL]) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: true)
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        let onCancel: () -> Void

        init(onPick: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

struct RoutePickerView: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.activeTintColor = .white
        picker.tintColor = UIColor.white.withAlphaComponent(0.75)
        picker.prioritizesVideoDevices = false
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

struct SystemVolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let volumeView = MPVolumeView(frame: .zero)
        volumeView.showsVolumeSlider = true
        volumeView.tintColor = .white
        for subview in volumeView.subviews {
            if let slider = subview as? UISlider {
                slider.minimumTrackTintColor = .white
                slider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.28)
            }
        }
        return volumeView
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

struct AmbientBackgroundView: View {
    let artwork: UIImage?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let artwork {
                    Image(uiImage: artwork)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .blur(radius: 75)
                        .scaleEffect(1.3)
                        .overlay(Color.black.opacity(0.40))
                } else {
                    LinearGradient(
                        colors: [
                            Color(red: 0.22, green: 0.12, blue: 0.30),
                            Color(red: 0.08, green: 0.08, blue: 0.13),
                            Color.black
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .animation(.easeInOut(duration: 0.45), value: artwork)
        }
        .ignoresSafeArea()
    }
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var library = TrackLibraryStore()
    @StateObject private var audio = AudioEngineManager()
    @StateObject private var diagnostics = HardwareDiagnosticsManager()

    @State private var showImporter = false
    @State private var pendingImportAfterSheet = false
    @State private var showLibrarySheet = false
    @State private var showDiagnosticsSheet = false
    @State private var trackForPlaylist: TrackItem?
    @State private var isDraggingSlider = false
    @State private var dragValue: TimeInterval = 0

    private var importContentTypes: [UTType] {
        var types: [UTType] = [.audio]
        for ext in ["flac", "m4a", "wav", "alac", "mp3", "aiff", "aif", "aac", "caf"] {
            if let type = UTType(filenameExtension: ext) {
                types.append(type)
            }
        }
        return types
    }

    var body: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(Color.white.opacity(0.32))
                .frame(width: 38, height: 5)
                .padding(.top, 10)
                .padding(.bottom, 18)

            Spacer(minLength: 8)

            artworkCard
                .padding(.horizontal, 28)

            Spacer(minLength: 24)

            VStack(spacing: 22) {
                trackHeader
                progressSection
                transportControls
                volumeSection
                bottomBar
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 22)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            AmbientBackgroundView(artwork: audio.artwork)
        }
        .clipped()
        .onAppear {
            audio.resolveTrackURL = { track in
                library.fileURL(for: track)
            }
            audio.syncQueue(with: library.tracks)
        }
        .onChange(of: library.tracks) { _, updatedTracks in
            audio.syncQueue(with: updatedTracks)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                Task {
                    await library.rescanSandbox(silent: true)
                }
            }
        }
        .sheet(isPresented: $showImporter) {
            DocumentPickerView(
                contentTypes: importContentTypes,
                onPick: { urls in
                    showImporter = false
                    guard !urls.isEmpty else { return }
                    Task {
                        let added = await library.importTracks(from: urls)
                        await MainActor.run {
                            audio.syncQueue(with: library.tracks)
                            if audio.currentTrack == nil, let first = added.first {
                                audio.playTrack(first, in: library.tracks, contextTitle: "Все треки")
                            }
                        }
                    }
                },
                onCancel: {
                    showImporter = false
                }
            )
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showLibrarySheet, onDismiss: {
            if pendingImportAfterSheet {
                pendingImportAfterSheet = false
                showImporter = true
            }
        }) {
            LibrarySheet(
                library: library,
                audio: audio,
                onImportTap: {
                    pendingImportAfterSheet = true
                    showLibrarySheet = false
                }
            )
        }
        .sheet(item: $trackForPlaylist) { track in
            AddToPlaylistSheet(library: library, track: track)
        }
        .sheet(isPresented: $showDiagnosticsSheet) {
            DiagnosticsSheet(audio: audio, diagnostics: diagnostics)
        }
    }

    private var artworkCard: some View {
        Group {
            if let artwork = audio.artwork {
                Image(uiImage: artwork)
                    .resizable()
                    .aspectRatio(1, contentMode: .fit)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color(red: 0.16, green: 0.10, blue: 0.26), Color(red: 0.06, green: 0.05, blue: 0.10)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )

                    if let appIcon = UIImage(named: "AppIcon") {
                        Image(uiImage: appIcon)
                            .resizable()
                            .aspectRatio(1, contentMode: .fit)
                    } else {
                        VStack(spacing: 16) {
                            Image(systemName: "waveform.circle.fill")
                                .font(.system(size: 74, weight: .thin))
                                .foregroundStyle(
                                    LinearGradient(
                                        colors: [.pink, .purple, .cyan],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                            Text("LOSSLESS ROUTE")
                                .font(.caption.weight(.bold).monospaced())
                                .foregroundStyle(.white.opacity(0.45))
                                .tracking(3)
                            Text("5 GHz • CoreAudio Engine")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.green.opacity(0.65))
                        }
                    }
                }
                .aspectRatio(1, contentMode: .fit)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(audio.isPlaying ? 0.50 : 0.25), radius: audio.isPlaying ? 26 : 12, y: 12)
        .scaleEffect(audio.isPlaying ? 1.0 : 0.86)
        .animation(.spring(response: 0.42, dampingFraction: 0.72), value: audio.isPlaying)
    }

    private var trackHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(audio.trackTitle)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Text(audio.trackArtist)
                    .font(.title3.weight(.regular))
                    .foregroundStyle(Color.white.opacity(0.68))
                    .lineLimit(1)

                if let error = audio.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red.opacity(0.95))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let importMessage = library.lastImportMessage {
                    Text(importMessage)
                        .font(.caption)
                        .foregroundStyle(importMessage.contains("Ошибка") ? Color.red.opacity(0.95) : Color.white.opacity(0.75))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer()

            Button {
                if let current = audio.currentTrack {
                    trackForPlaylist = current
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white.opacity(audio.currentTrack == nil ? 0.4 : 1.0))
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(audio.currentTrack == nil ? 0.10 : 0.18), in: Circle())
            }
            .disabled(audio.currentTrack == nil)
            .accessibilityLabel("Добавить в плейлист")
        }
    }

    private var progressSection: some View {
        VStack(spacing: 8) {
            Slider(
                value: Binding(
                    get: { isDraggingSlider ? dragValue : audio.currentTime },
                    set: { dragValue = $0 }
                ),
                in: 0...max(audio.duration, 1),
                onEditingChanged: { editing in
                    isDraggingSlider = editing
                    if !editing {
                        audio.seek(to: dragValue)
                    }
                }
            )
            .tint(.white)
            .disabled(audio.duration == 0)

            HStack {
                Text(formatTime(isDraggingSlider ? dragValue : audio.currentTime))
                Spacer()
                if audio.formatBadge != "—" {
                    HStack(spacing: 4) {
                        Image(systemName: "waveform")
                            .font(.system(size: 9))
                        Text(audio.formatBadge)
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                }
                Spacer()
                Text("-" + formatTime(max(audio.duration - (isDraggingSlider ? dragValue : audio.currentTime), 0)))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(Color.white.opacity(0.60))
        }
    }

    private var transportControls: some View {
        HStack(spacing: 28) {
            Button {
                audio.toggleRepeatMode()
            } label: {
                Image(systemName: audio.repeatMode.iconName)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(audio.repeatMode == .off ? Color.white.opacity(0.45) : Color.pink)
                    .frame(width: 36, height: 36)
                    .background(
                        audio.repeatMode == .off ? Color.clear : Color.white.opacity(0.12),
                        in: Circle()
                    )
            }
            .accessibilityLabel(audio.repeatMode.label)

            Button {
                audio.playPrevious()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(.white)
            }
            .disabled(library.tracks.isEmpty && audio.currentTrack == nil)

            Button {
                audio.togglePlayback()
            } label: {
                Image(systemName: audio.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 46))
                    .foregroundStyle(.white)
                    .frame(width: 56, height: 56)
            }
            .disabled(audio.duration == 0)

            Button {
                audio.playNext(automatic: false)
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(.white)
            }
            .disabled(library.tracks.isEmpty && audio.currentTrack == nil)

            Button {
                audio.toggleShuffle()
            } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(
                        audio.repeatMode == .one
                            ? Color.white.opacity(0.22)
                            : (audio.isShuffleEnabled ? Color.pink : Color.white.opacity(0.45))
                    )
                    .frame(width: 36, height: 36)
                    .background(
                        audio.isShuffleEnabled && audio.repeatMode != .one ? Color.white.opacity(0.12) : Color.clear,
                        in: Circle()
                    )
            }
            .disabled(audio.repeatMode == .one)
            .accessibilityLabel("Перемешивание")
        }
        .padding(.vertical, 4)
    }

    private var volumeSection: some View {
        HStack(spacing: 12) {
            Image(systemName: "speaker.fill")
                .font(.caption)
                .foregroundStyle(Color.white.opacity(0.60))

            SystemVolumeSlider()
                .frame(height: 28)

            Image(systemName: "speaker.wave.3.fill")
                .font(.caption)
                .foregroundStyle(Color.white.opacity(0.60))
        }
    }

    private var bottomBar: some View {
        HStack {
            Button {
                showLibrarySheet = true
            } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.75))
                    .frame(width: 44, height: 44)
            }

            Spacer()

            VStack(spacing: 2) {
                RoutePickerView()
                    .frame(width: 34, height: 34)
                Text(audio.routeName)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.white.opacity(0.68))
                    .lineLimit(1)
            }

            Spacer()

            Button {
                showDiagnosticsSheet = true
            } label: {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.75))
                    .frame(width: 44, height: 44)
            }
        }
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let total = Int(max(seconds, 0))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
