import Foundation

struct TrackItem: Identifiable, Codable, Equatable, Hashable {
    let id: UUID
    let fileName: String
    let relativePath: String
    let folderPath: String
    let title: String
    let artist: String
    let album: String
    let fileExtension: String
    let fileSizeBytes: Int64
    let sampleRate: Double
    let channelCount: Int
    let duration: TimeInterval
    let addedAt: Date

    init(
        id: UUID = UUID(),
        fileName: String,
        relativePath: String,
        folderPath: String,
        title: String,
        artist: String,
        album: String,
        fileExtension: String,
        fileSizeBytes: Int64,
        sampleRate: Double,
        channelCount: Int,
        duration: TimeInterval,
        addedAt: Date
    ) {
        self.id = id
        self.fileName = fileName
        self.relativePath = relativePath
        self.folderPath = folderPath
        self.title = title
        self.artist = artist
        self.album = album
        self.fileExtension = fileExtension
        self.fileSizeBytes = fileSizeBytes
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.duration = duration
        self.addedAt = addedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        fileName = try container.decode(String.self, forKey: .fileName)
        relativePath = try container.decodeIfPresent(String.self, forKey: .relativePath) ?? fileName
        folderPath = try container.decodeIfPresent(String.self, forKey: .folderPath) ?? ""
        title = try container.decode(String.self, forKey: .title)
        artist = try container.decode(String.self, forKey: .artist)
        album = try container.decodeIfPresent(String.self, forKey: .album) ?? "Неизвестный альбом"
        fileExtension = try container.decode(String.self, forKey: .fileExtension)
        fileSizeBytes = try container.decode(Int64.self, forKey: .fileSizeBytes)
        sampleRate = try container.decode(Double.self, forKey: .sampleRate)
        channelCount = try container.decode(Int.self, forKey: .channelCount)
        duration = try container.decode(TimeInterval.self, forKey: .duration)
        addedAt = try container.decode(Date.self, forKey: .addedAt)
    }

    var displayFolder: String {
        folderPath.isEmpty ? "Корень Tracks" : folderPath
    }
}

struct PlaylistItem: Identifiable, Codable, Equatable, Hashable {
    static let favoritesID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    static let favoritesName = "Избранное"

    let id: UUID
    var name: String
    var trackIDs: [UUID]
    let createdAt: Date

    var isDefaultFavorites: Bool {
        id == Self.favoritesID
    }

    static func makeFavorites() -> PlaylistItem {
        PlaylistItem(
            id: favoritesID,
            name: favoritesName,
            trackIDs: [],
            createdAt: Date()
        )
    }
}

enum LibrarySection: String, CaseIterable, Identifiable {
    case tracks = "Треки"
    case artists = "Артисты"
    case albums = "Альбомы"
    case folders = "Папки"
    case playlists = "Плейлисты"

    var id: String { rawValue }
}

enum RepeatMode: Int, CaseIterable {
    case off = 0
    case all = 1
    case one = 2

    var iconName: String {
        switch self {
        case .off: return "repeat"
        case .all: return "repeat"
        case .one: return "repeat.1"
        }
    }

    var label: String {
        switch self {
        case .off: return "Повтор выкл."
        case .all: return "Повтор списка"
        case .one: return "Повтор трека"
        }
    }

    mutating func toggleNext() {
        switch self {
        case .off: self = .all
        case .all: self = .one
        case .one: self = .off
        }
    }
}

struct BLEDeviceRecord: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rssi: Int
    let serviceUUIDs: [String]
    let manufacturerDataHex: String
    let isConnectable: Bool
    let lastSeen: Date
}
