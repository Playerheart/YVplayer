import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ExtensionsAndDownloadsSheet: View {
    @ObservedObject var store: ExtensionStore
    @ObservedObject var runtime: ExtensionRuntime
    let tracksDirectory: URL
    let onTrackDownloaded: (URL) async -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var selectedTab: SheetTab = .search
    @State private var searchQuery = ""
    @State private var searchResults: [RemoteTrackCandidate] = []
    @State private var showFileImporter = false
    @State private var showRegistrySettings = false
    @State private var localAlertMessage: String?
    @State private var isVerifying = false

    @State private var editingSettingsExtension: InstalledExtension?
    @State private var draftEndpoint = ""
    @State private var draftApiKey = ""

    private enum SheetTab: String, CaseIterable, Identifiable {
        case search = "Поиск"
        case installed = "Установленные"
        case registry = "Реестр"

        var id: String { rawValue }
    }

    private var importContentTypes: [UTType] {
        var types: [UTType] = [.zip, .data]
        if let sflx = UTType(filenameExtension: "sflx") {
            types.insert(sflx, at: 0)
        }
        return types
    }

    private var supportedRegistryExtensions: [RegistryExtension] {
        store.registryExtensions.filter { $0.isSupportedOniOS }
    }

    private var unsupportedRegistryExtensions: [RegistryExtension] {
        store.registryExtensions.filter { !$0.isSupportedOniOS }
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
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 10)

                if let extID = runtime.pendingVerificationExtensionID {
                    verificationBanner(for: extID)
                }

                if let operation = runtime.activeOperationStatus {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text(operation)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                } else if let status = activeStatusBanner {
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }

                Divider()

                switch selectedTab {
                case .search:
                    searchSection
                case .installed:
                    installedSection
                case .registry:
                    registrySection
                }
            }
            .navigationTitle("Загрузки и плагины")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Закрыть") {
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showFileImporter = true
                    } label: {
                        Image(systemName: "doc.badge.plus")
                    }
                    .accessibilityLabel("Импорт .sflx")

                    Button {
                        showRegistrySettings = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .accessibilityLabel("Настройки реестра")
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: importContentTypes,
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    Task {
                        await store.importLocalArchive(from: url)
                    }
                case .failure(let error):
                    localAlertMessage = error.localizedDescription
                }
            }
            .sheet(isPresented: $showRegistrySettings) {
                registrySettingsSheet
            }
            .sheet(item: $editingSettingsExtension) { ext in
                extensionSettingsSheet(for: ext)
            }
            .alert(
                "Загрузки и плагины",
                isPresented: Binding(
                    get: { localAlertMessage != nil },
                    set: { if !$0 { localAlertMessage = nil } }
                )
            ) {
                Button("ОК", role: .cancel) {}
            } message: {
                Text(localAlertMessage ?? "")
            }
            .task {
                if store.registryExtensions.isEmpty && !store.isLoadingRegistry {
                    await store.fetchRegistry()
                }
            }
        }
    }

    private func verificationBanner(for extensionID: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.shield")
                .foregroundStyle(.orange)
                .font(.body.weight(.semibold))

            Text("Требуется проверка для \(extensionID)")
                .font(.footnote.weight(.medium))
                .lineLimit(1)

            Spacer(minLength: 4)

            if isVerifying {
                ProgressView()
                    .controlSize(.small)
            } else {
                Button("Пройти") {
                    verifySession(for: extensionID)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(.orange)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private var activeStatusBanner: String? {
        if selectedTab == .search {
            return runtime.lastStatus ?? store.statusMessage
        }
        return store.statusMessage ?? runtime.lastStatus
    }

    private var searchSection: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                TextField("Исполнитель или название трека", text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.search)
                    .onSubmit {
                        runSearch()
                    }

                Button {
                    runSearch()
                } label: {
                    if runtime.isSearching {
                        ProgressView()
                            .frame(width: 22, height: 22)
                    } else {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 16, weight: .semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(runtime.isSearching || searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.enabledDownloadExtensions.isEmpty)
            }
            .padding(16)

            if store.enabledDownloadExtensions.isEmpty {
                ContentUnavailableView(
                    "Нет активных плагинов",
                    systemImage: "puzzlepiece.extension",
                    description: Text("Установите и включите плагин загрузки во вкладке «Реестр» или импортируйте локальный файл .sflx.")
                )
            } else if searchResults.isEmpty && !runtime.isSearching {
                ContentUnavailableView(
                    "Поиск треков",
                    systemImage: "arrow.down.circle",
                    description: Text("Активно плагинов загрузки: \(store.enabledDownloadExtensions.count).")
                )
            } else {
                List(searchResults) { candidate in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(candidate.title)
                                .font(.body.weight(.medium))
                                .lineLimit(1)

                            Text(subtitle(for: candidate))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            HStack(spacing: 6) {
                                Text(candidate.qualityBadge)
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.secondary.opacity(0.18), in: Capsule())

                                Text(candidate.extensionID)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)

                                if candidate.duration > 0 {
                                    Text(formatDuration(candidate.duration))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }

                        Spacer(minLength: 8)

                        if runtime.downloadingCandidateIDs.contains(candidate.id) {
                            ProgressView()
                        } else {
                            Button {
                                download(candidate)
                            } label: {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.system(size: 26))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Скачать \(candidate.title)")
                        }
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.plain)
            }
        }
    }

    private var installedSection: some View {
        Group {
            if store.installedExtensions.isEmpty {
                ContentUnavailableView(
                    "Плагины не установлены",
                    systemImage: "shippingbox",
                    description: Text("Откройте «Реестр» или нажмите иконку файла в правом верхнем углу для импорта .sflx.")
                )
            } else {
                List {
                    ForEach(store.installedExtensions) { ext in
                        let hasEndpoint = !runtime.customEndpoint(for: ext.id).isEmpty
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(ext.displayName)
                                        .font(.body.weight(.medium))
                                    Text("v\(ext.version)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                Text(ext.description)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)

                                HStack(spacing: 8) {
                                    Text(ext.category)
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.secondary.opacity(0.18), in: Capsule())

                                    if hasEndpoint {
                                        Text("customEndpoint")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.green)
                                    }

                                    if ext.entryFileName == nil {
                                        Text("JS-файл не найден")
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                    }
                                }
                            }

                            Spacer(minLength: 8)

                            Button {
                                draftEndpoint = runtime.customEndpoint(for: ext.id)
                                draftApiKey = runtime.customEndpointApiKey(for: ext.id)
                                editingSettingsExtension = ext
                            } label: {
                                Image(systemName: hasEndpoint ? "gearshape.fill" : "gearshape")
                                    .foregroundStyle(hasEndpoint ? Color.accentColor : Color.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Настройки \(ext.displayName)")

                            Toggle(
                                "",
                                isOn: Binding(
                                    get: { ext.isEnabled },
                                    set: { store.setEnabled($0, for: ext) }
                                )
                            )
                            .labelsHidden()
                        }
                        .padding(.vertical, 2)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                store.deleteExtension(ext)
                            } label: {
                                Label("Удалить", systemImage: "trash")
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private func extensionSettingsSheet(for ext: InstalledExtension) -> some View {
        NavigationStack {
            Form {
                Section {
                    TextField("http://192.168.1.10:8000", text: $draftEndpoint)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Custom endpoint (URL)")
                } footer: {
                    Text("Базовый URL своего совместимого сервера (например, qobuz-rest-api). Используется до основного API и обходит api.zarz.moe.")
                }

                Section {
                    SecureField("Необязательно", text: $draftApiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Custom endpoint API key")
                } footer: {
                    Text("Если задан, отправляется в заголовке X-API-Key.")
                }

                if runtime.signedSessionConfig(for: ext.id) != nil {
                    Section("Сессия") {
                        Button("Пройти проверку") {
                            editingSettingsExtension = nil
                            verifySession(for: ext.id)
                        }
                        .disabled(isVerifying)

                        Button(role: .destructive) {
                            Task {
                                await runtime.clearSignedSession(for: ext.id)
                                runtime.lastStatus = "Сессия \(ext.displayName) сброшена."
                            }
                        } label: {
                            Text("Сбросить сессию")
                        }
                    }
                }

                Section {
                    Button(role: .destructive) {
                        draftEndpoint = ""
                        draftApiKey = ""
                        runtime.setCustomEndpoint("", for: ext.id)
                        runtime.setCustomEndpointApiKey("", for: ext.id)
                        editingSettingsExtension = nil
                    } label: {
                        Text("Очистить настройки")
                    }
                }
            }
            .navigationTitle(ext.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Отмена") {
                        editingSettingsExtension = nil
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Сохранить") {
                        runtime.setCustomEndpoint(draftEndpoint, for: ext.id)
                        runtime.setCustomEndpointApiKey(draftApiKey, for: ext.id)
                        editingSettingsExtension = nil
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var registrySection: some View {
        VStack(spacing: 0) {
            HStack {
                if let updated = store.registryUpdatedAt {
                    Text("Обновлено: \(updated.prefix(10))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task {
                        await store.fetchRegistry()
                    }
                } label: {
                    if store.isLoadingRegistry {
                        ProgressView()
                    } else {
                        Label("Обновить", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.medium))
                    }
                }
                .disabled(store.isLoadingRegistry)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            if store.registryExtensions.isEmpty && !store.isLoadingRegistry {
                ContentUnavailableView(
                    "Реестр пуст",
                    systemImage: "tray",
                    description: Text("Нажмите «Обновить», чтобы загрузить список плагинов из registry.json.")
                )
            } else {
                List {
                    if !supportedRegistryExtensions.isEmpty {
                        Section("Доступные для iOS") {
                            ForEach(supportedRegistryExtensions) { item in
                                registryRow(item)
                            }
                        }
                    }

                    if !unsupportedRegistryExtensions.isEmpty {
                        Section("Не поддерживаются на iOS (Python)") {
                            ForEach(unsupportedRegistryExtensions) { item in
                                registryRow(item)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
    }

    @ViewBuilder
    private func registryRow(_ item: RegistryExtension) -> some View {
        let installed = store.isInstalled(item.id)
        let isInstalling = store.installingIDs.contains(item.id)

        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.displayName)
                        .font(.body.weight(.medium))
                    Text("v\(item.version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text(item.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                HStack(spacing: 6) {
                    Text(item.category)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.18), in: Capsule())

                    if item.isPythonRuntime {
                        Text("python")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                }
            }

            Spacer(minLength: 8)

            if !item.isSupportedOniOS {
                Image(systemName: "slash.circle")
                    .foregroundStyle(.secondary)
            } else if isInstalling {
                ProgressView()
            } else if installed {
                Button("Обновить") {
                    Task {
                        await store.installFromRegistry(item)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Button("Скачать") {
                    Task {
                        await store.installFromRegistry(item)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }

    private var registrySettingsSheet: some View {
        NavigationStack {
            Form {
                Section("URL реестра (registry.json)") {
                    TextField("https://.../registry.json", text: $store.registryURLString)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button("Сбросить на Mornye по умолчанию") {
                        store.registryURLString = ExtensionStore.defaultRegistryURLString
                    }
                }

                Section {
                    Button("Импортировать локальный .sflx") {
                        showRegistrySettings = false
                        showFileImporter = true
                    }
                    Button("Обновить реестр") {
                        showRegistrySettings = false
                        Task {
                            await store.fetchRegistry()
                        }
                    }
                }

                Section("Подробный лог (запросы, ответы, JS)") {
                    HStack {
                        Text("Записей в памяти")
                        Spacer()
                        Text("\(runtime.debugLogEntries.count)")
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        do {
                            let savedURL = try runtime.saveDebugLogToFile()
                            localAlertMessage = "Лог сохранён: Documents/Logs/\(savedURL.lastPathComponent)"
                        } catch {
                            localAlertMessage = "Не удалось сохранить лог: \(error.localizedDescription)"
                        }
                    } label: {
                        Label("Сохранить лог в файл", systemImage: "square.and.arrow.down")
                    }

                    if let savedURL = runtime.lastSavedLogURL {
                        ShareLink(item: savedURL) {
                            Label("Поделиться: \(savedURL.lastPathComponent)", systemImage: "square.and.arrow.up")
                        }
                    }

                    Button {
                        UIPasteboard.general.string = runtime.debugLogText()
                        localAlertMessage = "Лог скопирован в буфер обмена."
                    } label: {
                        Label("Копировать лог", systemImage: "doc.on.doc")
                    }
                    .disabled(runtime.debugLogEntries.isEmpty)

                    Button(role: .destructive) {
                        runtime.clearDebugLog()
                    } label: {
                        Label("Очистить лог", systemImage: "trash")
                    }
                    .disabled(runtime.debugLogEntries.isEmpty)

                    if runtime.debugLogEntries.isEmpty {
                        Text("Журнал пока пуст. Выполните поиск или загрузку трека.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ScrollView([.vertical, .horizontal]) {
                            Text(runtime.debugLogText())
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                        }
                        .frame(minHeight: 180, maxHeight: 320)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
            .navigationTitle("Настройки реестра")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово") {
                        showRegistrySettings = false
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func runSearch() {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }

        Task {
            searchResults = await runtime.search(
                query: query,
                using: store.enabledDownloadExtensions,
                store: store
            )
        }
    }

    private func download(_ candidate: RemoteTrackCandidate, allowAutoVerify: Bool = true) {
        Task {
            do {
                let savedURL = try await runtime.downloadTrack(
                    candidate,
                    to: tracksDirectory,
                    store: store
                )
                await onTrackDownloaded(savedURL)
            } catch SignedSessionError.verificationRequired {
                if allowAutoVerify {
                    verifySession(for: candidate.extensionID) {
                        download(candidate, allowAutoVerify: false)
                    }
                } else {
                    runtime.lastStatus = "Требуется повторная проверка для \(candidate.extensionID)."
                }
            } catch {
                localAlertMessage = error.localizedDescription
            }
        }
    }

    private func verifySession(for extensionID: String, onSuccess: (() -> Void)? = nil) {
        guard !isVerifying else { return }
        isVerifying = true
        Task {
            defer { isVerifying = false }
            do {
                try await runtime.startVerification(for: extensionID)
                runtime.lastStatus = "Проверка для \(extensionID) пройдена."
                onSuccess?()
            } catch {
                let nsError = error as NSError
                let isUserCancel = nsError.domain == "com.apple.AuthenticationServices.WebAuthenticationSession" && nsError.code == 1
                if isUserCancel {
                    runtime.lastStatus = "Проверка отменена."
                } else {
                    localAlertMessage = error.localizedDescription
                }
            }
        }
    }

    private func subtitle(for candidate: RemoteTrackCandidate) -> String {
        if candidate.album.isEmpty {
            return candidate.artist
        }
        return "\(candidate.artist) — \(candidate.album)"
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}
