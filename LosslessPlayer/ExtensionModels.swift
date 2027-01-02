import Foundation

struct ExtensionRegistry: Codable, Equatable {
    let version: Int
    let updatedAt: String
    let extensions: [RegistryExtension]

    enum CodingKeys: String, CodingKey {
        case version
        case updatedAt = "updated_at"
        case extensions
    }
}

struct RegistryExtension: Identifiable, Codable, Equatable, Hashable {
    let id: String
    let name: String
    let displayName: String
    let version: String
    let description: String
    let downloadURL: String
    let sha256: String
    let iconURL: String?
    let runtime: String?
    let category: String
    let tags: [String]
    let downloads: Int
    let updatedAt: String
    let minAppVersion: String?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case displayName = "display_name"
        case version
        case description
        case downloadURL = "download_url"
        case sha256
        case iconURL = "icon_url"
        case runtime
        case category
        case tags
        case downloads
        case updatedAt = "updated_at"
        case minAppVersion = "min_app_version"
    }

    var isPythonRuntime: Bool {
        runtime?.lowercased() == "python"
    }

    var isSupportedOniOS: Bool {
        !isPythonRuntime
    }

    var supportsDownload: Bool {
        category.lowercased() == "download" || tags.contains { $0.lowercased() == "download" }
    }
}

struct InstalledExtension: Identifiable, Codable, Equatable, Hashable {
    let id: String
    let name: String
    var displayName: String
    var version: String
    var description: String
    var category: String
    var tags: [String]
    var sourceURL: String?
    var localFolderName: String
    var archiveFileName: String?
    var sha256: String?
    var isEnabled: Bool
    let installedAt: Date
    var entryFileName: String?
    var manifestFileName: String?
}

struct RemoteTrackSource: Identifiable, Codable, Equatable, Hashable {
    let id: String
    let extensionID: String
    let downloadURL: String
    let qualityBadge: String
    let fileExtension: String
    let headers: [String: String]?
    let artworkURL: String?
    let releaseDate: String?
    let previewURL: String?
    let hasLyrics: Bool

    init(
        id: String,
        extensionID: String,
        downloadURL: String,
        qualityBadge: String,
        fileExtension: String = "m4a",
        headers: [String: String]? = nil,
        artworkURL: String? = nil,
        releaseDate: String? = nil,
        previewURL: String? = nil,
        hasLyrics: Bool = false
    ) {
        self.id = id
        self.extensionID = extensionID
        self.downloadURL = downloadURL
        self.qualityBadge = qualityBadge
        self.fileExtension = fileExtension
        self.headers = headers
        self.artworkURL = artworkURL
        self.releaseDate = releaseDate
        self.previewURL = previewURL
        self.hasLyrics = hasLyrics
    }
}

struct RemoteTrackCandidate: Identifiable, Codable, Equatable, Hashable {
    let id: String
    let extensionID: String
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval
    let qualityBadge: String
    let fileExtension: String
    let downloadURL: String
    let headers: [String: String]?
    let artworkURL: String?
    let releaseDate: String?
    let previewURL: String?
    let sources: [RemoteTrackSource]

    init(
        id: String,
        extensionID: String,
        title: String,
        artist: String,
        album: String,
        duration: TimeInterval,
        qualityBadge: String,
        fileExtension: String,
        downloadURL: String,
        headers: [String: String]?,
        artworkURL: String?,
        releaseDate: String? = nil,
        previewURL: String? = nil,
        sources: [RemoteTrackSource] = []
    ) {
        self.id = id
        self.extensionID = extensionID
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.qualityBadge = qualityBadge
        self.fileExtension = fileExtension
        self.downloadURL = downloadURL
        self.headers = headers
        self.artworkURL = artworkURL
        self.releaseDate = releaseDate
        self.previewURL = previewURL
        if sources.isEmpty {
            self.sources = [
                RemoteTrackSource(
                    id: id,
                    extensionID: extensionID,
                    downloadURL: downloadURL,
                    qualityBadge: qualityBadge,
                    fileExtension: fileExtension,
                    headers: headers,
                    artworkURL: artworkURL,
                    releaseDate: releaseDate,
                    previewURL: previewURL,
                    hasLyrics: false
                )
            ]
        } else {
            self.sources = sources
        }
    }

    var allSources: [RemoteTrackSource] {
        if !sources.isEmpty {
            return sources
        }
        return [
            RemoteTrackSource(
                id: id,
                extensionID: extensionID,
                downloadURL: downloadURL,
                qualityBadge: qualityBadge,
                fileExtension: fileExtension,
                headers: headers,
                artworkURL: artworkURL,
                releaseDate: releaseDate,
                previewURL: previewURL,
                hasLyrics: false
            )
        ]
    }

    var effectivePreviewURL: String? {
        if let previewURL, !previewURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return previewURL
        }
        return allSources.first(where: {
            guard let url = $0.previewURL?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
            return !url.isEmpty
        })?.previewURL
    }

    func source(for extensionID: String) -> RemoteTrackSource? {
        allSources.first { $0.extensionID == extensionID }
    }
}

enum ExtensionError: LocalizedError {
    case invalidRegistryURL
    case badHTTPStatus(Int)
    case unsupportedRuntime(String)
    case sha256Mismatch(expected: String, actual: String)
    case archiveInvalid(String)
    case fileWriteFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidRegistryURL:
            return "Некорректная ссылка на реестр или плагин."
        case .badHTTPStatus(let code):
            return "Ошибка сервера: HTTP \(code)."
        case .unsupportedRuntime(let runtime):
            return "Рантайм «\(runtime)» не поддерживается на iOS."
        case .sha256Mismatch(let expected, let actual):
            return "Не совпал SHA-256 (ожидался \(expected.prefix(8))…, получен \(actual.prefix(8))…)."
        case .archiveInvalid(let reason):
            return "Не удалось разобрать пакет .sflx: \(reason)"
        case .fileWriteFailed(let reason):
            return "Ошибка сохранения файла: \(reason)"
        }
    }
}
