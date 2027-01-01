import SwiftUI
import UIKit
import AVFoundation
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
    var useArtworkGradient: Bool = false

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if useArtworkGradient, let artwork {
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

struct AirPodsVisualizerView: View {
    let bands: [Float]

    var body: some View {
        GeometryReader { geo in
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.09, green: 0.09, blue: 0.11),
                                Color(red: 0.05, green: 0.05, blue: 0.07)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                Canvas { context, size in
                    let count = max(bands.count, 1)
                    let horizontalPadding: CGFloat = 20
                    let spacing: CGFloat = 2.5
                    let totalSpacing = spacing * CGFloat(count - 1)
                    let barWidth = max(1.8, (size.width - horizontalPadding * 2 - totalSpacing) / CGFloat(count))
                    let midY = size.height / 2
                    let maxHalfHeight = size.height * 0.24

                    let peakGradient = Gradient(stops: [
                        .init(color: Color(red: 1.0, green: 0.84, blue: 0.22), location: 0.0),
                        .init(color: Color(red: 0.28, green: 0.90, blue: 0.68), location: 0.24),
                        .init(color: Color(red: 0.06, green: 0.62, blue: 1.0), location: 0.50),
                        .init(color: Color(red: 0.28, green: 0.90, blue: 0.68), location: 0.76),
                        .init(color: Color(red: 1.0, green: 0.84, blue: 0.22), location: 1.0)
                    ])

                    for i in 0..<count {
                        let level = CGFloat(max(0, min(1, bands[i])))
                        let halfH = max(2.2, level * maxHalfHeight)
                        let x = horizontalPadding + CGFloat(i) * (barWidth + spacing)
                        let rect = CGRect(
                            x: x,
                            y: midY - halfH,
                            width: barWidth,
                            height: halfH * 2
                        )
                        let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)

                        context.fill(
                            path,
                            with: .linearGradient(
                                peakGradient,
                                startPoint: CGPoint(x: x, y: midY - maxHalfHeight),
                                endPoint: CGPoint(x: x, y: midY + maxHalfHeight)
                            )
                        )
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

struct Spectrogram3DView: View {
    let history: [[Float]]

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black

                Canvas { context, size in
                    let rows = history.count
                    guard rows > 1, let cols = history.first?.count, cols > 1 else { return }

                    let padX: CGFloat = 16
                    let usableW = size.width - padX * 2
                    let baseY = size.height * 0.86
                    let depthX = usableW * 0.28
                    let depthY = size.height * 0.44
                    let freqW = usableW - depthX
                    let maxAmpH = size.height * 0.34

                    var gridPath = Path()
                    for g in 0...4 {
                        let t = CGFloat(g) / 4.0
                        let x0 = padX + depthX * t
                        let y0 = baseY - depthY * t
                        gridPath.move(to: CGPoint(x: x0, y: y0))
                        gridPath.addLine(to: CGPoint(x: x0 + freqW, y: y0))
                    }
                    context.stroke(gridPath, with: .color(.white.opacity(0.10)), lineWidth: 0.7)

                    for r in 0..<rows {
                        let rowData = history[r]
                        let depthT = CGFloat(rows - 1 - r) / CGFloat(max(rows - 1, 1))
                        let originX = padX + depthX * depthT
                        let originY = baseY - depthY * depthT

                        var fillPath = Path()
                        var strokePath = Path()
                        var maxRowAmp: Float = 0

                        fillPath.move(to: CGPoint(x: originX, y: originY))

                        for c in 0..<cols {
                            let amp = rowData[c]
                            if amp > maxRowAmp { maxRowAmp = amp }
                            let u = CGFloat(c) / CGFloat(cols - 1)
                            let x = originX + freqW * u
                            let y = originY - CGFloat(amp) * maxAmpH
                            let pt = CGPoint(x: x, y: y)

                            fillPath.addLine(to: pt)
                            if c == 0 {
                                strokePath.move(to: pt)
                            } else {
                                strokePath.addLine(to: pt)
                            }
                        }

                        fillPath.addLine(to: CGPoint(x: originX + freqW, y: originY))
                        fillPath.closeSubpath()

                        let fade = 0.25 + 0.75 * (1.0 - Double(depthT))
                        context.fill(fillPath, with: .color(Color.black.opacity(0.55)))

                        let lineColor = thermalColor(for: maxRowAmp).opacity(fade)
                        context.stroke(strokePath, with: .color(lineColor), lineWidth: r == rows - 1 ? 1.8 : 1.1)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .aspectRatio(1, contentMode: .fit)
    }

    private func thermalColor(for value: Float) -> Color {
        let v = max(0, min(1, Double(value)))
        switch v {
        case 0..<0.28:
            let t = v / 0.28
            return Color(red: 0.05, green: 0.25 + 0.65 * t, blue: 0.95)
        case 0.28..<0.56:
            let t = (v - 0.28) / 0.28
            return Color(red: 0.1 * t, green: 0.92, blue: 0.95 - 0.75 * t)
        case 0.56..<0.80:
            let t = (v - 0.56) / 0.24
            return Color(red: 0.1 + 0.9 * t, green: 0.92, blue: 0.15)
        default:
            let t = (v - 0.80) / 0.20
            return Color(red: 1.0, green: 0.85 - 0.68 * t, blue: 0.12)
        }
    }
}

struct LyricsCardView: View {
    let text: String

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.11, green: 0.09, blue: 0.15),
                            Color(red: 0.05, green: 0.05, blue: 0.08)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            ScrollView(showsIndicators: true) {
                Text(text)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineSpacing(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(18)
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var library = TrackLibraryStore()
    @StateObject private var audio = AudioEngineManager()
    @StateObject private var diagnostics = HardwareDiagnosticsManager()
    @StateObject private var extensionStore = ExtensionStore()
    @StateObject private var extensionRuntime = ExtensionRuntime()

    @State private var showImporter = false
    @State private var pendingImportAfterSheet = false
    @State private var showLibrarySheet = false
    @State private var showExtensionsSheet = false
    @State private var showDiagnosticsSheet = false
    @State private var trackForPlaylist: TrackItem?
    @State private var isDraggingSlider = false
    @State private var dragValue: TimeInterval = 0
    @State private var visualMode: ArtworkVisualMode = .artwork
    @State private var currentLyrics: String?
    @State private var showLyricsCard = false

    private let enableArtworkGradient = false

    private var hasLyrics: Bool {
        guard let currentLyrics else { return false }
        return !currentLyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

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

            VStack(spacing: 12) {
                artworkCard
                    .padding(.horizontal, 28)

                HStack(spacing: 6) {
                    ForEach(ArtworkVisualMode.allCases, id: \.rawValue) { mode in
                        Circle()
                            .fill(!showLyricsCard && visualMode == mode ? Color.white.opacity(0.85) : Color.white.opacity(0.25))
                            .frame(width: 6, height: 6)
                            .onTapGesture {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    showLyricsCard = false
                                    visualMode = mode
                                }
                            }
                    }

                    if hasLyrics {
                        Circle()
                            .fill(showLyricsCard ? Color.white.opacity(0.85) : Color.white.opacity(0.25))
                            .frame(width: 6, height: 6)
                            .onTapGesture {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    showLyricsCard = true
                                }
                            }
                    }
                }
            }

            Spacer(minLength: 18)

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
            AmbientBackgroundView(
                artwork: audio.artwork,
                useArtworkGradient: enableArtworkGradient
            )
        }
        .clipped()
        .onAppear {
            audio.resolveTrackURL = { track in
                library.fileURL(for: track)
            }
            audio.syncQueue(with: library.tracks)
            audio.setVisualMode(visualMode)
        }
        .task(id: audio.currentTrack?.id) {
            await loadLyrics(for: audio.currentTrack)
        }
        .onChange(of: visualMode) { _, newMode in
            audio.setVisualMode(newMode)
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
        .sheet(isPresented: $showExtensionsSheet) {
            ExtensionsAndDownloadsSheet(
                store: extensionStore,
                runtime: extensionRuntime,
                library: library,
                tracksDirectory: library.tracksDirectory,
                onTrackDownloaded: { _ in
                    await library.rescanSandbox(silent: false)
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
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
            if showLyricsCard, let lyrics = currentLyrics, hasLyrics {
                LyricsCardView(text: lyrics)
            } else {
                switch visualMode {
                case .artwork:
                    staticArtworkView
                case .airpodsVisualizer:
                    AirPodsVisualizerView(bands: audio.spectrumBands)
                case .spectrogram3D:
                    Spectrogram3DView(history: audio.spectrogramHistory)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(audio.isPlaying ? 0.50 : 0.25), radius: audio.isPlaying ? 26 : 12, y: 12)
        .scaleEffect(audio.isPlaying ? 1.0 : 0.86)
        .animation(.spring(response: 0.42, dampingFraction: 0.72), value: audio.isPlaying)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .gesture(
            DragGesture(minimumDistance: 24)
                .onEnded { value in
                    guard abs(value.translation.width) > abs(value.translation.height) else { return }
                    withAnimation(.easeInOut(duration: 0.25)) {
                        if value.translation.width < -24 {
                            advanceCardForward()
                        } else if value.translation.width > 24 {
                            advanceCardBackward()
                        }
                    }
                }
        )
    }

    private func advanceCardForward() {
        let modes = ArtworkVisualMode.allCases
        if showLyricsCard {
            showLyricsCard = false
            if let first = modes.first { visualMode = first }
            return
        }
        if hasLyrics, let last = modes.last, visualMode == last {
            showLyricsCard = true
            return
        }
        visualMode = visualMode.next()
    }

    private func advanceCardBackward() {
        let modes = ArtworkVisualMode.allCases
        if showLyricsCard {
            showLyricsCard = false
            if let last = modes.last { visualMode = last }
            return
        }
        if hasLyrics, let first = modes.first, visualMode == first {
            showLyricsCard = true
            return
        }
        visualMode = visualMode.previous()
    }

    private func loadLyrics(for track: TrackItem?) async {
        guard let track else {
            currentLyrics = nil
            showLyricsCard = false
            return
        }
        let url = library.fileURL(for: track)
        let asset = AVURLAsset(url: url)
        var found: String?

        if let metadata = try? await asset.load(.metadata) {
            let lyricsItems = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .iTunesMetadataLyrics)
            if let item = lyricsItems.first,
               let text = try? await item.load(.stringValue) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    found = trimmed
                }
            }
        }

        if Task.isCancelled { return }
        await MainActor.run {
            currentLyrics = found
            if !hasLyrics {
                showLyricsCard = false
            }
        }
    }

    private var staticArtworkView: some View {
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
                        }
                    }
                }
                .aspectRatio(1, contentMode: .fit)
            }
        }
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
        HStack(spacing: 0) {
            Button {
                showLibrarySheet = true
            } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.75))
                    .frame(width: 44, height: 44)
            }
            .frame(maxWidth: .infinity)
            .accessibilityLabel("Медиатека")

            Button {
                showExtensionsSheet = true
            } label: {
                ZStack {
                    if let progress = extensionRuntime.activeDownloadProgress {
                        DownloadProgressRing(
                            progress: progress,
                            size: 36,
                            lineWidth: 2.2,
                            showPercentText: false,
                            tint: .blue
                        )
                    }
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.75))
                }
                .frame(width: 44, height: 44)
            }
            .frame(maxWidth: .infinity)
            .accessibilityLabel("Загрузки")

            RoutePickerView()
                .frame(width: 34, height: 34)
                .frame(maxWidth: .infinity)

            Button {
                showDiagnosticsSheet = true
            } label: {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.75))
                    .frame(width: 44, height: 44)
            }
            .frame(maxWidth: .infinity)
            .accessibilityLabel("Диагностика")
        }
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let total = Int(max(seconds, 0))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
