import Foundation
import AVFoundation
import JavaScriptCore
import CryptoKit
import CommonCrypto
import Combine
import AuthenticationServices
import UIKit

// MARK: - Download Quality & Error Models

enum DownloadQualityOption: String, CaseIterable, Identifiable, Codable {
    case hiResLossless = "HI_RES_LOSSLESS"
    case hiRes = "HI_RES"
    case lossless = "LOSSLESS"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hiResLossless: return "Hi-Res Lossless (до 24-bit / 192 kHz)"
        case .hiRes: return "Hi-Res (24-bit / 96 kHz)"
        case .lossless: return "Lossless (16-bit / 44.1 kHz)"
        }
    }

    var shortTitle: String {
        switch self {
        case .hiResLossless: return "Hi-Res Max"
        case .hiRes: return "Hi-Res"
        case .lossless: return "CD Lossless"
        }
    }
}

struct DownloadFailureInfo: Identifiable, Equatable {
    enum SourceSide: String {
        case userDevice = "Со стороны устройства / сети"
        case serverProvider = "Со стороны сервера / провайдера"
        case qualityOrAccess = "Ограничение качества или доступа"
        case appProcessing = "Ошибка обработки файла в приложении"
    }

    let id: UUID
    let candidateID: String
    let side: SourceSide
    let reason: String
    let technicalDetails: String
    let qualityRequested: DownloadQualityOption
    let autoFallbackUsed: Bool
    let timestamp: Date

    var formattedUserMessage: String {
        "\(side.rawValue)\n\n\(reason)"
    }
}

private final class WebAuthContextProvider: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) ?? ASPresentationAnchor()
    }
}

private struct PluginDownloadResult {
    let filePath: String
    let actualContainer: String?
    let audioCodec: String?
    let bitDepth: Int?
    let sampleRate: Double?
    let title: String?
    let artist: String?
    let album: String?
    let releaseDate: String?
    let genre: String?
    let trackNumber: Int?
    let totalTracks: Int?
    let coverURL: String?
    var lyrics: String?
}

@MainActor
final class ExtensionRuntime: ObservableObject {
    struct QueuedDownloadItem: Identifiable {
        let id: UUID
        let candidate: RemoteTrackCandidate
        let tracksDirectory: URL
        let quality: DownloadQualityOption
        let preferredExtensionID: String?
        let allowFallback: Bool
        let replaceExistingURL: URL?
        let completion: (Result<URL, Error>) -> Void
    }

    @Published private(set) var isSearching = false
    @Published private(set) var downloadingCandidateIDs: Set<String> = []
    @Published private(set) var queuedCandidateIDs: Set<String> = []
    @Published private(set) var activeDownloadCandidateID: String?
    @Published private(set) var activeDownloadProgress: Double?
    @Published private(set) var queuedDownloadCount: Int = 0
    @Published private(set) var activeOperationStatus: String?
    @Published var lastStatus: String?
    @Published private(set) var debugLogEntries: [String] = []
    @Published private(set) var lastSavedLogURL: URL?
    @Published private(set) var pendingVerificationURL: URL?
    @Published private(set) var pendingVerificationExtensionID: String?

    @Published private(set) var previewCandidateID: String?
    @Published private(set) var isPreviewLoading = false
    @Published private(set) var isPreviewPlaying = false
    @Published private(set) var previewError: String?

