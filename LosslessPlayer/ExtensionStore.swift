import Foundation
import CryptoKit
import Combine

final class ExtensionStore: ObservableObject {
    static let defaultRegistryURLString = "https://raw.githubusercontent.com/mornyeapp/Mornye-Extension/main/registry.json"

    @Published private(set) var registryExtensions: [RegistryExtension] = []
    @Published private(set) var installedExtensions: [InstalledExtension] = []
    @Published private(set) var registryUpdatedAt: String?
    @Published private(set) var isLoadingRegistry = false
    @Published private(set) var installingIDs: Set<String> = []
    @Published var registryURLString: String {
        didSet {
            UserDefaults.standard.set(registryURLString, forKey: registryURLDefaultsKey)
        }
    }
    @Published var statusMessage: String?

    private let fm = FileManager.default
    private let registryURLDefaultsKey = "losslessplayer.extensions.registryURL"
    private let indexFileName = "extensions_index.json"
    private let registryCacheFileName = "extensions_registry_cache.json"

    var documentsDirectory: URL {
        fm.urls(for: .documentDirectory, in: .userDomainMask).first!
    }

    var extensionsDirectory: URL {
        let dir = documentsDirectory.appendingPathComponent("Extensions", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private var indexURL: URL {
        documentsDirectory.appendingPathComponent(indexFileName)
    }

    private var registryCacheURL: URL {
        documentsDirectory.appendingPathComponent(registryCacheFileName)
    }

    init() {
        self.registryURLString = UserDefaults.standard.string(forKey: registryURLDefaultsKey)
            ?? Self.defaultRegistryURLString
        ensureStorageStructure()
        loadInstalledIndex()
        loadRegistryCache()
    }

    private func ensureStorageStructure() {
        let dir = extensionsDirectory
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        if !fm.fileExists(atPath: indexURL.path) {
            try? Data("[]".utf8).write(to: indexURL, options: .atomic)
        }
    }

    func folderURL(for ext: InstalledExtension) -> URL {
        extensionsDirectory.appendingPathComponent(ext.localFolderName, isDirectory: true)
    }

    func isInstalled(_ id: String) -> Bool {
        installedExtensions.contains { $0.id == id }
    }

    func installedExtension(id: String) -> InstalledExtension? {
        installedExtensions.first { $0.id == id }
    }

    var enabledDownloadExtensions: [InstalledExtension] {
        installedExtensions.filter {
            $0.isEnabled && ($0.category.lowercased() == "download" || $0.tags.contains { $0.lowercased() == "download" })
        }
    }

    func fetchRegistry() async {
        let trimmed = registryURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme == "https" || url.scheme == "http" else {
            await MainActor.run {
                self.statusMessage = "Ошибка: \(ExtensionError.invalidRegistryURL.localizedDescription)"
            }
            return
        }

        await MainActor.run {
            self.isLoadingRegistry = true
            self.statusMessage = nil
        }

        do {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
            request.setValue("LosslessPlayer/1.0", forHTTPHeaderField: "User-Agent")

            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw ExtensionError.badHTTPStatus(http.statusCode)
            }

            let decoded = try JSONDecoder().decode(ExtensionRegistry.self, from: data)
            try? data.write(to: registryCacheURL, options: .atomic)

            await MainActor.run {
                self.registryExtensions = decoded.extensions
                self.registryUpdatedAt = decoded.updatedAt
                self.isLoadingRegistry = false
                self.statusMessage = "Реестр обновлён: \(decoded.extensions.count) плагин."
            }
        } catch {
            await MainActor.run {
                self.isLoadingRegistry = false
                self.statusMessage = "Ошибка загрузки реестра: \(error.localizedDescription)"
            }
        }
    }

    func installFromRegistry(_ item: RegistryExtension) async {
        guard item.isSupportedOniOS else {
            await MainActor.run {
                let runtime = item.runtime ?? "unknown"
                self.statusMessage = "Ошибка: \(ExtensionError.unsupportedRuntime(runtime).localizedDescription)"
            }
            return
        }

        guard let url = URL(string: item.downloadURL) else {
            await MainActor.run {
                self.statusMessage = "Ошибка: \(ExtensionError.invalidRegistryURL.localizedDescription)"
            }
            return
        }

        await MainActor.run {
            self.installingIDs.insert(item.id)
            self.statusMessage = "Скачивание «\(item.displayName)»..."
        }

        do {
            let (tempFileURL, response) = try await URLSession.shared.download(from: url)
            defer { try? fm.removeItem(at: tempFileURL) }

            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw ExtensionError.badHTTPStatus(http.statusCode)
            }

            let archiveData = try Data(contentsOf: tempFileURL)
            let actualHash = sha256Hex(of: archiveData)
            let expectedHash = item.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

            if !expectedHash.isEmpty && actualHash != expectedHash {
                throw ExtensionError.sha256Mismatch(expected: expectedHash, actual: actualHash)
            }

            let installed = try installArchiveData(
                archiveData,
                archiveFileName: url.lastPathComponent.isEmpty ? "\(item.id).sflx" : url.lastPathComponent,
                fallbackID: item.id,
                fallbackName: item.name,
                fallbackDisplayName: item.displayName,
                fallbackVersion: item.version,
                fallbackDescription: item.description,
                fallbackCategory: item.category,
                fallbackTags: item.tags,
                sourceURL: item.downloadURL,
                sha256: actualHash
            )

            await MainActor.run {
                self.upsertInstalled(installed)
                self.installingIDs.remove(item.id)
                self.statusMessage = "Установлен плагин «\(installed.displayName)» v\(installed.version)."
            }
        } catch {
            await MainActor.run {
                self.installingIDs.remove(item.id)
                self.statusMessage = "Ошибка установки «\(item.displayName)»: \(error.localizedDescription)"
            }
        }
    }

