import Foundation
import AVFoundation
import JavaScriptCore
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

struct PluginDownloadResult {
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

    let fm = FileManager.default
    let workerQueue = DispatchQueue(label: "losslessplayer.extension.runtime", qos: .userInitiated)
    private var lastSearchExtensions: [String: InstalledExtension] = [:]

    private var downloadQueue: [QueuedDownloadItem] = []
    private var queueProcessorTask: Task<Void, Never>?
    private var activeDownloadTask: Task<URL, Error>?
    private weak var activeStore: ExtensionStore?

    private var previewPlayer: AVPlayer?
    private var previewEndObserver: NSObjectProtocol?
    private var previewFailObserver: NSObjectProtocol?
    private var previewStatusObservation: NSKeyValueObservation?

    nonisolated let logLock = NSLock()
    nonisolated(unsafe) var rawLogEntries: [String] = []
    nonisolated let maxLogEntries = 2000
    nonisolated let maxBodyLogLength = 8000

    nonisolated let cancelLock = NSLock()
    nonisolated(unsafe) var cancelledCandidateIDs: Set<String> = []
    nonisolated(unsafe) var currentBridgeCandidateID: String?
    nonisolated(unsafe) var activeDownloadURLTask: URLSessionTask?

    nonisolated let sessionLock = NSLock()
    nonisolated(unsafe) var signedSessionClients: [String: SignedSessionClient] = [:]
    nonisolated(unsafe) var pendingAuthState: [String: (authURL: String, callbackURL: String, state: String)] = [:]
    private var activeWebAuthSession: ASWebAuthenticationSession?
    private let webAuthContextProvider = WebAuthContextProvider()

    nonisolated let gatewayCacheLock = NSLock()
    nonisolated(unsafe) var gatewayUnavailableUntil: [String: Date] = [:]

    nonisolated static let settingsPrefix = "losslessplayer.ext.settings."
    nonisolated static let sessionConfigPrefix = "losslessplayer.ext.signedSession.config."
    nonisolated static let sessionRecordPrefix = "losslessplayer.ext.signedSession.record."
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

    nonisolated func isCandidateCancelled(_ candidateID: String?) -> Bool {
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

    nonisolated func setOperationStatus(_ text: String?) {
        Task { @MainActor [weak self] in
            self?.activeOperationStatus = text
        }
    }

    nonisolated func setDownloadProgress(_ progress: Double?, status: String? = nil) {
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

    nonisolated func makeSignedSessionClient(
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

    nonisolated static func extractState(from authURLString: String) -> String {
        guard let components = URLComponents(string: authURLString),
              let cbValue = components.queryItems?.first(where: { $0.name == "cb" })?.value,
              let cbComponents = URLComponents(string: cbValue),
              let state = cbComponents.queryItems?.first(where: { $0.name == "state" })?.value else {
            return ""
        }
        return state
    }

    nonisolated func getOrCreateSignedSessionClient(for extensionID: String) -> SignedSessionClient? {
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

    nonisolated func storePendingAuth(_ value: (authURL: String, callbackURL: String, state: String), for extensionID: String) {
        sessionLock.withLock {
            pendingAuthState[extensionID] = value
        }
        Task { @MainActor [weak self] in
            self?.pendingVerificationURL = URL(string: value.authURL)
            self?.pendingVerificationExtensionID = extensionID
        }
    }

    nonisolated func cachedPendingAuth(for extensionID: String) -> (authURL: String, callbackURL: String, state: String)? {
        sessionLock.withLock {
            pendingAuthState[extensionID]
        }
    }

    nonisolated func saveSignedSessionConfig(_ config: SignedSessionConfig, for extensionID: String) {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: Self.sessionConfigKey(for: extensionID))
        }
    }

    nonisolated static func loadSignedSessionConfig(for extensionID: String) -> SignedSessionConfig? {
        guard let data = UserDefaults.standard.data(forKey: sessionConfigKey(for: extensionID)) else {
            return nil
        }
        return try? JSONDecoder().decode(SignedSessionConfig.self, from: data)
    }

    nonisolated static func saveSignedSessionRecord(_ record: SignedSessionRecord, for extensionID: String) {
        if let data = try? JSONEncoder().encode(record) {
            UserDefaults.standard.set(data, forKey: Self.sessionRecordKey(for: extensionID))
        }
    }

    nonisolated static func loadSignedSessionRecord(for extensionID: String) -> SignedSessionRecord {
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

    nonisolated func appendLog(level: String, category: String, message: String) {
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

    nonisolated func truncateForLog(_ text: String, limit: Int = 8000) -> String {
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

                let existingLyrics = pluginResult?.lyrics?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if existingLyrics.isEmpty, let resolvedStore {
                    if let harvestedLyrics = await fetchLyricsPass(
                        for: candidate,
                        skipExtensionID: nil,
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
        skipExtensionID: String?,
        store: ExtensionStore
    ) async -> String? {
        activeOperationStatus = "Поиск текста песни..."
        let candidateSources = candidate.allSources.filter { src in
            guard let skipExtensionID else { return true }
            return src.extensionID != skipExtensionID
        }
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
            if let skipExtensionID, ext.id == skipExtensionID { continue }
            guard !visitedIDs.contains(ext.id) else { continue }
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
        } else if savedURL.pathExtension.lowercased() == "m4a",
                  savedURL.deletingLastPathComponent().standardizedFileURL == tracksDirectory.standardizedFileURL {
            destinationURL = savedURL
        } else {
            destinationURL = uniqueDestinationURL(in: tracksDirectory, baseName: baseName, fileExtension: "m4a")
        }

        activeDownloadProgress = 0.88
        activeOperationStatus = "Финализация ALAC..."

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
            appendLog(level: "INFO", category: "ALAC", message: "Файл уже ALAC без доп. тегов, перемещён в \(destinationURL.path)")
            return destinationURL
        }

        let tempOutputURL = tracksDirectory.appendingPathComponent(".alac_\(UUID().uuidString).m4a")
        defer { try? fm.removeItem(at: tempOutputURL) }

        do {
            try await ALACConverterBridge.remuxOrConvertToALAC(
                sourceURL: savedURL,
                destinationURL: tempOutputURL,
                isAlreadyALAC: isAlreadyALAC,
                hintedBitDepth: pluginResult?.bitDepth,
                hintedSampleRate: pluginResult?.sampleRate,
                metadata: metadataItems,
                log: { [weak self] level, msg in
                    self?.appendLog(level: level, category: "ALAC", message: msg)
                }
            )
        } catch {
            appendLog(level: "ERROR", category: "ALAC", message: "Сбой обработки ALAC: \(error.localizedDescription)")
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
}