    @Published var selectedDownloadQuality: DownloadQualityOption {
        didSet {
            UserDefaults.standard.set(selectedDownloadQuality.rawValue, forKey: Self.qualityPreferenceKey)
        }
    }
    @Published var autoFallbackEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoFallbackEnabled, forKey: Self.autoFallbackPreferenceKey)
        }
    }
    @Published private(set) var failedDownloadErrors: [String: DownloadFailureInfo] = [:]
    @Published private(set) var lyricsAvailableCandidateIDs: Set<String> = []

    private let fm = FileManager.default
    private let workerQueue = DispatchQueue(label: "losslessplayer.extension.runtime", qos: .userInitiated)
    private var lastSearchExtensions: [String: InstalledExtension] = [:]

    private var downloadQueue: [QueuedDownloadItem] = []
    private var queueProcessorTask: Task<Void, Never>?
    private var activeDownloadTask: Task<URL, Error>?
    private weak var activeStore: ExtensionStore?

    private var previewPlayer: AVPlayer?
    private var previewEndObserver: NSObjectProtocol?
    private var previewFailObserver: NSObjectProtocol?
    private var previewStatusObservation: NSKeyValueObservation?

    nonisolated private let logLock = NSLock()
    nonisolated(unsafe) private var rawLogEntries: [String] = []
    nonisolated private let maxLogEntries = 2000
    nonisolated private let maxBodyLogLength = 8000

    nonisolated private let cancelLock = NSLock()
    nonisolated(unsafe) private var cancelledCandidateIDs: Set<String> = []
    nonisolated(unsafe) private var currentBridgeCandidateID: String?
    nonisolated(unsafe) private var activeDownloadURLTask: URLSessionTask?

    nonisolated private let sessionLock = NSLock()
    nonisolated(unsafe) private var signedSessionClients: [String: SignedSessionClient] = [:]
    nonisolated(unsafe) private var pendingAuthState: [String: (authURL: String, callbackURL: String, state: String)] = [:]
    private var activeWebAuthSession: ASWebAuthenticationSession?
    private let webAuthContextProvider = WebAuthContextProvider()

    nonisolated private let gatewayCacheLock = NSLock()
    nonisolated(unsafe) private var gatewayUnavailableUntil: [String: Date] = [:]

    nonisolated private static let settingsPrefix = "losslessplayer.ext.settings."
    nonisolated private static let sessionConfigPrefix = "losslessplayer.ext.signedSession.config."
    nonisolated private static let sessionRecordPrefix = "losslessplayer.ext.signedSession.record."
    nonisolated private static let qualityPreferenceKey = "losslessplayer.ext.downloadQuality"
    nonisolated private static let autoFallbackPreferenceKey = "losslessplayer.ext.autoFallback"

    nonisolated private static let logTimestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private static let fileNameDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f
    }()

    init() {
        let rawQuality = UserDefaults.standard.string(forKey: Self.qualityPreferenceKey) ?? ""
        self.selectedDownloadQuality = DownloadQualityOption(rawValue: rawQuality) ?? .hiResLossless
        if UserDefaults.standard.object(forKey: Self.autoFallbackPreferenceKey) == nil {
            self.autoFallbackEnabled = true
        } else {
            self.autoFallbackEnabled = UserDefaults.standard.bool(forKey: Self.autoFallbackPreferenceKey)
        }
    }

    // MARK: - Download State Helpers

    func failureInfo(for candidateID: String) -> DownloadFailureInfo? {
        failedDownloadErrors[candidateID]
    }

    func clearDownloadError(for candidateID: String) {
        failedDownloadErrors.removeValue(forKey: candidateID)
    }

    func hasLyrics(for candidateID: String) -> Bool {
        lyricsAvailableCandidateIDs.contains(candidateID)
    }

    func isQueued(candidateID: String) -> Bool {
        queuedCandidateIDs.contains(candidateID)
    }

    func isActivelyDownloading(candidateID: String) -> Bool {
        activeDownloadCandidateID == candidateID
    }

    func cancelDownload(for candidateID: String) {
        let beforeCount = downloadQueue.count
        downloadQueue.removeAll { item in
            if item.candidate.id == candidateID {
                item.completion(.failure(CancellationError()))
                return true
            }
            return false
        }
        if downloadQueue.count != beforeCount {
            queuedCandidateIDs.remove(candidateID)
            downloadingCandidateIDs.remove(candidateID)
            queuedDownloadCount = downloadQueue.count
            appendLog(level: "INFO", category: "DOWNLOAD", message: "Отменено из очереди: id=\(candidateID)")
        }

        if activeDownloadCandidateID == candidateID {
            cancelLock.withLock {
                cancelledCandidateIDs.insert(candidateID)
                activeDownloadURLTask?.cancel()
            }
            activeDownloadTask?.cancel()
            activeDownloadTask = nil
            downloadingCandidateIDs.remove(candidateID)
            activeDownloadCandidateID = nil
            activeDownloadProgress = nil
            activeOperationStatus = nil
            appendLog(level: "INFO", category: "DOWNLOAD", message: "Активная загрузка отменена пользователем: id=\(candidateID)")
        }
    }

    nonisolated private func isCandidateCancelled(_ candidateID: String?) -> Bool {
        guard let candidateID else { return false }
        return cancelLock.withLock {
            cancelledCandidateIDs.contains(candidateID)
        }
    }

    nonisolated private func clearCancellationFlag(for candidateID: String) {
        cancelLock.withLock {
            _ = cancelledCandidateIDs.remove(candidateID)
        }
    }

    nonisolated private static func buildFailureInfo(
        for candidateID: String,
        error: Error,
        quality: DownloadQualityOption,
        autoFallback: Bool
    ) -> DownloadFailureInfo {
        let raw = error.localizedDescription
        let lower = raw.lowercased()

        let side: DownloadFailureInfo.SourceSide
        let reason: String

        if error is SignedSessionError, lower.contains("verify_required") {
            side = .qualityOrAccess
            reason = "Требуется подтверждение устройства (проверка безопасности провайдера). Откройте проверку и повторите загрузку."
        } else if lower.contains("clock_skew") {
            side = .userDevice
            reason = "Время на вашем устройстве отличается от серверного. Включите автоматическую настройку даты и времени."
        } else if lower.contains("offline") || lower.contains("internet") || lower.contains("timed out") || lower.contains("timeout") || lower.contains("network") || lower.contains("nsurlerrordomain") || lower.contains("-1009") || lower.contains("-1001") || lower.contains("-1103") {
            side = .userDevice
            reason = "Проблема соединения с интернетом или обрыв ответа при передаче данных. Проверьте сеть и попробуйте снова."
        } else if lower.contains("quality_unavailable") || lower.contains("16-bit") || lower.contains("no hi-res") || lower.contains("requested quality") {
            side = .qualityOrAccess
            reason = "Трек недоступен в выбранном качестве (\(quality.shortTitle)). Включите автоперебор качества или выберите уровень ниже."
        } else if lower.contains("http 429") || lower.contains("rate_limit") || lower.contains("v2_busy") || lower.contains("server_busy") {
            side = .serverProvider
            reason = "Сервер сейчас перегружен запросами. Подождите немного и повторите загрузку."
        } else if lower.contains("http 401") || lower.contains("http 403") || lower.contains("ticket") || lower.contains("session") {
            side = .qualityOrAccess
            reason = "Сессия или токен доступа устарели либо отклонены провайдером."
        } else if lower.contains("http 404") || lower.contains("not found") || lower.contains("no verified") {
            side = .serverProvider
            reason = "Трек не найден на стороне выбранного источника."
        } else if lower.contains("http 5") || lower.contains("provider_unavailable") || lower.contains("all qobuz download providers failed") {
            side = .serverProvider
            reason = "Сервер источника временно недоступен или вернул ошибку при выдаче ссылки."
        } else if lower.contains("preview-length") || lower.contains("duration mismatch") {
            side = .serverProvider
            reason = "Источник вернул короткое превью вместо полного трека."
        } else if lower.contains("alac") || lower.contains("аудиодорожка") || lower.contains("конвертац") {
            side = .appProcessing
            reason = "Не удалось обработать или сконвертировать скачанный аудиофайл в ALAC."
        } else {
            side = .serverProvider
            reason = raw.isEmpty ? "Неизвестная ошибка загрузки." : raw
        }

        return DownloadFailureInfo(
            id: UUID(),
            candidateID: candidateID,
            side: side,
            reason: reason,
            technicalDetails: raw,
            qualityRequested: quality,
            autoFallbackUsed: autoFallback,
            timestamp: Date()
        )
    }

    // MARK: - Preview (Direct Streaming via effectivePreviewURL)

    func togglePreview(for candidate: RemoteTrackCandidate, store: ExtensionStore) {
        activeStore = store
        previewError = nil

        if previewCandidateID == candidate.id && (isPreviewPlaying || isPreviewLoading) {
            stopPreview()
            return
        }

        stopPreview()

        guard let raw = candidate.effectivePreviewURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let streamURL = URL(string: raw),
              streamURL.scheme == "https" || streamURL.scheme == "http" else {
            previewError = "Для этого трека нет ссылки на превью."
            return
        }

        previewCandidateID = candidate.id
        isPreviewLoading = true
        startPreviewPlayback(url: streamURL, candidateID: candidate.id)
    }

    func stopPreview() {
        previewStatusObservation?.invalidate()
        previewStatusObservation = nil
        if let observer = previewEndObserver {
            NotificationCenter.default.removeObserver(observer)
            previewEndObserver = nil
        }
        if let observer = previewFailObserver {
            NotificationCenter.default.removeObserver(observer)
            previewFailObserver = nil
        }
        previewPlayer?.pause()
        previewPlayer = nil
        isPreviewLoading = false
        isPreviewPlaying = false
        previewCandidateID = nil
    }

    func clearPreviewCache() {
        stopPreview()
        previewError = nil
    }

    private func startPreviewPlayback(url: URL, candidateID: String) {
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        previewPlayer = player
        previewCandidateID = candidateID

        previewStatusObservation = item.observe(\.status, options: [.new]) { [weak self] playerItem, _ in
            Task { @MainActor [weak self] in
                guard let self, self.previewCandidateID == candidateID else { return }
                switch playerItem.status {
                case .readyToPlay:
                    self.isPreviewLoading = false
                    self.isPreviewPlaying = true
                case .failed:
                    let msg = playerItem.error?.localizedDescription ?? "Не удалось воспроизвести превью."
                    self.stopPreview()
                    self.previewError = msg
                    self.appendLog(level: "ERROR", category: "PREVIEW", message: "Ошибка превью: \(msg)")
                case .unknown:
                    break
                @unknown default:
                    break
                }
            }
        }

        previewEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.previewCandidateID == candidateID else { return }
                self.stopPreview()
            }
        }

        previewFailObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let err = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor [weak self] in
                guard let self, self.previewCandidateID == candidateID else { return }
                let msg = err?.localizedDescription ?? "Прервано воспроизведение превью."
                self.stopPreview()
                self.previewError = msg
                self.appendLog(level: "ERROR", category: "PREVIEW", message: "Ошибка превью: \(msg)")
            }
        }

        player.play()
    }

    // MARK: - Status & Signed Session

    nonisolated private func setOperationStatus(_ text: String?) {
        Task { @MainActor [weak self] in
            self?.activeOperationStatus = text
        }
    }

    nonisolated private func setDownloadProgress(_ progress: Double?, status: String? = nil) {
        let clamped = progress.map { max(0.0, min(1.0, $0)) }
        Task { @MainActor [weak self] in
            guard let self,
                  self.activeDownloadCandidateID != nil || !self.downloadingCandidateIDs.isEmpty else {
                return
            }
            self.activeDownloadProgress = clamped
            if let status {
                self.activeOperationStatus = status
            }
        }
    }

    nonisolated private static func sessionConfigKey(for extensionID: String) -> String {
        "\(sessionConfigPrefix)\(extensionID)"
    }

    nonisolated private static func sessionRecordKey(for extensionID: String) -> String {
        "\(sessionRecordPrefix)\(extensionID)"
    }

    nonisolated private func makeSignedSessionClient(
        config: SignedSessionConfig,
        record: SignedSessionRecord,
        extensionID: String
    ) -> SignedSessionClient {
        SignedSessionClient(
            config: config,
            record: record,
            onLog: { [weak self] level, msg in
                self?.appendLog(level: level, category: "SESSION:\(extensionID)", message: msg)
            }
        )
    }

    private func ensureSignedSessionConfigured(for ext: InstalledExtension, store: ExtensionStore?) {
        guard signedSessionConfig(for: ext.id) == nil,
              let config = store?.readSignedSessionConfig(for: ext) else {
            return
        }
        configureSignedSession(config, for: ext.id)
    }

    func configureSignedSession(_ config: SignedSessionConfig, for extensionID: String) {
        saveSignedSessionConfig(config, for: extensionID)
        let record = Self.loadSignedSessionRecord(for: extensionID)
        let client = makeSignedSessionClient(config: config, record: record, extensionID: extensionID)
        sessionLock.withLock {
            signedSessionClients[extensionID] = client
        }
        appendLog(level: "INFO", category: "SESSION:\(extensionID)", message: "Configured namespace=\(config.namespace), baseUrl=\(config.baseUrl)")
    }

    func signedSessionConfig(for extensionID: String) -> SignedSessionConfig? {
        Self.loadSignedSessionConfig(for: extensionID)
    }

    func clearSignedSession(for extensionID: String) async {
        let client = getOrCreateSignedSessionClient(for: extensionID)
        if let client {
            var rec = await client.currentRecord()
            rec.clearSession()
            await client.updateRecord(rec)
            Self.saveSignedSessionRecord(rec, for: extensionID)
        } else {
            var rec = Self.loadSignedSessionRecord(for: extensionID)
            rec.clearSession()
            Self.saveSignedSessionRecord(rec, for: extensionID)
        }
        sessionLock.withLock {
            _ = pendingAuthState.removeValue(forKey: extensionID)
        }
        if pendingVerificationExtensionID == extensionID {
            pendingVerificationURL = nil
            pendingVerificationExtensionID = nil
        }
        appendLog(level: "INFO", category: "SESSION:\(extensionID)", message: "Session cleared")
    }

    func startVerification(for extensionID: String) async throws {
        guard let client = getOrCreateSignedSessionClient(for: extensionID) else {
            throw SignedSessionError.invalidConfig("Signed session is not configured for \(extensionID)")
        }

        activeOperationStatus = "Подготовка проверки (\(extensionID))..."
        defer { activeOperationStatus = nil }

        let challenge: (authURL: String, callbackURL: String, state: String)
        if let saved = cachedPendingAuth(for: extensionID) {
            challenge = saved
        } else {
            switch try await client.bootstrap() {
            case .sessionReady:
                let rec = await client.currentRecord()
                Self.saveSignedSessionRecord(rec, for: extensionID)
                pendingVerificationURL = nil
                pendingVerificationExtensionID = nil
                return
            case .verificationRequired(let authURL, let callbackURL, let state):
                challenge = (authURL, callbackURL, state)
                storePendingAuth(challenge, for: extensionID)
            }
        }

        guard let authURL = URL(string: challenge.authURL),
              let callbackScheme = URL(string: challenge.callbackURL)?.scheme else {
            sessionLock.withLock {
                _ = pendingAuthState.removeValue(forKey: extensionID)
            }
            throw SignedSessionError.invalidRoute("Invalid verification or callback URL")
        }

        pendingVerificationURL = authURL
        pendingVerificationExtensionID = extensionID

        let callbackURL: URL
        do {
            callbackURL = try await withCheckedThrowingContinuation { continuation in
                let session = ASWebAuthenticationSession(url: authURL, callbackURLScheme: callbackScheme) { [weak self] url, error in
                    Task { @MainActor in
                        self?.activeWebAuthSession = nil
                        if let error {
                            continuation.resume(throwing: error)
                        } else if let url {
                            continuation.resume(returning: url)
                        } else {
                            continuation.resume(throwing: SignedSessionError.unavailableSession)
                        }
                    }
                }
                session.presentationContextProvider = webAuthContextProvider
                session.prefersEphemeralWebBrowserSession = false
                activeWebAuthSession = session
                if !session.start() {
                    activeWebAuthSession = nil
                    continuation.resume(throwing: SignedSessionError.unavailableSession)
                }
            }
        } catch {
            sessionLock.withLock {
                _ = pendingAuthState.removeValue(forKey: extensionID)
            }
            throw error
        }

        guard let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            throw SignedSessionError.invalidRoute("Invalid callback URL")
        }
        let items = components.queryItems ?? []
        if let returnedState = items.first(where: { $0.name == "state" })?.value,
           !challenge.state.isEmpty,
           returnedState != challenge.state {
            throw SignedSessionError.invalidRoute("Callback state mismatch")
        }
        guard let grant = items.first(where: { $0.name == "grant" })?.value, !grant.isEmpty else {
            throw SignedSessionError.invalidRoute("Missing grant in callback URL")
        }

        activeOperationStatus = "Обмен токена сессии..."
        try await completeVerification(grant: grant, for: extensionID)
    }

    func completeVerification(grant: String, for extensionID: String) async throws {
        guard let client = getOrCreateSignedSessionClient(for: extensionID) else {
            throw SignedSessionError.invalidConfig("Signed session is not configured for \(extensionID)")
        }
        try await client.completeGrant(grant)
        let updated = await client.currentRecord()
        Self.saveSignedSessionRecord(updated, for: extensionID)
        sessionLock.withLock {
            _ = pendingAuthState.removeValue(forKey: extensionID)
        }
        if pendingVerificationExtensionID == extensionID {
            pendingVerificationURL = nil
            pendingVerificationExtensionID = nil
        }
        appendLog(level: "INFO", category: "SESSION:\(extensionID)", message: "Grant exchanged, session expires_at=\(updated.expiresAt)")
    }

    nonisolated private static func extractState(from authURLString: String) -> String {
        guard let components = URLComponents(string: authURLString),
              let cbValue = components.queryItems?.first(where: { $0.name == "cb" })?.value,
              let cbComponents = URLComponents(string: cbValue),
              let state = cbComponents.queryItems?.first(where: { $0.name == "state" })?.value else {
            return ""
        }
        return state
    }

    nonisolated private func getOrCreateSignedSessionClient(for extensionID: String) -> SignedSessionClient? {
        if let existing = sessionLock.withLock({ signedSessionClients[extensionID] }) {
            return existing
        }

        guard let config = Self.loadSignedSessionConfig(for: extensionID) else {
            return nil
        }
        let record = Self.loadSignedSessionRecord(for: extensionID)
        let client = makeSignedSessionClient(config: config, record: record, extensionID: extensionID)
        sessionLock.withLock {
            signedSessionClients[extensionID] = client
        }
        return client
    }

    nonisolated private func storePendingAuth(_ value: (authURL: String, callbackURL: String, state: String), for extensionID: String) {
        sessionLock.withLock {
            pendingAuthState[extensionID] = value
        }
        Task { @MainActor [weak self] in
            self?.pendingVerificationURL = URL(string: value.authURL)
            self?.pendingVerificationExtensionID = extensionID
        }
    }

    nonisolated private func cachedPendingAuth(for extensionID: String) -> (authURL: String, callbackURL: String, state: String)? {
        sessionLock.withLock {
            pendingAuthState[extensionID]
        }
    }

    nonisolated private func saveSignedSessionConfig(_ config: SignedSessionConfig, for extensionID: String) {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: Self.sessionConfigKey(for: extensionID))
        }
    }

    nonisolated private static func loadSignedSessionConfig(for extensionID: String) -> SignedSessionConfig? {
        guard let data = UserDefaults.standard.data(forKey: sessionConfigKey(for: extensionID)) else {
            return nil
        }
        return try? JSONDecoder().decode(SignedSessionConfig.self, from: data)
    }

    nonisolated private static func saveSignedSessionRecord(_ record: SignedSessionRecord, for extensionID: String) {
        if let data = try? JSONEncoder().encode(record) {
            UserDefaults.standard.set(data, forKey: Self.sessionRecordKey(for: extensionID))
        }
    }

    nonisolated private static func loadSignedSessionRecord(for extensionID: String) -> SignedSessionRecord {
        guard let data = UserDefaults.standard.data(forKey: sessionRecordKey(for: extensionID)),
              let record = try? JSONDecoder().decode(SignedSessionRecord.self, from: data) else {
            return SignedSessionRecord()
        }
        return record
    }

    nonisolated private static func settingsKey(extensionID: String, field: String) -> String {
        "\(settingsPrefix)\(extensionID).\(field)"
    }

    func customEndpoint(for extensionID: String) -> String {
        UserDefaults.standard.string(forKey: Self.settingsKey(extensionID: extensionID, field: "customEndpoint")) ?? ""
    }

    func setCustomEndpoint(_ value: String, for extensionID: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = Self.settingsKey(extensionID: extensionID, field: "customEndpoint")
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(trimmed, forKey: key)
        }
        objectWillChange.send()
        appendLog(level: "INFO", category: "SETTINGS:\(extensionID)", message: "customEndpoint = \(trimmed.isEmpty ? "(cleared)" : trimmed)")
    }

    func customEndpointApiKey(for extensionID: String) -> String {
        UserDefaults.standard.string(forKey: Self.settingsKey(extensionID: extensionID, field: "customEndpointApiKey")) ?? ""
    }

    func setCustomEndpointApiKey(_ value: String, for extensionID: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = Self.settingsKey(extensionID: extensionID, field: "customEndpointApiKey")
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(trimmed, forKey: key)
        }
        objectWillChange.send()
        appendLog(level: "INFO", category: "SETTINGS:\(extensionID)", message: "customEndpointApiKey = \(trimmed.isEmpty ? "(cleared)" : "(set, \(trimmed.count) chars)")")
    }

    nonisolated private static func buildSettingsJSON(for extensionID: String) -> (json: String, redacted: String) {
        let defaults = UserDefaults.standard
        let endpoint = (defaults.string(forKey: settingsKey(extensionID: extensionID, field: "customEndpoint")) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let apiKey = (defaults.string(forKey: settingsKey(extensionID: extensionID, field: "customEndpointApiKey")) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var payload: [String: Any] = [:]
        var redacted: [String: Any] = [:]

        if !endpoint.isEmpty {
            payload["customEndpoint"] = endpoint
            redacted["customEndpoint"] = endpoint
        }
        if !apiKey.isEmpty {
            payload["customEndpointApiKey"] = apiKey
            redacted["customEndpointApiKey"] = "***"
        }

        return (encodeJSON(payload), encodeJSON(redacted))
    }

    func clearDebugLog() {
        logLock.withLock {
            rawLogEntries.removeAll()
        }
        debugLogEntries.removeAll()
        lastSavedLogURL = nil
    }

    func debugLogText() -> String {
        let snapshot = logLock.withLock {
            rawLogEntries
        }
        return snapshot.joined(separator: "\n")
    }

    func saveDebugLogToFile() throws -> URL {
        let docsURL = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let logsDir = docsURL.appendingPathComponent("Logs", isDirectory: true)
        if !fm.fileExists(atPath: logsDir.path) {
            try fm.createDirectory(at: logsDir, withIntermediateDirectories: true)
        }

        let stamp = Self.fileNameDateFormatter.string(from: Date())
        let fileURL = logsDir.appendingPathComponent("extension_log_\(stamp).txt")
        let content = debugLogText()
        let body = content.isEmpty ? "[\(Self.logTimestampFormatter.string(from: Date()))] [INFO] Журнал пуст.\n" : content + "\n"
        try body.write(to: fileURL, atomically: true, encoding: .utf8)
        lastSavedLogURL = fileURL
        appendLog(level: "INFO", category: "LOG", message: "Лог сохранён: \(fileURL.path)")
        return fileURL
    }

    nonisolated private func appendLog(level: String, category: String, message: String) {
        let stamp = Self.logTimestampFormatter.string(from: Date())
        let line = "[\(stamp)] [\(level)] [\(category)] \(message)"
        let snapshot: [String] = logLock.withLock {
            rawLogEntries.append(line)
            if rawLogEntries.count > maxLogEntries {
                rawLogEntries.removeFirst(rawLogEntries.count - maxLogEntries)
            }
            return rawLogEntries
        }
        Task { @MainActor [weak self] in
            self?.debugLogEntries = snapshot
        }
    }

    nonisolated private func truncateForLog(_ text: String, limit: Int = 8000) -> String {
        if text.count <= limit { return text }
        let prefix = text.prefix(limit)
        return "\(prefix)\n... [truncated, total \(text.count) chars]"
    }

    // MARK: - Search & Merge

    func search(
        query: String,
        using extensions: [InstalledExtension],
        store: ExtensionStore
    ) async -> [RemoteTrackCandidate] {
        activeStore = store
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !extensions.isEmpty else {
            return []
        }

        isSearching = true
        lastStatus = nil
        activeOperationStatus = "Поиск треков..."
        defer {
            isSearching = false
            activeOperationStatus = nil
        }

        appendLog(level: "INFO", category: "SEARCH", message: "Старт поиска query=\"\(trimmed)\", плагинов: \(extensions.map(\.id).joined(separator: ", "))")

        var rawResults: [RemoteTrackCandidate] = []
        var rawLyricsIDs: Set<String> = []
        var failedCount = 0

        for ext in extensions {
            activeOperationStatus = "Поиск в \(ext.displayName)..."
            guard let script = store.readEntryScript(for: ext), !script.isEmpty else {
                failedCount += 1
                appendLog(level: "ERROR", category: ext.id, message: "Не удалось прочитать JS-скрипт плагина.")
                continue
            }
            lastSearchExtensions[ext.id] = ext
            ensureSignedSessionConfigured(for: ext, store: store)

            do {
                let (items, lyricsIDs) = try await executeSearch(query: trimmed, script: script, ext: ext)
                rawLyricsIDs.formUnion(lyricsIDs)
                appendLog(level: "INFO", category: ext.id, message: "Поиск завершён, получено кандидатов: \(items.count), с текстом: \(lyricsIDs.count)")
                rawResults.append(contentsOf: items)
            } catch {
                failedCount += 1
                lastStatus = "Ошибка \(ext.displayName): \(error.localizedDescription)"
                appendLog(level: "ERROR", category: ext.id, message: "Ошибка поиска: \(error.localizedDescription)")
            }
        }

        let (merged, mergedLyricsIDs) = Self.mergeCandidates(rawResults, lyricsIDs: rawLyricsIDs)
        if !mergedLyricsIDs.isEmpty {
            lyricsAvailableCandidateIDs.formUnion(mergedLyricsIDs)
        }

        if merged.isEmpty && failedCount > 0 && lastStatus == nil {
            lastStatus = "Плагины не вернули результатов (ошибок: \(failedCount))."
        } else if !merged.isEmpty {
            lastStatus = "Найдено треков: \(merged.count) (из \(rawResults.count) записей)."
        }

        appendLog(level: "INFO", category: "SEARCH", message: "Объединено: \(rawResults.count) -> \(merged.count) уникальных треков")
        return merged
    }

    nonisolated private static func normalizeMergeKey(artist: String, title: String) -> String {
        func clean(_ value: String) -> String {
            value
                .lowercased()
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        }
        return "\(clean(artist))||\(clean(title))"
    }

    nonisolated private static func mergeCandidates(
        _ raw: [RemoteTrackCandidate],
        lyricsIDs: Set<String>
    ) -> ([RemoteTrackCandidate], Set<String>) {
        var order: [String] = []
        var groups: [String: [RemoteTrackCandidate]] = [:]

        for item in raw {
            let key = normalizeMergeKey(artist: item.artist, title: item.title)
            if groups[key] == nil {
                order.append(key)
            }
            groups[key, default: []].append(item)
        }

        var mergedList: [RemoteTrackCandidate] = []
        var outLyricsIDs: Set<String> = []

        for key in order {
            guard let items = groups[key], let primary = items.first else { continue }

            var sourcesByExt: [String: RemoteTrackSource] = [:]
            var sourceOrder: [String] = []
            var bestPreview: String?
            var bestArtwork: String?
            var bestReleaseDate: String?
            var bestAlbum = primary.album
            var bestDuration = primary.duration
            var anyHasLyrics = false

            for item in items {
                let itemHasLyrics = lyricsIDs.contains(item.id)
                if itemHasLyrics { anyHasLyrics = true }

                let itemPreview = item.effectivePreviewURL?.trimmingCharacters(in: .whitespacesAndNewlines)
                if bestPreview == nil, let p = itemPreview, !p.isEmpty {
                    bestPreview = p
                }
                if bestArtwork == nil, let a = item.artworkURL, !a.isEmpty {
                    bestArtwork = a
                }
                if bestReleaseDate == nil, let d = item.releaseDate, !d.isEmpty {
                    bestReleaseDate = d
                }
                if bestAlbum.isEmpty, !item.album.isEmpty {
                    bestAlbum = item.album
                }
                if bestDuration <= 0, item.duration > 0 {
                    bestDuration = item.duration
                }

                let src = RemoteTrackSource(
                    id: item.id,
                    extensionID: item.extensionID,
                    downloadURL: item.downloadURL,
                    qualityBadge: item.qualityBadge,
                    fileExtension: item.fileExtension,
                    headers: item.headers,
                    artworkURL: item.artworkURL,
                    releaseDate: item.releaseDate,
                    previewURL: (itemPreview?.isEmpty == false) ? itemPreview : nil,
                    hasLyrics: itemHasLyrics
                )
                if sourcesByExt[item.extensionID] == nil {
                    sourceOrder.append(item.extensionID)
                    sourcesByExt[item.extensionID] = src
                } else if let existing = sourcesByExt[item.extensionID] {
                    let mergedSrc = RemoteTrackSource(
                        id: existing.id,
                        extensionID: existing.extensionID,
                        downloadURL: existing.downloadURL,
                        qualityBadge: existing.qualityBadge,
                        fileExtension: existing.fileExtension,
                        headers: existing.headers ?? src.headers,
                        artworkURL: existing.artworkURL ?? src.artworkURL,
                        releaseDate: existing.releaseDate ?? src.releaseDate,
                        previewURL: existing.previewURL ?? src.previewURL,
                        hasLyrics: existing.hasLyrics || src.hasLyrics
                    )
                    sourcesByExt[item.extensionID] = mergedSrc
                }
            }

            let orderedSources = sourceOrder.compactMap { sourcesByExt[$0] }
            let mergedCandidate = RemoteTrackCandidate(
                id: primary.id,
                extensionID: primary.extensionID,
                title: primary.title,
                artist: primary.artist,
                album: bestAlbum,
                duration: bestDuration,
                qualityBadge: primary.qualityBadge,
                fileExtension: primary.fileExtension,
                downloadURL: primary.downloadURL,
                headers: primary.headers,
                artworkURL: bestArtwork ?? primary.artworkURL,
                releaseDate: bestReleaseDate ?? primary.releaseDate,
                previewURL: bestPreview ?? primary.previewURL,
                sources: orderedSources
            )

            if anyHasLyrics {
                outLyricsIDs.insert(mergedCandidate.id)
            }
            mergedList.append(mergedCandidate)
        }

        return (mergedList, outLyricsIDs)
    }

    // MARK: - Download Queue & Cross-Plugin Fallback

    func enqueueDownloads(
        _ candidates: [RemoteTrackCandidate],
        to tracksDirectory: URL,
        store: ExtensionStore,
        quality: DownloadQualityOption? = nil,
        preferredExtensionID: String? = nil,
        allowFallback: Bool? = nil,
        replaceExistingURL: URL? = nil,
        onTrackFinished: (@MainActor (Result<URL, Error>) -> Void)? = nil
    ) {
        guard !candidates.isEmpty else { return }
        activeStore = store
        let resolvedQuality = quality ?? selectedDownloadQuality
        let resolvedFallback = allowFallback ?? autoFallbackEnabled

        for (index, candidate) in candidates.enumerated() {
            clearDownloadError(for: candidate.id)
            clearCancellationFlag(for: candidate.id)
            let replaceURL = (index == 0) ? replaceExistingURL : nil
            let item = QueuedDownloadItem(
                id: UUID(),
                candidate: candidate,
                tracksDirectory: tracksDirectory,
                quality: resolvedQuality,
                preferredExtensionID: preferredExtensionID,
                allowFallback: resolvedFallback,
                replaceExistingURL: replaceURL,
                completion: { result in
                    Task { @MainActor in
                        onTrackFinished?(result)
                    }
                }
            )
            downloadQueue.append(item)
            queuedCandidateIDs.insert(candidate.id)
            downloadingCandidateIDs.insert(candidate.id)
        }
        queuedDownloadCount = downloadQueue.count
        startQueueProcessorIfNeeded()
    }

    private func startQueueProcessorIfNeeded() {
        guard queueProcessorTask == nil else { return }
        queueProcessorTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.queueProcessorTask = nil
                self.activeDownloadTask = nil
                self.activeDownloadCandidateID = nil
                self.activeDownloadProgress = nil
                self.queuedDownloadCount = 0
                self.queuedCandidateIDs.removeAll()
                self.activeOperationStatus = nil
            }

            while !self.downloadQueue.isEmpty {
                let next = self.downloadQueue.removeFirst()
                self.queuedCandidateIDs.remove(next.candidate.id)
                self.queuedDownloadCount = self.downloadQueue.count

                if self.isCandidateCancelled(next.candidate.id) {
                    self.clearCancellationFlag(for: next.candidate.id)
                    self.downloadingCandidateIDs.remove(next.candidate.id)
                    next.completion(.failure(CancellationError()))
                    continue
                }

                self.activeDownloadCandidateID = next.candidate.id
                self.activeDownloadProgress = 0.01

                let task = Task<URL, Error> {
                    try await self.downloadTrack(
                        next.candidate,
                        to: next.tracksDirectory,
                        store: self.activeStore,
                        quality: next.quality,
                        preferredExtensionID: next.preferredExtensionID,
                        allowFallback: next.allowFallback,
                        replaceExistingURL: next.replaceExistingURL
                    )
                }
                self.activeDownloadTask = task

                do {
                    let savedURL = try await task.value
                    self.activeDownloadTask = nil
                    self.failedDownloadErrors.removeValue(forKey: next.candidate.id)
                    next.completion(.success(savedURL))
                } catch is CancellationError {
                    self.activeDownloadTask = nil
                    self.failedDownloadErrors.removeValue(forKey: next.candidate.id)
                    next.completion(.failure(CancellationError()))
                } catch {
                    self.activeDownloadTask = nil
                    if !self.isCandidateCancelled(next.candidate.id) {
                        let info = Self.buildFailureInfo(
                            for: next.candidate.id,
                            error: error,
                            quality: next.quality,
                            autoFallback: next.allowFallback
                        )
                        self.failedDownloadErrors[next.candidate.id] = info
                    }
                    next.completion(.failure(error))
                }
            }
        }
    }

    private func orderedSources(
        for candidate: RemoteTrackCandidate,
        preferredExtensionID: String?,
        allowFallback: Bool
    ) -> [RemoteTrackSource] {
        let all = candidate.allSources
        guard let preferredExtensionID, !preferredExtensionID.isEmpty else {
            return allowFallback ? all : Array(all.prefix(1))
        }
        if let preferred = all.first(where: { $0.extensionID == preferredExtensionID }) {
            if !allowFallback {
                return [preferred]
            }
            let rest = all.filter { $0.extensionID != preferredExtensionID }
            return [preferred] + rest
        }
        return allowFallback ? all : Array(all.prefix(1))
    }

    func downloadTrack(
        _ candidate: RemoteTrackCandidate,
        to tracksDirectory: URL,
        store: ExtensionStore? = nil,
        quality: DownloadQualityOption? = nil,
        preferredExtensionID: String? = nil,
        allowFallback: Bool? = nil,
        replaceExistingURL: URL? = nil
    ) async throws -> URL {
        if let store {
            activeStore = store
        }
        let resolvedQuality = quality ?? selectedDownloadQuality
        let resolvedFallback = allowFallback ?? autoFallbackEnabled
        let resolvedStore = store ?? activeStore

        clearDownloadError(for: candidate.id)
        clearCancellationFlag(for: candidate.id)
        downloadingCandidateIDs.insert(candidate.id)
        activeDownloadCandidateID = candidate.id
        activeDownloadProgress = 0.02
        activeOperationStatus = "Подготовка загрузки «\(candidate.title)»..."
        defer {
            downloadingCandidateIDs.remove(candidate.id)
            if activeDownloadCandidateID == candidate.id {
                activeDownloadCandidateID = nil
            }
            if downloadingCandidateIDs.isEmpty && downloadQueue.isEmpty {
                activeDownloadProgress = nil
                activeOperationStatus = nil
            }
            cancelLock.withLock {
                if currentBridgeCandidateID == candidate.id {
                    currentBridgeCandidateID = nil
                    activeDownloadURLTask = nil
                }
            }
        }

        let sourcesToTry = orderedSources(
            for: candidate,
            preferredExtensionID: preferredExtensionID,
            allowFallback: resolvedFallback
        )

        appendLog(
            level: "INFO",
            category: "DOWNLOAD",
            message: "Старт загрузки id=\(candidate.id), title=\"\(candidate.title)\", artist=\"\(candidate.artist)\", quality=\(resolvedQuality.rawValue), allowFallback=\(resolvedFallback), источники=[\(sourcesToTry.map(\.extensionID).joined(separator: ", "))]"
        )

        if !fm.fileExists(atPath: tracksDirectory.path) {
            try fm.createDirectory(at: tracksDirectory, withIntermediateDirectories: true)
        }

        try Task.checkCancellation()

        let baseName = sanitizedFileName("\(candidate.artist) - \(candidate.title)")
        var lastError: Error?

        for (index, source) in sourcesToTry.enumerated() {
            if isCandidateCancelled(candidate.id) || Task.isCancelled {
                throw CancellationError()
            }

            if index > 0 {
                appendLog(level: "WARN", category: "DOWNLOAD", message: "Автоперебор плагинов: переход на \(source.extensionID)")
                activeOperationStatus = "Переключение на \(source.extensionID)..."
                activeDownloadProgress = 0.05
            }

            do {
                let sourceCandidate = RemoteTrackCandidate(
                    id: source.id,
                    extensionID: source.extensionID,
                    title: candidate.title,
                    artist: candidate.artist,
                    album: candidate.album,
                    duration: candidate.duration,
                    qualityBadge: source.qualityBadge,
                    fileExtension: source.fileExtension,
                    downloadURL: source.downloadURL,
                    headers: source.headers,
                    artworkURL: source.artworkURL ?? candidate.artworkURL,
                    releaseDate: source.releaseDate ?? candidate.releaseDate,
                    previewURL: source.previewURL ?? candidate.effectivePreviewURL,
                    sources: candidate.allSources
                )

                var pluginResult: PluginDownloadResult?
                var savedURL: URL

                if let directURL = URL(string: source.downloadURL),
                   directURL.scheme == "https" || directURL.scheme == "http" {
                    activeOperationStatus = "Скачивание «\(candidate.title)»..."
                    activeDownloadProgress = 0.15
                    savedURL = try await downloadDirectHTTP(
                        url: directURL,
                        candidate: sourceCandidate,
                        to: tracksDirectory,
                        replaceExistingURL: replaceExistingURL
                    )
                } else {
                    let ext = resolvedStore?.installedExtension(id: source.extensionID)
                        ?? lastSearchExtensions[source.extensionID]
                    guard let ext, let script = resolvedStore?.readEntryScript(for: ext), !script.isEmpty else {
                        throw ExtensionError.archiveInvalid("Скрипт плагина «\(source.extensionID)» недоступен.")
                    }

                    ensureSignedSessionConfigured(for: ext, store: resolvedStore)

                    let targetURL: URL
                    if let replaceExistingURL {
                        targetURL = replaceExistingURL.deletingPathExtension().appendingPathExtension("m4a")
                    } else {
                        targetURL = uniqueDestinationURL(in: tracksDirectory, baseName: baseName, fileExtension: "m4a")
                    }

                    let rawTrackID = source.downloadURL.isEmpty ? source.id : source.downloadURL
                    activeDownloadProgress = 0.08
                    activeOperationStatus = "Получение ссылки (\(ext.displayName))..."
                    let result = try await executePluginDownload(
                        candidateID: candidate.id,
                        trackID: rawTrackID,
                        quality: resolvedQuality.rawValue,
                        allowFallback: resolvedFallback,
                        outputPath: targetURL.path,
                        script: script,
                        ext: ext
                    )
                    pluginResult = result
                    savedURL = URL(fileURLWithPath: result.filePath)
                }

                if isCandidateCancelled(candidate.id) || Task.isCancelled {
                    try? fm.removeItem(at: savedURL)
                    throw CancellationError()
                }

                // Separate single-pass lyrics harvesting across plugins if missing
                let existingLyrics = pluginResult?.lyrics?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if existingLyrics.isEmpty, let resolvedStore {
                    if let harvestedLyrics = await fetchLyricsPass(
                        for: candidate,
                        skipExtensionID: source.extensionID,
                        store: resolvedStore
                    ), !harvestedLyrics.isEmpty {
                        if var pr = pluginResult {
                            pr.lyrics = harvestedLyrics
                            pluginResult = pr
                        } else {
                            pluginResult = PluginDownloadResult(
                                filePath: savedURL.path,
                                actualContainer: nil,
                                audioCodec: nil,
                                bitDepth: nil,
                                sampleRate: nil,
                                title: candidate.title,
                                artist: candidate.artist,
                                album: candidate.album,
                                releaseDate: candidate.releaseDate,
                                genre: nil,
                                trackNumber: nil,
                                totalTracks: nil,
                                coverURL: candidate.artworkURL,
                                lyrics: harvestedLyrics
                            )
                        }
                        lyricsAvailableCandidateIDs.insert(candidate.id)
                    }
                } else if !existingLyrics.isEmpty {
                    lyricsAvailableCandidateIDs.insert(candidate.id)
                }

                savedURL = try await finalizeToALACIfNeeded(
                    savedURL: savedURL,
                    baseName: baseName,
                    tracksDirectory: tracksDirectory,
                    replaceExistingURL: replaceExistingURL,
                    candidate: sourceCandidate,
                    pluginResult: pluginResult
                )

                activeDownloadProgress = 1.0
                lastStatus = "Сохранено: \(savedURL.lastPathComponent)"
                appendLog(level: "INFO", category: "DOWNLOAD", message: "Успешно скачано через \(source.extensionID): \(savedURL.path)")
                return savedURL
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                appendLog(level: "ERROR", category: "DOWNLOAD", message: "Сбой источника \(source.extensionID): \(error.localizedDescription)")
                if case SignedSessionError.verificationRequired = error, !resolvedFallback {
                    throw error
                }
            }
        }

        throw lastError ?? ExtensionError.fileWriteFailed("Не удалось скачать трек ни с одного из доступных источников.")
    }

    // MARK: - Separate Single-Pass Lyrics Fetch

    private func fetchLyricsPass(
        for candidate: RemoteTrackCandidate,
        skipExtensionID: String,
        store: ExtensionStore
    ) async -> String? {
        activeOperationStatus = "Поиск текста песни..."
        let candidateSources = candidate.allSources.filter { $0.extensionID != skipExtensionID }
        let enabledExts = store.enabledDownloadExtensions

        var targets: [(InstalledExtension, String)] = []
        var visitedIDs: Set<String> = []

        for src in candidateSources {
            guard !visitedIDs.contains(src.extensionID),
                  let ext = store.installedExtension(id: src.extensionID) ?? lastSearchExtensions[src.extensionID] else {
                continue
            }
            visitedIDs.insert(ext.id)
            let rawID = src.downloadURL.isEmpty ? src.id : src.downloadURL
            targets.append((ext, rawID))
        }

        for ext in enabledExts {
            guard ext.id != skipExtensionID, !visitedIDs.contains(ext.id) else { continue }
            visitedIDs.insert(ext.id)
            targets.append((ext, ""))
        }

        for (ext, trackID) in targets {
            if isCandidateCancelled(candidate.id) || Task.isCancelled {
                return nil
            }
            guard let script = store.readEntryScript(for: ext), !script.isEmpty else { continue }
            ensureSignedSessionConfigured(for: ext, store: store)

            appendLog(level: "INFO", category: "LYRICS:\(ext.id)", message: "Поиск текста для «\(candidate.artist) - \(candidate.title)»")
            if let lrc = await executeLyricsLookup(
                script: script,
                ext: ext,
                trackID: trackID,
                title: candidate.title,
                artist: candidate.artist,
                album: candidate.album,
                duration: candidate.duration
            ) {
                let cleaned = lrc.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    appendLog(level: "INFO", category: "LYRICS:\(ext.id)", message: "Текст найден (\(cleaned.count) симв.)")
                    return cleaned
                }
            }
        }

        appendLog(level: "INFO", category: "LYRICS", message: "Текст не найден ни в одном плагине.")
        return nil
    }

    private func executeLyricsLookup(
        script: String,
        ext: InstalledExtension,
        trackID: String,
        title: String,
        artist: String,
        album: String,
        duration: TimeInterval
    ) async -> String? {
        await withCheckedContinuation { continuation in
            workerQueue.async { [weak self] in
                guard let self, let context = JSContext() else {
                    continuation.resume(returning: nil)
                    return
                }
                context.exceptionHandler = { _, exception in
                    let msg = exception?.toString() ?? "Unknown JS exception"
                    self.appendLog(level: "WARN", category: "LYRICS:\(ext.id)", message: "JS exception: \(msg)")
                }

                self.installHostBridge(into: context, extensionID: ext.id, reportDownloadProgress: false)
                context.evaluateScript(script)

                let settings = Self.buildSettingsJSON(for: ext.id)
                let escapedTrackID = Self.jsonLiteral(trackID)
                let escapedTitle = Self.jsonLiteral(title)
                let escapedArtist = Self.jsonLiteral(artist)
                let escapedAlbum = Self.jsonLiteral(album)
                let durInt = Int(duration.rounded())

                let invocation = """
                (function() {
                    var ext = globalThis.__registeredExtension;
                    if (ext && typeof ext.initialize === 'function') {
                        try { ext.initialize(\(settings.json)); } catch (e) {}
                    }
                    if (!ext) return "";
                    var tid = \(escapedTrackID);
                    var meta = { title: \(escapedTitle), artist: \(escapedArtist), album: \(escapedAlbum), duration: \(durInt) };
                    var res = null;
                    try {
                        if (typeof ext.getLyrics === 'function') {
                            res = tid ? ext.getLyrics(tid, meta) : ext.getLyrics(meta);
                        } else if (typeof ext.fetchLyrics === 'function') {
                            res = tid ? ext.fetchLyrics(tid, meta) : ext.fetchLyrics(meta);
                        } else if (typeof ext.getLyricsLRC === 'function') {
                            res = ext.getLyricsLRC(meta.artist, meta.title, meta.album, meta.duration);
                        }
                    } catch (e) {
                        return "";
                    }
                    if (!res) return "";
                    if (typeof res === 'string') return res;
                    return res.synced_lyrics || res.lrc || res.lyrics || res.lyrics_lrc || "";
                })();
                """

                let text = context.evaluateScript(invocation)?.toString()
                if let text, text != "null", text != "undefined", !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    continuation.resume(returning: text)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func finalizeToALACIfNeeded(
        savedURL: URL,
        baseName: String,
        tracksDirectory: URL,
        replaceExistingURL: URL?,
        candidate: RemoteTrackCandidate,
        pluginResult: PluginDownloadResult?
    ) async throws -> URL {
        guard fm.fileExists(atPath: savedURL.path) else {
            appendLog(level: "ERROR", category: "ALAC", message: "Исходный файл не найден: \(savedURL.path)")
            throw ExtensionError.fileWriteFailed("Итоговый файл не найден после загрузки.")
        }

        let sourceSize = (try? fm.attributesOfItem(atPath: savedURL.path)[.size] as? Int64) ?? 0
        appendLog(level: "INFO", category: "ALAC", message: "Старт финализации: source=\"\(savedURL.path)\", ext=\(savedURL.pathExtension.lowercased()), size=\(sourceSize) bytes")

        let destinationURL: URL
        if let replaceExistingURL {
            destinationURL = replaceExistingURL.deletingPathExtension().appendingPathExtension("m4a")
        } else {
            destinationURL = uniqueDestinationURL(in: tracksDirectory, baseName: baseName, fileExtension: "m4a")
        }

        activeDownloadProgress = 0.88
        activeOperationStatus = "Конвертация в ALAC..."

        let isAlreadyALAC = await ALACConverterBridge.isALACFile(url: savedURL)
        appendLog(level: "INFO", category: "ALAC", message: "Проверка кодека источника: isAlreadyALAC=\(isAlreadyALAC)")

        let metadataItems = await buildMetadataItems(candidate: candidate, pluginResult: pluginResult)
        appendLog(level: "INFO", category: "ALAC", message: "Подготовлено метаданных AVMetadataItem: \(metadataItems.count)")

        if isAlreadyALAC && metadataItems.isEmpty {
            if savedURL.standardizedFileURL != destinationURL.standardizedFileURL {
                if let replaceExistingURL, fm.fileExists(atPath: replaceExistingURL.path) {
                    try? fm.removeItem(at: replaceExistingURL)
                }
                if fm.fileExists(atPath: destinationURL.path) {
                    try? fm.removeItem(at: destinationURL)
                }
                try fm.moveItem(at: savedURL, to: destinationURL)
            }
            activeDownloadProgress = 0.98
            activeOperationStatus = "Финализация ALAC..."
            appendLog(level: "INFO", category: "ALAC", message: "Файл уже ALAC без доп. тегов, перемещён в \(destinationURL.path)")
            return destinationURL
        }

        let tempOutputURL = tracksDirectory.appendingPathComponent(".alac_\(UUID().uuidString).m4a")
        defer { try? fm.removeItem(at: tempOutputURL) }

        do {
            try await ALACConverterBridge.convertToALAC(
                sourceURL: savedURL,
                destinationURL: tempOutputURL,
                hintedBitDepth: pluginResult?.bitDepth,
                hintedSampleRate: pluginResult?.sampleRate,
                metadata: metadataItems,
                log: { [weak self] level, msg in
                    self?.appendLog(level: level, category: "ALAC", message: msg)
                }
            )
        } catch {
            appendLog(level: "ERROR", category: "ALAC", message: "Сбой конвертации в ALAC: \(error.localizedDescription)")
            throw error
        }

        let outputSize = (try? fm.attributesOfItem(atPath: tempOutputURL.path)[.size] as? Int64) ?? 0
        let verifiedALAC = await ALACConverterBridge.isALACFile(url: tempOutputURL)
        appendLog(level: verifiedALAC ? "INFO" : "WARN", category: "ALAC", message: "Проверка результата: verifiedALAC=\(verifiedALAC), size=\(outputSize) bytes, temp=\"\(tempOutputURL.lastPathComponent)\"")

        if savedURL.standardizedFileURL != destinationURL.standardizedFileURL {
            try? fm.removeItem(at: savedURL)
        }
        if let replaceExistingURL,
           replaceExistingURL.standardizedFileURL != destinationURL.standardizedFileURL,
           fm.fileExists(atPath: replaceExistingURL.path) {
            try? fm.removeItem(at: replaceExistingURL)
        }
        if fm.fileExists(atPath: destinationURL.path) {
            try? fm.removeItem(at: destinationURL)
        }
        try fm.moveItem(at: tempOutputURL, to: destinationURL)

        activeDownloadProgress = 0.98
        activeOperationStatus = "Финализация ALAC..."
        appendLog(level: "INFO", category: "ALAC", message: "Финализация завершена: destination=\"\(destinationURL.path)\"")
        return destinationURL
    }

    private func buildMetadataItems(
        candidate: RemoteTrackCandidate,
        pluginResult: PluginDownloadResult?
    ) async -> [AVMetadataItem] {
        var items: [AVMetadataItem] = []

        func addString(_ identifier: AVMetadataIdentifier, value: String?) {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty else { return }
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = trimmed as NSString
            items.append(item)
        }

        addString(.commonIdentifierTitle, value: pluginResult?.title ?? candidate.title)
        addString(.commonIdentifierArtist, value: pluginResult?.artist ?? candidate.artist)
        addString(.commonIdentifierAlbumName, value: pluginResult?.album ?? candidate.album)
        addString(.commonIdentifierCreationDate, value: pluginResult?.releaseDate ?? candidate.releaseDate)
        addString(.iTunesMetadataUserGenre, value: pluginResult?.genre)
        addString(.iTunesMetadataLyrics, value: pluginResult?.lyrics)

        if let trackNumber = pluginResult?.trackNumber, trackNumber > 0 {
            let total = pluginResult?.totalTracks ?? 0
            let trkn = AVMutableMetadataItem()
            trkn.identifier = .iTunesMetadataTrackNumber
            trkn.dataType = kCMMetadataBaseDataType_RawData as String
            var bytes: [UInt8] = [0, 0,
                                  UInt8((trackNumber >> 8) & 0xFF), UInt8(trackNumber & 0xFF),
                                  UInt8((total >> 8) & 0xFF), UInt8(total & 0xFF),
                                  0, 0]
            trkn.value = Data(bytes: &bytes, count: bytes.count) as NSData
            items.append(trkn)
        }

        let coverURLString = (pluginResult?.coverURL ?? candidate.artworkURL)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let coverURLString, !coverURLString.isEmpty, let coverURL = URL(string: coverURLString) {
            do {
                var req = URLRequest(url: coverURL, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
                req.setValue("LosslessPlayer/1.0", forHTTPHeaderField: "User-Agent")
                let (data, resp) = try await URLSession.shared.data(for: req)
                if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty {
                    let artwork = AVMutableMetadataItem()
                    artwork.identifier = .commonIdentifierArtwork
                    artwork.dataType = kCMMetadataBaseDataType_JPEG as String
                    if let mime = http.mimeType?.lowercased(), mime.contains("png") {
                        artwork.dataType = kCMMetadataBaseDataType_PNG as String
                    }
                    artwork.value = data as NSData
                    items.append(artwork)
                    appendLog(level: "INFO", category: "META", message: "Обложка загружена: \(data.count) bytes")
                } else {
                    appendLog(level: "WARN", category: "META", message: "Обложка не загружена (HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0))")
                }
            } catch {
                appendLog(level: "WARN", category: "META", message: "Ошибка загрузки обложки: \(error.localizedDescription)")
            }
        }

        return items
    }

    private func downloadDirectHTTP(
        url: URL,
        candidate: RemoteTrackCandidate,
        to tracksDirectory: URL,
        replaceExistingURL: URL?
    ) async throws -> URL {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
        request.setValue("LosslessPlayer/1.0", forHTTPHeaderField: "User-Agent")
        candidate.headers?.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }

        appendLog(
            level: "INFO",
            category: "HTTP-DIRECT",
            message: "REQUEST GET \(url.absoluteString)\nHeaders: \(Self.encodeJSON(request.allHTTPHeaderFields ?? [:]))"
        )

        let (tempURL, response) = try await URLSession.shared.download(for: request)
        defer { try? fm.removeItem(at: tempURL) }

        if let http = response as? HTTPURLResponse {
            appendLog(
                level: "INFO",
                category: "HTTP-DIRECT",
                message: "RESPONSE \(http.statusCode) \(url.absoluteString)\nHeaders: \(Self.encodeJSON(Self.stringifyHeaders(http.allHeaderFields)))"
            )
            if !(200...299).contains(http.statusCode) {
                throw ExtensionError.badHTTPStatus(http.statusCode)
            }
        }

        let fileExt = resolvedFileExtension(for: candidate, response: response, sourceURL: url)
        let baseName = sanitizedFileName("\(candidate.artist) - \(candidate.title)")
        let destinationURL: URL
        if let replaceExistingURL {
            destinationURL = replaceExistingURL.deletingPathExtension().appendingPathExtension(fileExt)
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
        } else {
            destinationURL = uniqueDestinationURL(in: tracksDirectory, baseName: baseName, fileExtension: fileExt)
        }
        try fm.moveItem(at: tempURL, to: destinationURL)
        return destinationURL
    }

    private func executeSearch(
        query: String,
        script: String,
        ext: InstalledExtension
    ) async throws -> ([RemoteTrackCandidate], Set<String>) {
        try await withCheckedThrowingContinuation { continuation in
            workerQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: ([], []))
                    return
                }
                guard let context = JSContext() else {
                    continuation.resume(returning: ([], []))
                    return
                }

                var jsErrorMessage: String?
                context.exceptionHandler = { _, exception in
                    let msg = exception?.toString() ?? "Unknown JS exception"
                    jsErrorMessage = msg
                    self.appendLog(level: "ERROR", category: "JS:\(ext.id)", message: "EXCEPTION: \(msg)")
                }

                self.installHostBridge(into: context, extensionID: ext.id, reportDownloadProgress: false)
                context.evaluateScript(script)

                if let jsErrorMessage {
                    continuation.resume(throwing: ExtensionError.archiveInvalid(jsErrorMessage))
                    return
                }

                let settings = Self.buildSettingsJSON(for: ext.id)
                self.appendLog(level: "DEBUG", category: "JS:\(ext.id)", message: "initialize(\(settings.redacted))")
                _ = context.evaluateScript("""
                (function() {
                    var ext = globalThis.__registeredExtension;
                    if (ext && typeof ext.initialize === 'function') {
                        try { ext.initialize(\(settings.json)); } catch (e) { log.error("initialize failed: " + e); }
                    }
                })();
                """)

                let escapedQuery = Self.jsonLiteral(query)
                let invocation = """
                (function() {
                    var ext = globalThis.__registeredExtension;
                    var result = null;
                    if (ext && typeof ext.searchTracks === 'function') {
                        result = ext.searchTracks(\(escapedQuery), 50);
                    } else if (ext && typeof ext.customSearch === 'function') {
                        result = ext.customSearch(\(escapedQuery), { filter: "track", limit: 50 });
                    } else if (typeof searchTracks === 'function') {
                        result = searchTracks(\(escapedQuery), 50);
                    } else if (typeof search === 'function') {
                        result = search(\(escapedQuery));
                    }
                    return JSON.stringify(result || []);
                })();
                """

                if let rawValue = context.evaluateScript(invocation),
                   let jsonString = rawValue.toString(),
                   jsonString != "null",
                   jsonString != "undefined",
                   let data = jsonString.data(using: .utf8) {
                    self.appendLog(
                        level: "DEBUG",
                        category: "JS:\(ext.id)",
                        message: "searchTracks RAW RESULT: \(self.truncateForLog(jsonString))"
                    )
                    let parsed = Self.parseCandidates(from: data, extensionID: ext.id)
                    continuation.resume(returning: parsed)
                    return
                }

                if let jsErrorMessage {
                    if jsErrorMessage.contains("VERIFY_REQUIRED"),
                       let authURL = self.cachedPendingAuth(for: ext.id)?.authURL {
                        continuation.resume(throwing: SignedSessionError.verificationRequired(authURL))
                    } else {
                        continuation.resume(throwing: ExtensionError.fileWriteFailed(jsErrorMessage))
                    }
                    return
                }

                continuation.resume(returning: ([], []))
            }
        }
    }

    private func executePluginDownload(
        candidateID: String,
        trackID: String,
        quality: String,
        allowFallback: Bool,
        outputPath: String,
        script: String,
        ext: InstalledExtension
    ) async throws -> PluginDownloadResult {
        try await withCheckedThrowingContinuation { continuation in
            workerQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: ExtensionError.archiveInvalid("Runtime released."))
                    return
                }
                if self.isCandidateCancelled(candidateID) {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard let context = JSContext() else {
                    continuation.resume(throwing: ExtensionError.archiveInvalid("Не удалось создать JSContext."))
                    return
                }

                self.cancelLock.withLock {
                    self.currentBridgeCandidateID = candidateID
                }

                var jsErrorMessage: String?
                context.exceptionHandler = { _, exception in
                    let msg = exception?.toString() ?? "Unknown JS exception"
                    jsErrorMessage = msg
                    self.appendLog(level: "ERROR", category: "JS:\(ext.id)", message: "EXCEPTION: \(msg)")
                }

                self.installHostBridge(
                    into: context,
                    extensionID: ext.id,
                    displayName: ext.displayName,
                    activeCandidateID: candidateID
                )
                context.evaluateScript(script)

                if let jsErrorMessage {
                    continuation.resume(throwing: ExtensionError.archiveInvalid(jsErrorMessage))
                    return
                }

                let progressBlock: @convention(block) (Double) -> Void = { [weak self] percent in
                    let clampedPercent = max(0.0, min(100.0, percent))
                    let p = Int(clampedPercent.rounded())
                    let unified = 0.12 + (clampedPercent / 100.0) * 0.74
                    self?.setDownloadProgress(unified, status: "Загрузка (\(ext.displayName)): \(p)%")
                }
                context.setObject(progressBlock, forKeyedSubscript: "__reportProgress" as NSString)

                let escapedID = Self.jsonLiteral(trackID)
                let escapedQuality = Self.jsonLiteral(quality)
                let escapedPath = Self.jsonLiteral(outputPath)
                let settings = Self.buildSettingsJSON(for: ext.id)
                let fallbackLiteral = allowFallback ? "true" : "false"

                self.appendLog(
                    level: "INFO",
                    category: "JS:\(ext.id)",
                    message: "initialize(\(settings.redacted)) + CALL download(trackID=\(escapedID), quality=\(escapedQuality), allowFallback=\(fallbackLiteral), outputPath=\(escapedPath))"
                )

                let invocation = """
                (function() {
                    var ext = globalThis.__registeredExtension;
                    if (ext && typeof ext.initialize === 'function') {
                        try { ext.initialize(\(settings.json)); } catch (e) { log.error("initialize failed: " + e); }
                    }
                    if (!ext || typeof ext.download !== 'function') {
                        return JSON.stringify({ success: false, error_message: "Плагин не реализует метод download()." });
                    }
                    var res = ext.download(\(escapedID), \(escapedQuality), \(escapedPath), function(p) {
                        log.debug("download progress: " + p + "%");
                        __reportProgress(Number(p || 0));
                    }, { allowFallback: \(fallbackLiteral) });
                    return JSON.stringify(res || { success: false, error_message: "Пустой ответ от download()." });
                })();
                """

                let raw = context.evaluateScript(invocation)?.toString() ?? ""
                self.appendLog(
                    level: "INFO",
                    category: "JS:\(ext.id)",
                    message: "download() RAW RESULT: \(self.truncateForLog(raw))"
                )

                if self.isCandidateCancelled(candidateID) {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                guard let data = raw.data(using: .utf8),
                      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    continuation.resume(throwing: ExtensionError.archiveInvalid(jsErrorMessage ?? "Не удалось разобрать ответ плагина."))
                    return
                }

                let success = (dict["success"] as? Bool) ?? false
                if success, let filePath = dict["file_path"] as? String, !filePath.isEmpty {
                    let meta = (dict["metadata"] as? [String: Any]) ?? dict
                    let intFrom: ([String: Any], String) -> Int? = { src, key in
                        if let i = src[key] as? Int, i > 0 { return i }
                        if let d = src[key] as? Double, d > 0 { return Int(d) }
                        if let s = src[key] as? String, let i = Int(s), i > 0 { return i }
                        return nil
                    }
                    let doubleFrom: ([String: Any], String) -> Double? = { src, key in
                        if let d = src[key] as? Double, d > 0 { return d }
                        if let i = src[key] as? Int, i > 0 { return Double(i) }
                        if let s = src[key] as? String, let d = Double(s), d > 0 { return d }
                        return nil
                    }
                    let strFrom: ([String: Any], [String]) -> String? = { src, keys in
                        for k in keys {
                            if let s = src[k] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                return s
                            }
                        }
                        return nil
                    }
                    let result = PluginDownloadResult(
                        filePath: filePath,
                        actualContainer: strFrom(dict, ["actual_container", "container"]),
                        audioCodec: strFrom(dict, ["audio_codec", "codec"]),
                        bitDepth: intFrom(dict, "bit_depth") ?? intFrom(meta, "bit_depth"),
                        sampleRate: doubleFrom(dict, "sample_rate") ?? doubleFrom(meta, "sample_rate"),
                        title: strFrom(meta, ["title", "name"]),
                        artist: strFrom(meta, ["artist", "artist_name", "artists"]),
                        album: strFrom(meta, ["album", "album_name"]),
                        releaseDate: strFrom(meta, ["release_date", "releaseDate", "date"]),
                        genre: strFrom(meta, ["genre"]),
                        trackNumber: intFrom(meta, "track_number") ?? intFrom(meta, "trackNumber"),
                        totalTracks: intFrom(meta, "total_tracks") ?? intFrom(meta, "totalTracks"),
                        coverURL: strFrom(meta, ["cover_url", "artwork_url", "cover"]),
                        lyrics: strFrom(meta, ["lyrics", "synced_lyrics", "lrc"]) ?? strFrom(dict, ["lyrics", "synced_lyrics", "lrc", "lyrics_lrc"])
                    )
                    continuation.resume(returning: result)
                } else {
                    let errorType = (dict["error_type"] as? String) ?? ""
                    let message = (dict["error_message"] as? String) ?? "Не удалось скачать трек."
                    if errorType == "cancelled" {
                        continuation.resume(throwing: CancellationError())
                    } else if errorType == "verification_required" || message.contains("VERIFY_REQUIRED"),
                              let authURL = self.cachedPendingAuth(for: ext.id)?.authURL {
                        continuation.resume(throwing: SignedSessionError.verificationRequired(authURL))
                    } else {
                        let tagged = errorType.isEmpty ? message : "[\(errorType)] \(message)"
                        continuation.resume(throwing: ExtensionError.fileWriteFailed(tagged))
                    }
                }
            }
        }
    }

    nonisolated private func installHostBridge(
        into context: JSContext,
        extensionID: String,
        displayName: String? = nil,
        reportDownloadProgress: Bool = true,
        activeCandidateID: String? = nil
    ) {
        let storagePrefix = "losslessplayer.ext.storage.\(extensionID)."
        let bodyLimit = maxBodyLogLength
        let extLabel = displayName ?? extensionID

        context.evaluateScript("""
        globalThis.__registeredExtension = null;
        function registerExtension(obj) {
            globalThis.__registeredExtension = obj || null;
        }
        var gobackend = {
            checkISRCExists: function() { return { exists: false, filePath: "" }; },
            getAudioQuality: function() { return null; },
            getLyricsLRC: function() { return null; }
        };
        """)

        let btoa: @convention(block) (String) -> String = { input in
            Data(input.utf8).base64EncodedString()
        }
        context.setObject(btoa, forKeyedSubscript: "btoa" as NSString)

        let atob: @convention(block) (String) -> String = { input in
            guard let data = Data(base64Encoded: input),
                  let decoded = String(data: data, encoding: .utf8) else {
                return ""
            }
            return decoded
        }
        context.setObject(atob, forKeyedSubscript: "atob" as NSString)

        let logBridge: @convention(block) (String, String) -> Void = { [weak self] level, message in
            self?.appendLog(level: level.uppercased(), category: "JS:\(extensionID)", message: message)
        }
        context.setObject(logBridge, forKeyedSubscript: "__logBridge" as NSString)
        context.evaluateScript("""
        function __formatLogArgs(args) {
            var out = [];
            for (var i = 0; i < args.length; i++) {
                var item = args[i];
                if (typeof item === 'string') { out.push(item); }
                else {
                    try { out.push(JSON.stringify(item)); }
                    catch (e) { out.push(String(item)); }
                }
            }
            return out.join(' ');
        }
        var log = {
            info: function() { __logBridge("INFO", __formatLogArgs(arguments)); },
            warn: function() { __logBridge("WARN", __formatLogArgs(arguments)); },
            error: function() { __logBridge("ERROR", __formatLogArgs(arguments)); },
            debug: function() { __logBridge("DEBUG", __formatLogArgs(arguments)); }
        };
        var console = {
            log: function() { __logBridge("INFO", __formatLogArgs(arguments)); },
            warn: function() { __logBridge("WARN", __formatLogArgs(arguments)); },
            error: function() { __logBridge("ERROR", __formatLogArgs(arguments)); },
            debug: function() { __logBridge("DEBUG", __formatLogArgs(arguments)); }
        };
        """)

        let storageGet: @convention(block) (String) -> String? = { [weak self] key in
            let value = UserDefaults.standard.string(forKey: storagePrefix + key)
            self?.appendLog(level: "DEBUG", category: "STORAGE:\(extensionID)", message: "GET \"\(key)\" -> \(value != nil ? "(\(value!.count) chars)" : "nil")")
            return value
        }
        let storageSet: @convention(block) (String, String) -> Void = { [weak self] key, value in
            UserDefaults.standard.set(value, forKey: storagePrefix + key)
            self?.appendLog(level: "DEBUG", category: "STORAGE:\(extensionID)", message: "SET \"\(key)\" (\(value.count) chars)")
        }
        context.setObject(storageGet, forKeyedSubscript: "__storageGet" as NSString)
        context.setObject(storageSet, forKeyedSubscript: "__storageSet" as NSString)
        context.evaluateScript("""
        var storage = {
            get: function(key) {
                var raw = __storageGet(String(key));
                if (raw === null || raw === undefined) return null;
                try { return JSON.parse(raw); } catch (e) { return raw; }
            },
            set: function(key, val) {
                __storageSet(String(key), typeof val === 'string' ? val : JSON.stringify(val));
            }
        };
        """)

        let sha256Block: @convention(block) (String) -> String = { input in
            let digest = SHA256.hash(data: Data(input.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        let md5Block: @convention(block) (String) -> String = { input in
            let digest = Insecure.MD5.hash(data: Data(input.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        let randomHexBlock: @convention(block) (Int) -> String = { count in
            let byteCount = max(1, min(count, 64))
            var bytes = [UInt8](repeating: 0, count: byteCount)
            _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        let sleepBlock: @convention(block) (Int) -> Bool = { ms in
            Thread.sleep(forTimeInterval: Double(max(0, ms)) / 1000.0)
            return true
        }
        let isCancelledBlock: @convention(block) () -> Bool = { [weak self] in
            self?.isCandidateCancelled(activeCandidateID) ?? false
        }
        context.setObject(sha256Block, forKeyedSubscript: "__sha256" as NSString)
        context.setObject(md5Block, forKeyedSubscript: "__md5" as NSString)
        context.setObject(randomHexBlock, forKeyedSubscript: "__randomHex" as NSString)
        context.setObject(sleepBlock, forKeyedSubscript: "__sleep" as NSString)
        context.setObject(isCancelledBlock, forKeyedSubscript: "__isDownloadCancelled" as NSString)
        context.evaluateScript("""
        var utils = {
            appUserAgent: function() { return "LosslessPlayer/1.0 (iOS)"; },
            randomUserAgent: function() { return "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"; },
            appVersion: function() { return "1.0.0"; },
            sha256: function(s) { return __sha256(String(s || "")); },
            md5: function(s) { return __md5(String(s || "")); },
            randomHex: function(n) { return __randomHex(Number(n || 16)); },
            base64Encode: function(s) { return btoa(String(s || "")); },
            base64Decode: function(s) { return atob(String(s || "")); },
            sleep: function(ms) { return __sleep(Number(ms || 0)); },
            isDownloadCancelled: function() { return Boolean(__isDownloadCancelled()); },
            isRequestCancelled: function() { return Boolean(__isDownloadCancelled()); },
            getResolutionRemainingMs: function() { return 90000; }
        };
        """)

        let httpRequest: @convention(block) (String, String, String?, String?) -> String = { [weak self] method, urlString, body, headersJSON in
            guard let url = URL(string: urlString),
                  url.scheme == "https" || url.scheme == "http" else {
                self?.appendLog(level: "ERROR", category: "HTTP:\(extensionID)", message: "INVALID URL: \(method) \(urlString)")
                return Self.encodeJSON(["statusCode": 0, "body": "", "error": "Invalid URL"])
            }

            let upperMethod = method.uppercased()
            let isDeezerGateway = urlString.contains("deezer.com/ajax/gw-light.php")
            let gatewayKey = "deezer.gw-light"

            if isDeezerGateway, let self {
                let blockedUntil = self.gatewayCacheLock.withLock { self.gatewayUnavailableUntil[gatewayKey] }
                if let blockedUntil, blockedUntil > Date() {
                    self.appendLog(level: "WARN", category: "HTTP:\(extensionID)", message: "SKIPPED \(upperMethod) \(urlString) (cached unreachable)")
                    return Self.encodeJSON(["statusCode": 0, "body": "", "error": "Gateway temporarily skipped after timeout"])
                }
            }

            let reqTimeout: TimeInterval = isDeezerGateway ? 4 : 20
            let semTimeout: TimeInterval = isDeezerGateway ? 5 : 25

            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: reqTimeout)
            request.httpMethod = upperMethod

            if let headersJSON,
               let hData = headersJSON.data(using: .utf8),
               let headers = try? JSONSerialization.jsonObject(with: hData) as? [String: Any] {
                for (k, v) in headers {
                    request.setValue(String(describing: v), forHTTPHeaderField: k)
                }
            }
            if let body, upperMethod != "GET", upperMethod != "HEAD" {
                request.httpBody = body.data(using: .utf8)
            }

            let reqHeadersStr = headersJSON ?? "{}"
            let reqBodyStr = body.map { self?.truncateForLog($0, limit: bodyLimit) ?? $0 } ?? ""
            self?.appendLog(
                level: "INFO",
                category: "HTTP:\(extensionID)",
                message: "REQUEST \(upperMethod) \(urlString)\nReqHeaders: \(reqHeadersStr)\(reqBodyStr.isEmpty ? "" : "\nReqBody: \(reqBodyStr)")"
            )

            let start = Date()
            let semaphore = DispatchSemaphore(value: 0)
            var statusCode = 0
            var bodyString = ""
            var responseHeaders: [String: String] = [:]
            var errorText: String?

            let task = URLSession.shared.dataTask(with: request) { data, response, error in
                if let error {
                    errorText = error.localizedDescription
                }
                if let http = response as? HTTPURLResponse {
                    statusCode = http.statusCode
                    responseHeaders = Self.stringifyHeaders(http.allHeaderFields)
                }
                if let data {
                    bodyString = String(data: data, encoding: .utf8) ?? ""
                }
                semaphore.signal()
            }
            task.resume()
            let waitResult = semaphore.wait(timeout: .now() + semTimeout)
            let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)

            if waitResult == .timedOut {
                task.cancel()
                errorText = "Request timed out after \(Int(semTimeout))s"
            }

            if isDeezerGateway, (errorText != nil || statusCode == 0), let self {
                self.gatewayCacheLock.withLock {
                    self.gatewayUnavailableUntil[gatewayKey] = Date().addingTimeInterval(600)
                }
                self.appendLog(level: "WARN", category: "HTTP:\(extensionID)", message: "Cached gw-light.php unreachable for 600s")
            }

            let resBodyPreview = self?.truncateForLog(bodyString, limit: bodyLimit) ?? bodyString
            self?.appendLog(
                level: (errorText != nil || statusCode >= 400) ? "ERROR" : "INFO",
                category: "HTTP:\(extensionID)",
                message: "RESPONSE \(statusCode) \(upperMethod) \(urlString) (\(elapsedMs) ms)\(errorText != nil ? "\nError: \(errorText!)" : "")\nResHeaders: \(Self.encodeJSON(responseHeaders))\nResBody (\(bodyString.count) chars): \(resBodyPreview)"
            )

            var payload: [String: Any] = [
                "statusCode": statusCode,
                "body": bodyString,
                "headers": responseHeaders
            ]
            if let errorText { payload["error"] = errorText }
            return Self.encodeJSON(payload)
        }
        context.setObject(httpRequest, forKeyedSubscript: "__httpRequest" as NSString)
        context.evaluateScript("""
        var http = {
            get: function(url, headers) {
                return JSON.parse(__httpRequest("GET", String(url), null, headers ? JSON.stringify(headers) : null));
            },
            post: function(url, body, headers) {
                return JSON.parse(__httpRequest("POST", String(url), body !== undefined && body !== null ? String(body) : "", headers ? JSON.stringify(headers) : null));
            },
            put: function(url, body, headers) {
                return JSON.parse(__httpRequest("PUT", String(url), body !== undefined && body !== null ? String(body) : "", headers ? JSON.stringify(headers) : null));
            },
            delete: function(url, headers) {
                return JSON.parse(__httpRequest("DELETE", String(url), null, headers ? JSON.stringify(headers) : null));
            },
            request: function(method, url, body, headers) {
                return JSON.parse(__httpRequest(String(method || "GET"), String(url), body !== undefined && body !== null ? String(body) : null, headers ? JSON.stringify(headers) : null));
            }
        };
        """)

        let signedSessionConfigure: @convention(block) (String) -> String = { [weak self] configJSON in
            guard let self, let data = configJSON.data(using: .utf8) else {
                return Self.encodeJSON(["ok": false, "error": "Invalid config JSON"])
            }
            do {
                let config = try JSONDecoder().decode(SignedSessionConfig.self, from: data)
                self.saveSignedSessionConfig(config, for: extensionID)
                let record = Self.loadSignedSessionRecord(for: extensionID)
                let client = self.makeSignedSessionClient(config: config, record: record, extensionID: extensionID)
                self.sessionLock.withLock {
                    self.signedSessionClients[extensionID] = client
                }
                self.appendLog(level: "INFO", category: "SESSION:\(extensionID)", message: "JS configured namespace=\(config.namespace)")
                return Self.encodeJSON(["ok": true])
            } catch {
                self.appendLog(level: "ERROR", category: "SESSION:\(extensionID)", message: "Config decode failed: \(error.localizedDescription)")
                return Self.encodeJSON(["ok": false, "error": error.localizedDescription])
            }
        }

        let signedSessionAvailable: @convention(block) () -> Bool = { [weak self] in
            let available = self?.getOrCreateSignedSessionClient(for: extensionID) != nil
            self?.appendLog(level: "DEBUG", category: "SESSION:\(extensionID)", message: "isAvailable() -> \(available)")
            return available
        }

        let signedSessionStatus: @convention(block) () -> String = { [weak self] in
            guard let self, let client = self.getOrCreateSignedSessionClient(for: extensionID) else {
                self?.appendLog(level: "ERROR", category: "SESSION:\(extensionID)", message: "status() -> client is nil")
                return Self.encodeJSON(["authenticated": false, "verification_required": false, "error": "signed session runtime is not available"])
            }
            let sem = DispatchSemaphore(value: 0)
            var result = "{}"
            let hasPending = self.cachedPendingAuth(for: extensionID) != nil
            Task.detached {
                let rec = await client.currentRecord()
                let config = client.config
                result = Self.encodeJSON([
                    "authenticated": rec.isUsable() && !hasPending,
                    "verification_required": hasPending,
                    "expires_at": rec.expiresAt,
                    "install_id": rec.installId,
                    "session_id": rec.sessionId,
                    "app_version": config.appVersion,
                    "platform": config.platform
                ])
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 5)
            self.appendLog(level: "DEBUG", category: "SESSION:\(extensionID)", message: "status() -> \(result)")
            return result
        }

        let signedSessionPreflight: @convention(block) () -> String = { [weak self] in
            guard let self, let client = self.getOrCreateSignedSessionClient(for: extensionID) else {
                self?.appendLog(level: "ERROR", category: "SESSION:\(extensionID)", message: "preflight() -> client is nil")
                return Self.encodeJSON(["ok": false, "error": "signed session runtime is not available"])
            }
            let sem = DispatchSemaphore(value: 0)
            var result = "{}"
            Task.detached {
                do {
                    switch try await client.bootstrap() {
                    case .sessionReady:
                        let rec = await client.currentRecord()
                        Self.saveSignedSessionRecord(rec, for: extensionID)
                        result = Self.encodeJSON(["ok": true, "needsVerification": false])
                    case .verificationRequired(let authURL, let callbackURL, let state):
                        self.storePendingAuth((authURL, callbackURL, state), for: extensionID)
                        result = Self.encodeJSON([
                            "ok": false,
                            "needsVerification": true,
                            "error": "VERIFY_REQUIRED",
                            "open_auth_url": authURL,
                            "auth_url": authURL
                        ])
                    }
                } catch {
                    result = Self.encodeJSON(["ok": false, "error": error.localizedDescription])
                }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 30)
            self.appendLog(level: "DEBUG", category: "SESSION:\(extensionID)", message: "preflight() -> \(result)")
            return result
        }

        let signedSessionCompleteGrant: @convention(block) (String) -> String = { [weak self] grant in
            guard let self, let client = self.getOrCreateSignedSessionClient(for: extensionID) else {
                self?.appendLog(level: "ERROR", category: "SESSION:\(extensionID)", message: "completeGrant() -> client is nil")
                return Self.encodeJSON(["ok": false, "error": "signed session runtime is not available"])
            }
            let sem = DispatchSemaphore(value: 0)
            var result = "{}"
            Task.detached {
                do {
                    try await client.completeGrant(grant)
                    let rec = await client.currentRecord()
                    Self.saveSignedSessionRecord(rec, for: extensionID)
                    self.sessionLock.withLock {
                        _ = self.pendingAuthState.removeValue(forKey: extensionID)
                    }
                    result = Self.encodeJSON(["ok": true, "expires_at": rec.expiresAt])
                } catch {
                    result = Self.encodeJSON(["ok": false, "error": error.localizedDescription])
                }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 35)
            self.appendLog(level: "DEBUG", category: "SESSION:\(extensionID)", message: "completeGrant() -> \(result)")
            return result
        }

        let signedSessionClear: @convention(block) () -> String = { [weak self] in
            guard let self, let client = self.getOrCreateSignedSessionClient(for: extensionID) else {
                self?.appendLog(level: "DEBUG", category: "SESSION:\(extensionID)", message: "clear() -> client is nil")
                return Self.encodeJSON(["ok": true])
            }
            let sem = DispatchSemaphore(value: 0)
            Task.detached {
                var rec = await client.currentRecord()
                rec.clearSession()
                await client.updateRecord(rec)
                Self.saveSignedSessionRecord(rec, for: extensionID)
                self.sessionLock.withLock {
                    _ = self.pendingAuthState.removeValue(forKey: extensionID)
                }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 5)
            self.appendLog(level: "DEBUG", category: "SESSION:\(extensionID)", message: "clear() -> ok")
            return Self.encodeJSON(["ok": true])
        }

        let signedSessionFetch: @convention(block) (String, String, String?, String?) -> String = { [weak self] method, path, body, headersJSON in
            guard let self, let client = self.getOrCreateSignedSessionClient(for: extensionID) else {
                self?.appendLog(level: "ERROR", category: "SESSION:\(extensionID)", message: "fetch(\(method) \(path)) -> client is nil")
                return Self.encodeJSON(["statusCode": 0, "status": 0, "ok": false, "body": "", "error": "signed session runtime is not available"])
            }

            let bodyData = body?.data(using: .utf8) ?? Data()
            var extraHeaders: [String: String] = [:]
            if let headersJSON,
               let hData = headersJSON.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: hData) as? [String: Any] {
                for (k, v) in dict {
                    extraHeaders[k] = String(describing: v)
                }
            }

            if reportDownloadProgress {
                self.setDownloadProgress(0.10, status: "Запрос к серверу (\(path))...")
            }
            self.appendLog(level: "INFO", category: "SESSION:\(extensionID)", message: "SIGNED \(method.uppercased()) \(path)")
            let start = Date()
            let sem = DispatchSemaphore(value: 0)
            var output = Self.encodeJSON(["statusCode": 0, "status": 0, "ok": false, "body": "", "error": "Request timed out"])

            Task.detached {
                do {
                    let res = try await client.signedFetch(
                        method: method,
                        path: path,
                        body: bodyData,
                        headers: extraHeaders
                    )
                    let rec = await client.currentRecord()
                    Self.saveSignedSessionRecord(rec, for: extensionID)
                    var payload: [String: Any] = [
                        "statusCode": res.statusCode,
                        "status": res.statusCode,
                        "ok": res.ok,
                        "requestURL": res.requestURL,
                        "url": res.url,
                        "body": res.body,
                        "headers": res.headers,
                        "retryAfterSeconds": res.contract.retryAfterSeconds
                    ]
                    if !res.contract.code.isEmpty || !res.contract.origin.isEmpty || !res.contract.action.isEmpty {
                        payload["error"] = res.contract.error
                        payload["code"] = res.contract.code
                        payload["origin"] = res.contract.origin
                        payload["action"] = res.contract.action
                        payload["retryable"] = res.contract.retryable
                        payload["retryMode"] = res.contract.retryMode
                    }
                    output = Self.encodeJSON(payload)
                    let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
                    let preview = self.truncateForLog(res.body, limit: bodyLimit)
                    self.appendLog(
                        level: res.ok ? "INFO" : "ERROR",
                        category: "SESSION:\(extensionID)",
                        message: "SIGNED RESPONSE \(res.statusCode) \(method.uppercased()) \(res.requestURL) (\(elapsedMs) ms)\nResBody (\(res.body.count) chars): \(preview)"
                    )
                } catch SignedSessionError.verificationRequired(let authURL) {
                    let cb = client.config.callbackUrl
                    let extractedState = Self.extractState(from: authURL)
                    self.storePendingAuth((authURL, cb, extractedState), for: extensionID)
                    output = Self.encodeJSON([
                        "statusCode": 428,
                        "status": 428,
                        "ok": false,
                        "needsVerification": true,
                        "error": "VERIFY_REQUIRED",
                        "open_auth_url": authURL,
                        "auth_url": authURL
                    ])
                    self.appendLog(level: "WARN", category: "SESSION:\(extensionID)", message: "VERIFY_REQUIRED: \(authURL)")
                } catch {
                    output = Self.encodeJSON([
                        "statusCode": 0,
                        "status": 0,
                        "ok": false,
                        "body": "",
                        "error": error.localizedDescription
                    ])
                    self.appendLog(level: "ERROR", category: "SESSION:\(extensionID)", message: "SIGNED ERROR: \(error.localizedDescription)")
                }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 60)
            return output
        }

        context.setObject(signedSessionConfigure, forKeyedSubscript: "__ssConfigure" as NSString)
        context.setObject(signedSessionAvailable, forKeyedSubscript: "__ssAvailable" as NSString)
        context.setObject(signedSessionStatus, forKeyedSubscript: "__ssStatus" as NSString)
        context.setObject(signedSessionPreflight, forKeyedSubscript: "__ssPreflight" as NSString)
        context.setObject(signedSessionCompleteGrant, forKeyedSubscript: "__ssCompleteGrant" as NSString)
        context.setObject(signedSessionClear, forKeyedSubscript: "__ssClear" as NSString)
        context.setObject(signedSessionFetch, forKeyedSubscript: "__ssFetch" as NSString)
        context.evaluateScript("""
        var signedSession = {
            configure: function(cfg) { return JSON.parse(__ssConfigure(JSON.stringify(cfg || {}))); },
            isAvailable: function() { return Boolean(__ssAvailable()); },
            status: function() { return JSON.parse(__ssStatus()); },
            preflight: function() { return JSON.parse(__ssPreflight()); },
            completeGrant: function(grant) { return JSON.parse(__ssCompleteGrant(String(grant || ""))); },
            clear: function() { return JSON.parse(__ssClear()); },
            fetch: function(method, path, body, headers) {
                var bodyStr = body !== undefined && body !== null ? (typeof body === 'string' ? body : JSON.stringify(body)) : null;
                var hdrStr = headers ? JSON.stringify(headers) : null;
                return JSON.parse(__ssFetch(String(method || "GET"), String(path || ""), bodyStr, hdrStr));
            },
            get: function(path, headers) {
                return signedSession.fetch("GET", path, null, headers);
            },
            post: function(path, body, headers) {
                return signedSession.fetch("POST", path, body, headers);
            }
        };
        var session = {
            configure: function(cfg) { return signedSession.configure(cfg); },
            isAvailable: function() { return signedSession.isAvailable(); },
            status: function() { return signedSession.status(); },
            preflight: function() { return signedSession.preflight(); },
            clear: function() { return signedSession.clear(); },
            signedFetch: function(method, path, body, headers) {
                return signedSession.fetch(method, path, body, headers);
            },
            completeGrant: function(grant) {
                var res = signedSession.completeGrant(grant || "");
                res.success = Boolean(res && (res.ok || res.success));
                return res;
            }
        };
        """)

        let fileExists: @convention(block) (String) -> Bool = { path in
            FileManager.default.fileExists(atPath: path)
        }
        let fileDelete: @convention(block) (String) -> Bool = { [weak self] path in
            let ok = (try? FileManager.default.removeItem(atPath: path)) != nil
            self?.appendLog(level: "DEBUG", category: "FILE:\(extensionID)", message: "DELETE \(path) -> \(ok)")
            return ok
        }
        let fileDownload: @convention(block) (String, String, String?) -> String = { [weak self] urlString, outputPath, headersJSON in
            guard let self else {
                return Self.encodeJSON(["success": false, "error": "Runtime released", "error_type": "cancelled"])
            }
            if reportDownloadProgress {
                self.setDownloadProgress(0.18, status: "Скачивание аудиофайла...")
            }
            self.appendLog(level: "INFO", category: "FILE:\(extensionID)", message: "DOWNLOAD START \(urlString) -> \(outputPath)\nHeaders: \(headersJSON ?? "{}")")
            let result = self.syncDownloadFile(
                urlString: urlString,
                outputPath: outputPath,
                headersJSON: headersJSON,
                candidateID: activeCandidateID
            )
            self.appendLog(level: "INFO", category: "FILE:\(extensionID)", message: "DOWNLOAD END -> \(result)")
            if reportDownloadProgress {
                self.setDownloadProgress(0.86, status: "Обработка и расшифровка...")
            }
            return result
        }
        let fileDownloadSegments: @convention(block) (String, String, String?) -> String = { [weak self] urlsJSON, outputPath, headersJSON in
            guard let self else {
                return Self.encodeJSON(["success": false, "error": "Runtime released", "error_type": "cancelled"])
            }
            if reportDownloadProgress {
                self.setDownloadProgress(0.16, status: "Скачивание сегментов (\(extLabel))...")
            }
            self.appendLog(level: "INFO", category: "FILE:\(extensionID)", message: "DOWNLOAD SEGMENTS START -> \(outputPath)\nHeaders: \(headersJSON ?? "{}")")
            let result = self.syncDownloadSegments(
                urlsJSON: urlsJSON,
                outputPath: outputPath,
                headersJSON: headersJSON,
                candidateID: activeCandidateID,
                onSegmentProgress: reportDownloadProgress ? { done, total in
                    let frac = Double(done) / Double(max(total, 1))
                    let unified = 0.16 + frac * 0.68
                    let pct = Int((unified * 100).rounded())
                    self.setDownloadProgress(unified, status: "Загрузка (\(extLabel)): \(pct)%")
                } : nil
            )
            self.appendLog(level: "INFO", category: "FILE:\(extensionID)", message: "DOWNLOAD SEGMENTS END -> \(result)")
            if reportDownloadProgress {
                self.setDownloadProgress(0.86, status: "Сборка файла...")
            }
            return result
        }
        let fileTransformPatternedBlocks: @convention(block) (String, String, String?, JSValue?) -> String = { [weak self] inputPath, outputPath, optionsJSON, onProgress in
            self?.appendLog(level: "INFO", category: "FILE:\(extensionID)", message: "TRANSFORM START \(inputPath) -> \(outputPath)")
            let result = Self.syncTransformPatternedBlocks(
                inputPath: inputPath,
                outputPath: outputPath,
                optionsJSON: optionsJSON,
                onProgress: { processed, total in
                    if let onProgress, !onProgress.isNull, !onProgress.isUndefined {
                        onProgress.call(withArguments: [processed, total])
                    }
                }
            )
            self?.appendLog(level: "INFO", category: "FILE:\(extensionID)", message: "TRANSFORM END -> \(result)")
            return result
        }
        context.setObject(fileExists, forKeyedSubscript: "__fileExists" as NSString)
        context.setObject(fileDelete, forKeyedSubscript: "__fileDelete" as NSString)
        context.setObject(fileDownload, forKeyedSubscript: "__fileDownload" as NSString)
        context.setObject(fileDownloadSegments, forKeyedSubscript: "__fileDownloadSegments" as NSString)
        context.setObject(fileTransformPatternedBlocks, forKeyedSubscript: "__fileTransformPatternedBlocks" as NSString)
        context.evaluateScript("""
        var file = {
            exists: function(path) { return __fileExists(String(path || "")); },
            delete: function(path) { return __fileDelete(String(path || "")); },
            download: function(url, outputPath, opts) {
                var headers = opts && opts.headers ? JSON.stringify(opts.headers) : null;
                return JSON.parse(__fileDownload(String(url), String(outputPath), headers));
            },
            downloadSegments: function(urls, outputPath, opts) {
                var headers = opts && opts.headers ? JSON.stringify(opts.headers) : null;
                return JSON.parse(__fileDownloadSegments(JSON.stringify(urls || []), String(outputPath), headers));
            },
            transformPatternedBlocks: function(inputPath, outputPath, opts, onProgress) {
                var optsJSON = opts ? JSON.stringify(opts) : "{}";
                var cb = (typeof onProgress === 'function') ? onProgress : null;
                return JSON.parse(__fileTransformPatternedBlocks(String(inputPath || ""), String(outputPath || ""), optsJSON, cb));
            }
        };
        """)

        context.evaluateScript("""
        function fetch(url, options) {
            var method = (options && options.method) ? String(options.method).toUpperCase() : "GET";
            var headers = (options && options.headers) ? options.headers : null;
            var body = (options && options.body !== undefined) ? String(options.body) : null;
            var res = JSON.parse(__httpRequest(method, String(url), body, headers ? JSON.stringify(headers) : null));
            return {
                ok: res.statusCode >= 200 && res.statusCode < 300,
                status: res.statusCode,
                text: function() { return res.body; },
                json: function() { return JSON.parse(res.body || "{}"); }
            };
        }
        """)
    }

    nonisolated private func syncDownloadFile(
        urlString: String,
        outputPath: String,
        headersJSON: String?,
        candidateID: String?
    ) -> String {
        if isCandidateCancelled(candidateID) {
            return Self.encodeJSON(["success": false, "error": "cancelled", "error_type": "cancelled"])
        }
        guard let url = URL(string: urlString), url.scheme == "https" || url.scheme == "http" else {
            return Self.encodeJSON(["success": false, "error": "Invalid download URL", "error_type": "download_error"])
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
        if let headersJSON,
           let hData = headersJSON.data(using: .utf8),
           let headers = try? JSONSerialization.jsonObject(with: hData) as? [String: Any] {
            for (k, v) in headers { request.setValue(String(describing: v), forHTTPHeaderField: k) }
        }

        let sem = DispatchSemaphore(value: 0)
        var status = 0
        var downloadedTemp: URL?
        var errMsg: String?

        let task = URLSession.shared.downloadTask(with: request) { temp, response, error in
            if let error { errMsg = error.localizedDescription }
            if let http = response as? HTTPURLResponse { status = http.statusCode }
            if let temp {
                let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try? FileManager.default.moveItem(at: temp, to: copy)
                downloadedTemp = copy
            }
            sem.signal()
        }
        cancelLock.withLock { activeDownloadURLTask = task }
        task.resume()
        _ = sem.wait(timeout: .now() + 95)
        cancelLock.withLock {
            if activeDownloadURLTask === task { activeDownloadURLTask = nil }
        }

        if isCandidateCancelled(candidateID) {
            if let downloadedTemp { try? FileManager.default.removeItem(at: downloadedTemp) }
            return Self.encodeJSON(["success": false, "error": "cancelled", "error_type": "cancelled"])
        }

        guard errMsg == nil, (200...299).contains(status), let downloadedTemp else {
            if let downloadedTemp { try? FileManager.default.removeItem(at: downloadedTemp) }
            let type = (status == 401 || status == 403) ? "expired_stream" : "download_error"
            return Self.encodeJSON(["success": false, "error": errMsg ?? "HTTP \(status)", "error_type": type, "statusCode": status])
        }

        let dest = URL(fileURLWithPath: outputPath)
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.moveItem(at: downloadedTemp, to: dest)
            let size = (try? FileManager.default.attributesOfItem(atPath: outputPath)[.size] as? Int64) ?? 0
            return Self.encodeJSON(["success": true, "bytes": size, "statusCode": status])
        } catch {
            try? FileManager.default.removeItem(at: downloadedTemp)
            return Self.encodeJSON(["success": false, "error": error.localizedDescription, "error_type": "download_error"])
        }
    }

    nonisolated private func syncDownloadSegments(
        urlsJSON: String,
        outputPath: String,
        headersJSON: String?,
        candidateID: String?,
        onSegmentProgress: ((Int, Int) -> Void)? = nil
    ) -> String {
        guard let uData = urlsJSON.data(using: .utf8),
              let urlStrings = try? JSONSerialization.jsonObject(with: uData) as? [String],
              !urlStrings.isEmpty else {
            return Self.encodeJSON(["success": false, "error": "Empty segment list", "error_type": "download_error"])
        }

        let headers: [String: String] = {
            guard let headersJSON,
                  let hData = headersJSON.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: hData) as? [String: Any] else { return [:] }
            var out: [String: String] = [:]
            for (k, v) in dict { out[k] = String(describing: v) }
            return out
        }()

        let dest = URL(fileURLWithPath: outputPath)
        try? FileManager.default.removeItem(at: dest)
        FileManager.default.createFile(atPath: outputPath, contents: nil)
        guard let handle = FileHandle(forWritingAtPath: outputPath) else {
            return Self.encodeJSON(["success": false, "error": "Cannot open output file", "error_type": "download_error"])
        }
        defer { try? handle.close() }

        var totalBytes: Int64 = 0
        let total = urlStrings.count
        for (index, uStr) in urlStrings.enumerated() {
            if isCandidateCancelled(candidateID) {
                try? FileManager.default.removeItem(at: dest)
                return Self.encodeJSON(["success": false, "error": "cancelled", "error_type": "cancelled"])
            }
            guard let url = URL(string: uStr) else {
                try? FileManager.default.removeItem(at: dest)
                return Self.encodeJSON(["success": false, "error": "Invalid segment URL", "error_type": "download_error"])
            }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }

            let sem = DispatchSemaphore(value: 0)
            var status = 0
            var chunk: Data?
            var errMsg: String?

            let task = URLSession.shared.dataTask(with: req) { data, resp, err in
                if let err { errMsg = err.localizedDescription }
                if let http = resp as? HTTPURLResponse { status = http.statusCode }
                chunk = data
                sem.signal()
            }
            cancelLock.withLock { activeDownloadURLTask = task }
            task.resume()
            _ = sem.wait(timeout: .now() + 35)
            cancelLock.withLock {
                if activeDownloadURLTask === task { activeDownloadURLTask = nil }
            }

            if isCandidateCancelled(candidateID) {
                try? FileManager.default.removeItem(at: dest)
                return Self.encodeJSON(["success": false, "error": "cancelled", "error_type": "cancelled"])
            }

            guard errMsg == nil, (200...299).contains(status), let chunk else {
                try? FileManager.default.removeItem(at: dest)
                let type = (status == 401 || status == 403) ? "expired_stream" : "download_error"
                return Self.encodeJSON(["success": false, "error": errMsg ?? "HTTP \(status)", "error_type": type, "statusCode": status])
            }
            handle.write(chunk)
            totalBytes += Int64(chunk.count)
            onSegmentProgress?(index + 1, total)
        }
        return Self.encodeJSON(["success": true, "segments": urlStrings.count, "bytes": totalBytes])
    }

    nonisolated private static func syncTransformPatternedBlocks(
        inputPath: String,
        outputPath: String,
        optionsJSON: String?,
        onProgress: ((Int64, Int64) -> Void)? = nil
    ) -> String {
        guard let optionsData = optionsJSON?.data(using: .utf8),
              let opts = try? JSONSerialization.jsonObject(with: optionsData) as? [String: Any] else {
            return encodeJSON(["success": false, "error": "Invalid transform options"])
        }

        let algorithm = (opts["algorithm"] as? String)?.lowercased() ?? "blowfish"
        let mode = (opts["mode"] as? String)?.lowercased() ?? "cbc"
        let operationStr = (opts["operation"] as? String)?.lowercased() ?? "decrypt"
        let padding = (opts["padding"] as? String)?.lowercased() ?? "none"
        let keyEncoding = (opts["keyEncoding"] as? String)?.lowercased() ?? "hex"
        let ivEncoding = (opts["ivEncoding"] as? String)?.lowercased() ?? "hex"
        let keyStr = (opts["key"] as? String) ?? ""
        let ivStr = (opts["iv"] as? String) ?? ""
        let segmentSize = max(1, (opts["segmentSize"] as? Int) ?? 2048)
        let transformEvery = max(1, (opts["transformEvery"] as? Int) ?? 3)
        let transformOffset = (opts["transformOffset"] as? Int) ?? 0
        let transformPartial = (opts["transformPartial"] as? Bool) ?? false

        guard algorithm == "blowfish", mode == "cbc", padding == "none" else {
            return encodeJSON(["success": false, "error": "Unsupported cipher config: \(algorithm)/\(mode)/\(padding)"])
        }

        func decodeBytes(_ value: String, encoding: String) -> [UInt8]? {
            if encoding == "hex" {
                let chars = Array(value.trimmingCharacters(in: .whitespacesAndNewlines))
                guard chars.count % 2 == 0 else { return nil }
                var out: [UInt8] = []
                out.reserveCapacity(chars.count / 2)
                for i in stride(from: 0, to: chars.count, by: 2) {
                    guard let byte = UInt8(String(chars[i...i + 1]), radix: 16) else { return nil }
                    out.append(byte)
                }
                return out
            } else if encoding == "base64" {
                guard let data = Data(base64Encoded: value) else { return nil }
                return Array(data)
            }
            return Array(value.utf8)
        }

        guard let keyBytes = decodeBytes(keyStr, encoding: keyEncoding), !keyBytes.isEmpty,
              let ivBytes = decodeBytes(ivStr, encoding: ivEncoding), ivBytes.count == kCCBlockSizeBlowfish else {
            return encodeJSON(["success": false, "error": "Invalid key or IV"])
        }

        let ccOperation: CCOperation = (operationStr == "encrypt") ? CCOperation(kCCEncrypt) : CCOperation(kCCDecrypt)
        let fm = FileManager.default
        let outputURL = URL(fileURLWithPath: outputPath)
        let outputDir = outputURL.deletingLastPathComponent()
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        try? fm.removeItem(at: outputURL)
        guard fm.createFile(atPath: outputPath, contents: nil),
              let inputHandle = FileHandle(forReadingAtPath: inputPath),
              let outputHandle = FileHandle(forWritingAtPath: outputPath) else {
            return encodeJSON(["success": false, "error": "Failed to open input or output file"])
        }
        defer {
            try? inputHandle.close()
            try? outputHandle.close()
        }

        let totalSize = (try? fm.attributesOfItem(atPath: inputPath)[.size] as? Int64) ?? 0
        let reportStep: Int64 = 1_048_576
        var nextReport = reportStep
        var processed: Int64 = 0
        var segmentIndex = 0
        var outBuffer = [UInt8](repeating: 0, count: segmentSize)

        do {
            while true {
                guard let chunk = try inputHandle.read(upToCount: segmentSize), !chunk.isEmpty else {
                    break
                }

                let isFullSegment = chunk.count == segmentSize
                let matchesPattern = ((segmentIndex - transformOffset) % transformEvery) == 0
                let shouldTransform = matchesPattern && (isFullSegment || transformPartial) && (chunk.count % kCCBlockSizeBlowfish == 0)

                if shouldTransform {
                    var numBytesMoved = 0
                    let status = chunk.withUnsafeBytes { inRaw -> CCCryptorStatus in
                        guard let inPtr = inRaw.baseAddress else { return CCCryptorStatus(kCCParamError) }
                        return CCCrypt(
                            ccOperation,
                            CCAlgorithm(kCCAlgorithmBlowfish),
                            CCOptions(0),
                            keyBytes,
                            keyBytes.count,
                            ivBytes,
                            inPtr,
                            chunk.count,
                            &outBuffer,
                            outBuffer.count,
                            &numBytesMoved
                        )
                    }
                    guard status == kCCSuccess else {
                        try? fm.removeItem(at: outputURL)
                        return encodeJSON(["success": false, "error": "Blowfish CCCrypt failed with status \(status)"])
                    }
                    try outputHandle.write(contentsOf: Data(bytes: outBuffer, count: numBytesMoved))
                } else {
                    try outputHandle.write(contentsOf: chunk)
                }

                processed += Int64(chunk.count)
                segmentIndex += 1
                if processed >= nextReport {
                    onProgress?(processed, totalSize)
                    nextReport = processed + reportStep
                }
            }
        } catch {
            try? fm.removeItem(at: outputURL)
            return encodeJSON(["success": false, "error": error.localizedDescription])
        }

        onProgress?(processed, totalSize)
        return encodeJSON(["success": true, "path": outputPath, "bytes": processed])
    }

    nonisolated private static func parseCandidates(
        from data: Data,
        extensionID: String
    ) -> ([RemoteTrackCandidate], Set<String>) {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return ([], []) }

        let items: [[String: Any]]
        if let array = root as? [[String: Any]] {
            items = array
        } else if let dict = root as? [String: Any],
                  let nested = (dict["tracks"] as? [[String: Any]])
                    ?? (dict["items"] as? [[String: Any]])
                    ?? (dict["results"] as? [[String: Any]]) {
            items = nested
        } else {
            return ([], [])
        }

        var lyricsIDs: Set<String> = []

        let candidates: [RemoteTrackCandidate] = items.compactMap { item in
            if let itemType = (item["item_type"] as? String)?.lowercased(),
               !itemType.isEmpty, itemType != "track" {
                return nil
            }

            let title = (item["title"] as? String) ?? (item["name"] as? String) ?? "Без названия"
            let artist = (item["artist"] as? String) ?? (item["artists"] as? String) ?? (item["artist_name"] as? String) ?? "Неизвестный исполнитель"
            let album = (item["album"] as? String) ?? (item["album_name"] as? String) ?? ""

            let providerTrackID = (item["tidal_id"] as? String)
                ?? (item["id"] as? String)
                ?? ""
            let directURL = (item["download_url"] as? String)
                ?? (item["downloadURL"] as? String)
                ?? (item["url"] as? String)
                ?? ""

            let downloadTarget = directURL.isEmpty ? providerTrackID : directURL
            guard !downloadTarget.isEmpty else { return nil }

            let id = providerTrackID.isEmpty ? "\(extensionID)-\(downloadTarget.hashValue)" : providerTrackID
            let duration: TimeInterval = {
                if let ms = item["duration_ms"] as? Double, ms > 0 { return ms / 1000.0 }
                if let ms = item["duration_ms"] as? Int, ms > 0 { return Double(ms) / 1000.0 }
                if let sec = item["duration"] as? TimeInterval, sec > 0 { return sec }
                if let sec = item["duration_sec"] as? TimeInterval, sec > 0 { return sec }
                return 0
            }()

            let quality = (item["audio_quality"] as? String)
                ?? (item["quality"] as? String)
                ?? (item["format"] as? String)?.uppercased()
                ?? "LOSSLESS"
            let cleanQuality = quality.isEmpty ? "LOSSLESS" : quality

            let headers = item["headers"] as? [String: String]
            let artworkURL = (item["artwork_url"] as? String)
                ?? (item["cover_url"] as? String)
                ?? (item["images"] as? String)
                ?? (item["cover"] as? String)

            let releaseDate: String? = {
                if let s = item["release_date"] as? String, !s.isEmpty { return s }
                if let s = item["releaseDate"] as? String, !s.isEmpty { return s }
                if let s = item["date"] as? String, !s.isEmpty { return s }
                if let y = item["year"] as? Int, y > 0 { return String(y) }
                if let s = item["year"] as? String, !s.isEmpty { return s }
                return nil
            }()

            let previewURL: String? = {
                if let s = item["preview_url"] as? String, !s.isEmpty { return s }
                if let s = item["preview"] as? String, !s.isEmpty { return s }
                return nil
            }()

            let hasLyricsFlag: Bool = {
                if (item["has_lyrics"] as? Bool) == true { return true }
                if (item["lyrics_available"] as? Bool) == true { return true }
                if (item["synced_lyrics_available"] as? Bool) == true { return true }
                for key in ["lyrics", "synced_lyrics", "lrc", "lyrics_lrc"] {
                    if let s = item[key] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return true
                    }
                }
                return false
            }()
            if hasLyricsFlag {
                lyricsIDs.insert(id)
            }

            return RemoteTrackCandidate(
                id: id,
                extensionID: extensionID,
                title: title,
                artist: artist,
                album: album,
                duration: duration,
                qualityBadge: cleanQuality,
                fileExtension: "m4a",
                downloadURL: downloadTarget,
                headers: headers,
                artworkURL: artworkURL,
                releaseDate: releaseDate,
                previewURL: previewURL
            )
        }

        return (candidates, lyricsIDs)
    }

    private func resolvedFileExtension(
        for candidate: RemoteTrackCandidate,
        response: URLResponse,
        sourceURL: URL
    ) -> String {
        let fromURL = sourceURL.pathExtension.lowercased()
        if ["flac", "wav", "m4a", "mp3", "alac", "aac", "ogg", "opus"].contains(fromURL) {
            return fromURL
        }
        if let mime = response.mimeType?.lowercased() {
            if mime.contains("flac") { return "flac" }
            if mime.contains("wav") { return "wav" }
            if mime.contains("mp4") || mime.contains("m4a") || mime.contains("aac") { return "m4a" }
            if mime.contains("mpeg") || mime.contains("mp3") { return "mp3" }
        }
        return candidate.fileExtension.isEmpty ? "m4a" : candidate.fileExtension
    }

    private func sanitizedFileName(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = raw.components(separatedBy: forbidden).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "track_\(Int(Date().timeIntervalSince1970))" : cleaned
    }

    private func uniqueDestinationURL(in directory: URL, baseName: String, fileExtension: String) -> URL {
        var candidate = directory.appendingPathComponent("\(baseName).\(fileExtension)")
        var index = 1
        while fm.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName) (\(index)).\(fileExtension)")
            index += 1
        }
        return candidate
    }

    nonisolated private static func stringifyHeaders(_ raw: [AnyHashable: Any]) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in raw {
            out[String(describing: k)] = String(describing: v)
        }
        return out
    }

    nonisolated private static func jsonLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let arrayString = String(data: data, encoding: .utf8),
              arrayString.count >= 2 else {
            return "\"\""
        }
        return String(arrayString.dropFirst().dropLast())
    }

    nonisolated private static func encodeJSON(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }
}