    func importLocalArchive(from sourceURL: URL) async {
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        do {
            let data = try Data(contentsOf: sourceURL)
            let hash = sha256Hex(of: data)
            let baseID = sanitizeFolderName(sourceURL.deletingPathExtension().lastPathComponent)

            let installed = try installArchiveData(
                data,
                archiveFileName: sourceURL.lastPathComponent,
                fallbackID: baseID,
                fallbackName: baseID,
                fallbackDisplayName: sourceURL.deletingPathExtension().lastPathComponent,
                fallbackVersion: "1.0.0",
                fallbackDescription: "Импортировано локально из файла.",
                fallbackCategory: "download",
                fallbackTags: ["local"],
                sourceURL: nil,
                sha256: hash
            )

            await MainActor.run {
                self.upsertInstalled(installed)
                self.statusMessage = "Импортирован плагин «\(installed.displayName)»."
            }
        } catch {
            await MainActor.run {
                self.statusMessage = "Ошибка импорта файла: \(error.localizedDescription)"
            }
        }
    }

    func setEnabled(_ enabled: Bool, for ext: InstalledExtension) {
        guard let idx = installedExtensions.firstIndex(where: { $0.id == ext.id }) else { return }
        installedExtensions[idx].isEnabled = enabled
        saveInstalledIndex()
    }

    func deleteExtension(_ ext: InstalledExtension) {
        let dir = folderURL(for: ext)
        try? fm.removeItem(at: dir)
        installedExtensions.removeAll { $0.id == ext.id }
        saveInstalledIndex()
        statusMessage = "Удалён плагин «\(ext.displayName)»."
    }

    func readEntryScript(for ext: InstalledExtension) -> String? {
        guard let entry = ext.entryFileName else { return nil }
        let url = folderURL(for: ext).appendingPathComponent(entry)
        return try? String(contentsOf: url, encoding: .utf8)
    }

