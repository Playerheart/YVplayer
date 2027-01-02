import SwiftUI
import UniformTypeIdentifiers

struct ExtensionsAndDownloadsSheet: View {
    @ObservedObject var store: ExtensionStore
    @ObservedObject var runtime: ExtensionRuntime
    let tracksDirectory: URL
    var onTrackDownloaded: ((URL) -> Void)?

    @Environment(\.dismiss) private var dismiss

    @State private var selectedTab: SheetTab = .search
    @State private var searchQuery = ""
    @State private var searchResults: [RemoteTrackCandidate] = []
    @State private var candidateForOptions: RemoteTrackCandidate?
    @State private var activeFailureInfo: DownloadFailureInfo?
    @State private var showDebugLog = false
    @State private var settingsExtension: InstalledExtension?
    @State private var verificationError: String?
    @State private var showVerificationAlert = false

    enum SheetTab: String, CaseIterable, Identifiable {
        case search = "Поиск"
        case installed = "Установленные"
        case registry = "Реестр"

        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Раздел", selection: $selectedTab) {
                    ForEach(SheetTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                if let status = runtime.activeOperationStatus {
                    activeOperationBanner(status: status)
                }

                if let previewError = runtime.previewError {
                    errorBanner(message: previewError) {
                        runtime.clearPreviewCache()
                    }
                }

                Divider()

                switch selectedTab {
                case .search:
                    searchTabView
                case .installed:
                    installedTabView
                case .registry:
                    registryTabView
                }
            }
            .navigationTitle("Загрузка и плагины")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showDebugLog = true
                    } label: {
                        Image(systemName: "doc.text.magnifyingglass")
                    }
                    .accessibilityLabel("Лог плагинов")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово") {
                        runtime.stopPreview()
                        dismiss()
                    }
                }
            }
            .sheet(item: $candidateForOptions) { candidate in
                DownloadOptionsSheet(
                    candidate: candidate,
                    store: store,
                    defaultQuality: runtime.selectedDownloadQuality,
                    defaultAutoFallback: runtime.autoFallbackEnabled
                ) { quality, preferredExtID, allowFallback in
                    runtime.selectedDownloadQuality = quality
                    runtime.autoFallbackEnabled = allowFallback
                    enqueue(
                        candidate,
                        quality: quality,
                        preferredExtensionID: preferredExtID,
                        allowFallback: allowFallback
                    )
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(item: $activeFailureInfo) { info in
                DownloadFailureDetailSheet(info: info)
                    .presentationDetents([.medium])
            }
            .sheet(isPresented: $showDebugLog) {
                ExtensionDebugLogSheet(runtime: runtime)
            }
            .sheet(item: $settingsExtension) { ext in
                ExtensionSettingsSheet(ext: ext, runtime: runtime)
                    .presentationDetents([.medium, .large])
            }
            .alert("Проверка безопасности", isPresented: $showVerificationAlert) {
                Button("ОК", role: .cancel) {}
            } message: {
                Text(verificationError ?? "Не удалось пройти проверку.")
            }
            .onDisappear {
                runtime.stopPreview()
            }
        }
    }

    // MARK: - Search Tab

    private var searchTabView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Трек, исполнитель или альбом", text: $searchQuery)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit {
                            Task { await performSearch() }
                        }
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))

                Button {
                    Task { await performSearch() }
                } label: {
                    if runtime.isSearching {
                        ProgressView()
                            .frame(width: 22, height: 22)
                    } else {
                        Text("Найти")
                            .fontWeight(.medium)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || runtime.isSearching || store.enabledDownloadExtensions.isEmpty)
            }
            .padding()

            qualityBar

            if let lastStatus = runtime.lastStatus, !runtime.isSearching {
                Text(lastStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.bottom, 6)
            }

            if store.enabledDownloadExtensions.isEmpty {
                ContentUnavailableView(
                    "Нет активных плагинов",
                    systemImage: "puzzlepiece.extension",
                    description: Text("Установите или включите хотя бы один плагин загрузки во вкладке «Установленные» или «Реестр».")
                )
            } else if searchResults.isEmpty && !runtime.isSearching {
                ContentUnavailableView(
                    "Введите запрос",
                    systemImage: "magnifyingglass",
                    description: Text("Результаты от разных плагинов автоматически объединяются в одну строку с выбором источника.")
                )
            } else {
                List {
                    ForEach(searchResults) { candidate in
                        SearchCandidateRow(
                            candidate: candidate,
                            store: store,
                            runtime: runtime,
                            onPreview: {
                                runtime.togglePreview(for: candidate, store: store)
                            },
                            onQuickDownload: {
                                enqueue(
                                    candidate,
                                    quality: runtime.selectedDownloadQuality,
                                    preferredExtensionID: nil,
                                    allowFallback: runtime.autoFallbackEnabled
                                )
                            },
                            onOpenOptions: {
                                candidateForOptions = candidate
                            },
                            onCancel: {
                                runtime.cancelDownload(for: candidate.id)
                            },
                            onShowError: { info in
                                activeFailureInfo = info
                            }
                        )
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private var qualityBar: some View {
        HStack(spacing: 12) {
            Menu {
                ForEach(DownloadQualityOption.allCases) { option in
                    Button {
                        runtime.selectedDownloadQuality = option
                    } label: {
                        HStack {
                            Text(option.title)
                            if runtime.selectedDownloadQuality == option {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Label(runtime.selectedDownloadQuality.shortTitle, systemImage: "waveform")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)

            Toggle("Автоперебор", isOn: $runtime.autoFallbackEnabled)
                .font(.caption)
                .toggleStyle(.switch)

            if runtime.queuedDownloadCount > 0 {
                Text("Очередь: \(runtime.queuedDownloadCount)")
                    .font(.caption2.monospacedDigit())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.accentColor.opacity(0.15))
                    .clipShape(Capsule())
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    // MARK: - Installed Tab

    private var installedTabView: some View {
        List {
            if store.installedExtensions.isEmpty {
                ContentUnavailableView(
                    "Плагины не установлены",
                    systemImage: "square.stack.3d.up.slash",
                    description: Text("Перейдите во вкладку «Реестр» для установки расширений.")
                )
            } else {
                ForEach(store.installedExtensions) { ext in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(ext.displayName)
                                    .font(.headline)
                                Text("v\(ext.version) • \(ext.id)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { ext.isEnabled },
                                set: { newValue in
                                    store.setEnabled(newValue, for: ext.id)
                                }
                            ))
                            .labelsHidden()
                        }

                        if !ext.description.isEmpty {
                            Text(ext.description)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        HStack(spacing: 12) {
                            Button {
                                settingsExtension = ext
                            } label: {
                                Label("Настройки", systemImage: "gearshape")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)

                            if runtime.signedSessionConfig(for: ext.id) != nil {
                                Button {
                                    Task { await verifyExtension(ext.id) }
                                } label: {
                                    Label(
                                        runtime.pendingVerificationExtensionID == ext.id ? "Подтвердить" : "Проверить сессию",
                                        systemImage: "checkmark.shield"
                                    )
                                    .font(.caption)
                                }
                                .buttonStyle(.bordered)
                                .tint(runtime.pendingVerificationExtensionID == ext.id ? .orange : .accentColor)
                            }

                            Spacer()

                            Button(role: .destructive) {
                                store.removeExtension(id: ext.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.top, 2)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    // MARK: - Registry Tab

    private var registryTabView: some View {
        List {
            if store.isLoadingRegistry {
                HStack {
                    Spacer()
                    ProgressView("Загрузка реестра...")
                    Spacer()
                }
                .padding()
            } else if store.registryExtensions.isEmpty {
                ContentUnavailableView(
                    "Реестр пуст",
                    systemImage: "externaldrive.badge.wifi",
                    description: Text("Нажмите «Обновить» для загрузки списка доступных плагинов.")
                )
            } else {
                ForEach(store.registryExtensions) { reg in
                    let installed = store.installedExtension(id: reg.id)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(reg.displayName)
                                    .font(.headline)
                                Text("v\(reg.version) • \(reg.category)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let installed {
                                if installed.version != reg.version {
                                    Button("Обновить") {
                                        Task { await store.installFromRegistry(reg) }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                } else {
                                    Text("Установлен")
                                        .font(.caption)
                                        .foregroundStyle(.green)
                                }
                            } else if reg.isSupportedOniOS {
                                Button("Установить") {
                                    Task { await store.installFromRegistry(reg) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            } else {
                                Text("Не поддерживается")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if !reg.description.isEmpty {
                            Text(reg.description)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            await store.refreshRegistry()
        }
        .task {
            if store.registryExtensions.isEmpty {
                await store.refreshRegistry()
            }
        }
    }

    // MARK: - Banners

    private func activeOperationBanner(status: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(status)
                    .font(.caption)
                    .lineLimit(1)
                Spacer()
                if let progress = runtime.activeDownloadProgress {
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if let progress = runtime.activeDownloadProgress {
                ProgressView(value: progress, total: 1.0)
                    .progressViewStyle(.linear)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemBackground))
    }

    private func errorBanner(message: String, onDismiss: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .lineLimit(2)
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.12))
    }

    // MARK: - Actions

    private func performSearch() async {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        runtime.stopPreview()
        searchResults = await runtime.search(
            query: query,
            using: store.enabledDownloadExtensions,
            store: store
        )
    }

    private func enqueue(
        _ candidate: RemoteTrackCandidate,
        quality: DownloadQualityOption,
        preferredExtensionID: String?,
        allowFallback: Bool
    ) {
        runtime.enqueueDownloads(
            [candidate],
            to: tracksDirectory,
            store: store,
            quality: quality,
            preferredExtensionID: preferredExtensionID,
            allowFallback: allowFallback
        ) { result in
            if case .success(let savedURL) = result {
                onTrackDownloaded?(savedURL)
            }
        }
    }

    private func verifyExtension(_ extensionID: String) async {
        do {
            try await runtime.startVerification(for: extensionID)
        } catch {
            verificationError = error.localizedDescription
            showVerificationAlert = true
        }
    }
}

// MARK: - Search Candidate Row

private struct SearchCandidateRow: View {
    let candidate: RemoteTrackCandidate
    @ObservedObject var store: ExtensionStore
    @ObservedObject var runtime: ExtensionRuntime

    let onPreview: () -> Void
    let onQuickDownload: () -> Void
    let onOpenOptions: () -> Void
    let onCancel: () -> Void
    let onShowError: (DownloadFailureInfo) -> Void

    private var isActiveDownload: Bool {
        runtime.isActivelyDownloading(candidateID: candidate.id)
    }

    private var isQueued: Bool {
        runtime.isQueued(candidateID: candidate.id)
    }

    private var isPreviewingThis: Bool {
        runtime.previewCandidateID == candidate.id
    }

    private var canPreview: Bool {
        guard let url = candidate.effectivePreviewURL?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !url.isEmpty
    }

    private var failureInfo: DownloadFailureInfo? {
        runtime.failureInfo(for: candidate.id)
    }

    var body: some View {
        HStack(spacing: 12) {
            artworkView

            VStack(alignment: .leading, spacing: 4) {
                Text(candidate.title)
                    .font(.body.weight(.medium))
                    .lineLimit(1)

                Text(subtitleText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(candidate.allSources) { source in
                            let label = store.installedExtension(id: source.extensionID)?.displayName ?? source.extensionID
                            Text("\(label) · \(source.qualityBadge)")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.12))
                                .foregroundStyle(Color.accentColor)
                                .clipShape(Capsule())
                        }

                        if runtime.hasLyrics(for: candidate.id) {
                            Label("Текст", systemImage: "text.quote")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.14))
                                .foregroundStyle(.green)
                                .clipShape(Capsule())
                        }
                    }
                }
            }

            Spacer(minLength: 4)

            HStack(spacing: 8) {
                if canPreview {
                    Button(action: onPreview) {
                        if isPreviewingThis && runtime.isPreviewLoading {
                            ProgressView()
                                .controlSize(.small)
                                .frame(width: 22, height: 22)
                        } else {
                            Image(systemName: (isPreviewingThis && runtime.isPreviewPlaying) ? "stop.circle.fill" : "play.circle")
                                .font(.title3)
                                .foregroundStyle(isPreviewingThis ? Color.accentColor : Color.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Предпрослушивание")
                }

                if isActiveDownload || isQueued {
                    Button(action: onCancel) {
                        ZStack {
                            if isActiveDownload, let progress = runtime.activeDownloadProgress {
                                Circle()
                                    .trim(from: 0, to: progress)
                                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                                    .frame(width: 26, height: 26)
                            } else {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Image(systemName: "stop.fill")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Отменить загрузку")
                } else {
                    if let failureInfo {
                        Button {
                            onShowError(failureInfo)
                        } label: {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.title3)
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Показать ошибку")
                    }

                    Button(action: onQuickDownload) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Выбрать источник и качество…", systemImage: "slider.horizontal.3") {
                            onOpenOptions()
                        }
                    }
                    .accessibilityLabel("Скачать")

                    Button(action: onOpenOptions) {
                        Image(systemName: "ellipsis.circle")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Выбрать источник и качество")
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var artworkView: some View {
        Group {
            if let urlStr = candidate.artworkURL, let url = URL(string: urlStr) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    default:
                        placeholderArtwork
                    }
                }
            } else {
                placeholderArtwork
            }
        }
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var placeholderArtwork: some View {
        ZStack {
            Color(.tertiarySystemFill)
            Image(systemName: "music.note")
                .foregroundStyle(.secondary)
        }
    }

    private var subtitleText: String {
        var parts = [candidate.artist]
        if !candidate.album.isEmpty {
            parts.append(candidate.album)
        }
        if candidate.duration > 0 {
            let total = Int(candidate.duration.rounded())
            parts.append(String(format: "%d:%02d", total / 60, total % 60))
        }
        return parts.joined(separator: " • ")
    }
}

// MARK: - Download Source & Quality Sheet

private struct DownloadOptionsSheet: View {
    let candidate: RemoteTrackCandidate
    @ObservedObject var store: ExtensionStore
    let onStart: (DownloadQualityOption, String?, Bool) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var selectedQuality: DownloadQualityOption
    @State private var selectedExtensionID: String
    @State private var allowFallback: Bool

    init(
        candidate: RemoteTrackCandidate,
        store: ExtensionStore,
        defaultQuality: DownloadQualityOption,
        defaultAutoFallback: Bool,
        onStart: @escaping (DownloadQualityOption, String?, Bool) -> Void
    ) {
        self.candidate = candidate
        self.store = store
        self.onStart = onStart
        _selectedQuality = State(initialValue: defaultQuality)
        _selectedExtensionID = State(initialValue: candidate.allSources.first?.extensionID ?? candidate.extensionID)
        _allowFallback = State(initialValue: defaultAutoFallback)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Трек") {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(candidate.title)
                            .font(.headline)
                        Text(candidate.artist)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        if !candidate.album.isEmpty {
                            Text(candidate.album)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Источник загрузки") {
                    ForEach(candidate.allSources) { source in
                        let name = store.installedExtension(id: source.extensionID)?.displayName ?? source.extensionID
                        Button {
                            selectedExtensionID = source.extensionID
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(name)
                                        .foregroundStyle(.primary)
                                    HStack(spacing: 6) {
                                        Text(source.qualityBadge)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        if source.hasLyrics {
                                            Text("• есть текст")
                                                .font(.caption2)
                                                .foregroundStyle(.green)
                                        }
                                        if let p = source.previewURL, !p.isEmpty {
                                            Text("• превью")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                Spacer()
                                if selectedExtensionID == source.extensionID {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                }

                Section("Качество") {
                    Picker("Качество", selection: $selectedQuality) {
                        ForEach(DownloadQualityOption.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }

                Section {
                    Toggle("Автоперебор других плагинов при сбое", isOn: $allowFallback)
                } footer: {
                    Text("Если выбранный плагин не сможет отдать трек, приложение попробует остальные источники из списка выше. Текст песни при необходимости ищется отдельным проходом по всем плагинам.")
                }
            }
            .navigationTitle("Параметры загрузки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Скачать") {
                        onStart(selectedQuality, selectedExtensionID, allowFallback)
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - Failure Detail Sheet

private struct DownloadFailureDetailSheet: View {
    let info: DownloadFailureInfo
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Причина") {
                    Text(info.formattedUserMessage)
                        .font(.body)
                }
                Section("Детали") {
                    LabeledContent("Запрошенное качество", value: info.qualityRequested.title)
                    LabeledContent("Автоперебор", value: info.autoFallbackUsed ? "Включён" : "Выключен")
                }
                if !info.technicalDetails.isEmpty {
                    Section("Техническое описание") {
                        Text(info.technicalDetails)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("Ошибка загрузки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Закрыть") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Extension Settings Sheet

private struct ExtensionSettingsSheet: View {
    let ext: InstalledExtension
    @ObservedObject var runtime: ExtensionRuntime
    @Environment(\.dismiss) private var dismiss

    @State private var customEndpoint = ""
    @State private var customApiKey = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Пользовательский сервер") {
                    TextField("Custom Endpoint URL", text: $customEndpoint)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)

                    SecureField("API Key (необязательно)", text: $customApiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                if runtime.signedSessionConfig(for: ext.id) != nil {
                    Section("Сессия") {
                        Button("Сбросить подписанную сессию", role: .destructive) {
                            Task { await runtime.clearSignedSession(for: ext.id) }
                        }
                    }
                }
            }
            .navigationTitle(ext.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        runtime.setCustomEndpoint(customEndpoint, for: ext.id)
                        runtime.setCustomEndpointApiKey(customApiKey, for: ext.id)
                        dismiss()
                    }
                }
            }
            .onAppear {
                customEndpoint = runtime.customEndpoint(for: ext.id)
                customApiKey = runtime.customEndpointApiKey(for: ext.id)
            }
        }
    }
}

// MARK: - Debug Log Sheet

private struct ExtensionDebugLogSheet: View {
    @ObservedObject var runtime: ExtensionRuntime
    @Environment(\.dismiss) private var dismiss
    @State private var savedURL: URL?
    @State private var saveError: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(runtime.debugLogEntries.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding()
            }
            .navigationTitle("Журнал плагинов")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Очистить", role: .destructive) {
                        runtime.clearDebugLog()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack {
                        Button {
                            do {
                                savedURL = try runtime.saveDebugLogToFile()
                            } catch {
                                saveError = error.localizedDescription
                            }
                        } label: {
                            Image(systemName: "square.and.arrow.down")
                        }
                        Button("Готово") { dismiss() }
                    }
                }
            }
            .alert("Лог сохранён", isPresented: Binding(
                get: { savedURL != nil },
                set: { if !$0 { savedURL = nil } }
            )) {
                Button("ОК", role: .cancel) {}
            } message: {
                Text(savedURL?.lastPathComponent ?? "")
            }
            .alert("Ошибка сохранения", isPresented: Binding(
                get: { saveError != nil },
                set: { if !$0 { saveError = nil } }
            )) {
                Button("ОК", role: .cancel) {}
            } message: {
                Text(saveError ?? "")
            }
        }
    }
}