private enum ALACConverterBridge {
    static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        return String(bytes: bytes, encoding: .ascii) ?? String(format: "0x%08X", code)
    }

    static func isALACFile(url: URL) async -> Bool {
        guard url.pathExtension.lowercased() == "m4a" else { return false }
        let asset = AVURLAsset(url: url)
        guard let audioTracks = try? await asset.loadTracks(withMediaType: .audio),
              let track = audioTracks.first,
              let formatDescriptions = try? await track.load(.formatDescriptions),
              let rawDesc = formatDescriptions.first else {
            return false
        }
        let subType = CMFormatDescriptionGetMediaSubType(rawDesc)
        return subType == kAudioFormatAppleLossless
    }

    static func convertToALAC(
        sourceURL: URL,
        destinationURL: URL,
        hintedBitDepth: Int?,
        hintedSampleRate: Double?,
        metadata: [AVMetadataItem],
        log: @escaping (String, String) -> Void
    ) async throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }

        let asset = AVURLAsset(url: sourceURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let audioTrack = audioTracks.first else {
            log("ERROR", "В исходном файле нет аудиодорожки: \(sourceURL.path)")
            throw ExtensionError.fileWriteFailed("В файле отсутствует аудиодорожка для конвертации в ALAC.")
        }

        let formatDescriptions = try await audioTrack.load(.formatDescriptions)
        var sampleRate: Double = (hintedSampleRate ?? 0) > 0 ? hintedSampleRate! : 44_100
        var channels: Int = 2
        var bitDepth: Int = (hintedBitDepth ?? 0) >= 24 ? 24 : 16

        if let rawDesc = formatDescriptions.first {
            let subType = CMFormatDescriptionGetMediaSubType(rawDesc)
            if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(rawDesc)?.pointee {
                if asbd.mSampleRate > 0 { sampleRate = asbd.mSampleRate }
                if asbd.mChannelsPerFrame > 0 { channels = Int(asbd.mChannelsPerFrame) }
                if asbd.mBitsPerChannel >= 24 {
                    bitDepth = 24
                } else if asbd.mBitsPerChannel == 16 {
                    bitDepth = 16
                } else if asbd.mBitsPerChannel == 32 {
                    bitDepth = 24
                }
                log("INFO", "ASBD источника: subType=\(fourCCString(subType)), sampleRate=\(asbd.mSampleRate), channels=\(asbd.mChannelsPerFrame), bitsPerChannel=\(asbd.mBitsPerChannel) -> target=\(bitDepth)bit/\(Int(sampleRate))Hz/\(channels)ch")
            } else {
                log("WARN", "ASBD пуст, subType=\(fourCCString(subType)) -> fallback \(bitDepth)bit/\(Int(sampleRate))Hz/\(channels)ch")
            }
        }

        let reader = try AVAssetReader(asset: asset)
        let readerOutputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: bitDepth,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let readerOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: readerOutputSettings)
        readerOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerOutput) else {
            log("ERROR", "reader.canAdd(readerOutput) == false")
            throw ExtensionError.fileWriteFailed("Не удалось настроить чтение аудиодорожки для ALAC.")
        }
        reader.add(readerOutput)

        let writer = try AVAssetWriter(outputURL: destinationURL, fileType: .m4a)
        if !metadata.isEmpty {
            writer.metadata = metadata
        }
        let writerInputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatAppleLossless,
            AVEncoderBitDepthHintKey: bitDepth,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels
        ]
        let writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: writerInputSettings)
        writerInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(writerInput) else {
            log("ERROR", "writer.canAdd(writerInput) == false")
            throw ExtensionError.fileWriteFailed("Не удалось настроить запись ALAC (.m4a).")
        }
        writer.add(writerInput)

        guard reader.startReading() else {
            let err = reader.error ?? ExtensionError.fileWriteFailed("Не удалось запустить чтение исходного файла.")
            log("ERROR", "reader.startReading() failed: \(err.localizedDescription)")
            throw err
        }
        guard writer.startWriting() else {
            let err = writer.error ?? ExtensionError.fileWriteFailed("Не удалось запустить запись ALAC.")
            log("ERROR", "writer.startWriting() failed: \(err.localizedDescription)")
            throw err
        }
        writer.startSession(atSourceTime: .zero)
        log("INFO", "Старт транскодирования: \(sourceURL.lastPathComponent) -> \(destinationURL.lastPathComponent)")

        let queue = DispatchQueue(label: "losslessplayer.alac.transcode", qos: .userInitiated)
        let lock = NSLock()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var didFinish = false
            var sampleCount = 0

            func complete(_ result: Result<Void, Error>) {
                let shouldResume: Bool = lock.withLock {
                    if didFinish { return false }
                    didFinish = true
                    return true
                }
                guard shouldResume else { return }
                switch result {
                case .success:
                    continuation.resume(returning: ())
                case .failure(let error):
                    try? FileManager.default.removeItem(at: destinationURL)
                    continuation.resume(throwing: error)
                }
            }

            nonisolated(unsafe) let safeWriterInput = writerInput
            nonisolated(unsafe) let safeReaderOutput = readerOutput
            nonisolated(unsafe) let safeWriter = writer
            nonisolated(unsafe) let safeReader = reader

            safeWriterInput.requestMediaDataWhenReady(on: queue) {
                let alreadyDone = lock.withLock { didFinish }
                if alreadyDone { return }

                while safeWriterInput.isReadyForMoreMediaData {
                    if let sampleBuffer = safeReaderOutput.copyNextSampleBuffer() {
                        sampleCount += 1
                        if !safeWriterInput.append(sampleBuffer) {
                            let writerErr = safeWriter.error?.localizedDescription ?? "unknown"
                            let readerErr = safeReader.error?.localizedDescription ?? "none"
                            log("ERROR", "writerInput.append() failed на сэмпле #\(sampleCount): writerStatus=\(safeWriter.status.rawValue), writerErr=\(writerErr), readerStatus=\(safeReader.status.rawValue), readerErr=\(readerErr)")
                            safeReader.cancelReading()
                            safeWriter.cancelWriting()
                            complete(.failure(safeWriter.error ?? ExtensionError.fileWriteFailed("Ошибка записи ALAC-сэмпла.")))
                            return
                        }
                    } else {
                        let shouldMark = lock.withLock {
                            if didFinish { return false }
                            return true
                        }
                        if !shouldMark { return }

                        safeWriterInput.markAsFinished()
                        let readerStatus = safeReader.status
                        let readerError = safeReader.error
                        log("INFO", "Чтение завершено: samples=\(sampleCount), readerStatus=\(readerStatus.rawValue), writerStatus=\(safeWriter.status.rawValue). Вызов finishWriting()...")

                        safeWriter.finishWriting {
                            if readerStatus == .failed {
                                log("ERROR", "reader failed после чтения: \(readerError?.localizedDescription ?? "unknown")")
                                complete(.failure(readerError ?? ExtensionError.fileWriteFailed("Ошибка чтения исходного аудио.")))
                            } else if safeWriter.status == .completed {
                                log("INFO", "writer.finishWriting() completed, записано сэмплов: \(sampleCount)")
                                complete(.success(()))
                            } else {
                                log("ERROR", "writer.finishWriting() failed: status=\(safeWriter.status.rawValue), error=\(safeWriter.error?.localizedDescription ?? "unknown")")
                                complete(.failure(safeWriter.error ?? ExtensionError.fileWriteFailed("Не удалось завершить запись ALAC.")))
                            }
                        }
                        return
                    }
                }
            }
        }
    }
}