    func readSignedSessionConfig(for ext: InstalledExtension) -> SignedSessionConfig? {
        guard let manifestRel = ext.manifestFileName else { return nil }
        let url = folderURL(for: ext).appendingPathComponent(manifestRel)
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = (root["signed_session"] as? [String: Any])
                  ?? (root["signedSession"] as? [String: Any]) else {
            return nil
        }

        let namespace = ((raw["namespace"] as? String) ?? ext.id)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let baseUrl = ((raw["base_url"] as? String) ?? (raw["baseUrl"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !baseUrl.isEmpty else { return nil }

        let ep = (raw["endpoints"] as? [String: Any]) ?? [:]
        let endpoints = SignedSessionEndpoints(
            tickets: (ep["tickets"] as? String) ?? "",
            bootstrap: (ep["bootstrap"] as? String) ?? "/bootstrap",
            challenge: (ep["challenge"] as? String) ?? "/challenge",
            exchange: (ep["exchange"] as? String) ?? "/session/exchange",
            refresh: (ep["refresh"] as? String) ?? ""
        )

        return SignedSessionConfig(
            namespace: namespace,
            baseUrl: baseUrl,
            sharedDeviceVerification: (raw["shared_device_verification"] as? Bool)
                ?? (raw["sharedDeviceVerification"] as? Bool) ?? false,
            proofOfWork: (raw["proof_of_work"] as? Bool)
                ?? (raw["proofOfWork"] as? Bool) ?? false,
            appVersion: (raw["app_version"] as? String)
                ?? (raw["appVersion"] as? String) ?? "ext-1.0",
            platform: (raw["platform"] as? String) ?? "extension",
            callbackUrl: (raw["callback_url"] as? String)
                ?? (raw["callbackUrl"] as? String) ?? "mornye://session-grant",
            schemeLabel: (raw["scheme_label"] as? String)
                ?? (raw["schemeLabel"] as? String) ?? "SPOTIFLAC-HMAC-V1",
            headerPrefix: (raw["header_prefix"] as? String)
                ?? (raw["headerPrefix"] as? String) ?? "X-Sig-",
            timeWindowSeconds: (raw["time_window_seconds"] as? Int)
                ?? (raw["timeWindowSeconds"] as? Int) ?? 300,
            endpoints: endpoints
        )
    }

    private func installArchiveData(
        _ archiveData: Data,
        archiveFileName: String,
        fallbackID: String,
        fallbackName: String,
        fallbackDisplayName: String,
        fallbackVersion: String,
        fallbackDescription: String,
        fallbackCategory: String,
        fallbackTags: [String],
        sourceURL: String?,
        sha256: String
    ) throws -> InstalledExtension {
        ensureStorageStructure()

        let folderName = sanitizeFolderName(fallbackID)
        let targetDir = extensionsDirectory.appendingPathComponent(folderName, isDirectory: true)
        let tempArchiveURL = extensionsDirectory.appendingPathComponent(".\(folderName)-\(UUID().uuidString).tmp")

        try archiveData.write(to: tempArchiveURL, options: .atomic)
        defer { try? fm.removeItem(at: tempArchiveURL) }

        if fm.fileExists(atPath: targetDir.path) {
            try fm.removeItem(at: targetDir)
        }
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let savedArchiveURL = targetDir.appendingPathComponent(archiveFileName)
        try archiveData.write(to: savedArchiveURL, options: .atomic)

        try MiniZipExtractor.extract(zipData: archiveData, to: targetDir)

        let manifestInfo = detectManifest(in: targetDir)
        let entryRelPath = manifestInfo.entry ?? detectEntryJS(in: targetDir)

        let existingEnabled = installedExtensions.first(where: { $0.id == fallbackID })?.isEnabled ?? true

        return InstalledExtension(
            id: manifestInfo.id ?? fallbackID,
            name: manifestInfo.name ?? fallbackName,
            displayName: manifestInfo.displayName ?? fallbackDisplayName,
            version: manifestInfo.version ?? fallbackVersion,
            description: manifestInfo.description ?? fallbackDescription,
            category: manifestInfo.category ?? fallbackCategory,
            tags: manifestInfo.tags ?? fallbackTags,
            sourceURL: sourceURL,
            localFolderName: folderName,
            archiveFileName: archiveFileName,
            sha256: sha256,
            isEnabled: existingEnabled,
            installedAt: Date(),
            entryFileName: entryRelPath,
            manifestFileName: manifestInfo.relativePath
        )
    }

    private struct ManifestHints {
        var id: String?
        var name: String?
        var displayName: String?
        var version: String?
        var description: String?
        var category: String?
        var tags: [String]?
        var entry: String?
        var relativePath: String?
    }

    private func detectManifest(in directory: URL) -> ManifestHints {
        var hints = ManifestHints()
        let basePath = directory.standardizedFileURL.path

        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return hints
        }

        for case let url as URL in enumerator {
            guard url.lastPathComponent.lowercased() == "manifest.json",
                  let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }

            let fullPath = url.standardizedFileURL.path
            let relPath = fullPath.hasPrefix(basePath + "/")
                ? String(fullPath.dropFirst(basePath.count + 1))
                : url.lastPathComponent

            hints.relativePath = relPath
            hints.id = json["id"] as? String
            hints.name = json["name"] as? String
            hints.displayName = (json["display_name"] as? String) ?? (json["displayName"] as? String)
            hints.version = json["version"] as? String
            hints.description = json["description"] as? String
            hints.category = json["category"] as? String
            hints.tags = json["tags"] as? [String]

            if let mainEntry = (json["main"] as? String) ?? (json["entry"] as? String) {
                let manifestDir = (relPath as NSString).deletingLastPathComponent
                hints.entry = manifestDir.isEmpty ? mainEntry : (manifestDir as NSString).appendingPathComponent(mainEntry)
            }
            break
        }

        return hints
    }

    private func detectEntryJS(in directory: URL) -> String? {
        let basePath = directory.standardizedFileURL.path
        var candidates: [String] = []

        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        for case let url as URL in enumerator {
            guard url.pathExtension.lowercased() == "js" else { continue }
            let fullPath = url.standardizedFileURL.path
            let relPath = fullPath.hasPrefix(basePath + "/")
                ? String(fullPath.dropFirst(basePath.count + 1))
                : url.lastPathComponent
            candidates.append(relPath)
        }

        if let index = candidates.first(where: { ($0 as NSString).lastPathComponent.lowercased() == "index.js" }) {
            return index
        }
        return candidates.sorted().first
    }

    private func upsertInstalled(_ item: InstalledExtension) {
        if let idx = installedExtensions.firstIndex(where: { $0.id == item.id }) {
            installedExtensions[idx] = item
        } else {
            installedExtensions.append(item)
        }
        installedExtensions.sort {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
        saveInstalledIndex()
    }

    private func loadInstalledIndex() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([InstalledExtension].self, from: data) else {
            return
        }
        installedExtensions = decoded.filter { fm.fileExists(atPath: folderURL(for: $0).path) }
    }

    private func saveInstalledIndex() {
        guard let data = try? JSONEncoder().encode(installedExtensions) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    private func loadRegistryCache() {
        guard let data = try? Data(contentsOf: registryCacheURL),
              let decoded = try? JSONDecoder().decode(ExtensionRegistry.self, from: data) else {
            return
        }
        registryExtensions = decoded.extensions
        registryUpdatedAt = decoded.updatedAt
    }

    private func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func sanitizeFolderName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return result.isEmpty ? UUID().uuidString : result
    }
}
