import Foundation
import JavaScriptCore
import Combine

@MainActor
final class ExtensionRuntime: ObservableObject {
    @Published private(set) var isSearching = false
    @Published private(set) var downloadingCandidateIDs: Set<String> = []
    @Published var lastStatus: String?

    private let fm = FileManager.default
    private let workerQueue = DispatchQueue(label: "losslessplayer.extension.runtime", qos: .userInitiated)

    func search(
        query: String,
        using extensions: [InstalledExtension],
        store: ExtensionStore
    ) async -> [RemoteTrackCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !extensions.isEmpty else {
            return []
        }

        isSearching = true
        lastStatus = nil

        var allResults: [RemoteTrackCandidate] = []
        var failedCount = 0

        for ext in extensions {
            guard let script = store.readEntryScript(for: ext), !script.isEmpty else {
                failedCount += 1
                continue
            }

            do {
                let items = try await executeSearch(query: trimmed, script: script, ext: ext)
                allResults.append(contentsOf: items)
            } catch {
                failedCount += 1
            }
        }

        isSearching = false
        if allResults.isEmpty && failedCount > 0 {
            lastStatus = "Плагины не вернули результатов (ошибок: \(failedCount))."
        } else {
            lastStatus = "Найдено треков: \(allResults.count)."
        }

        return allResults
    }

    func downloadTrack(
        _ candidate: RemoteTrackCandidate,
        to tracksDirectory: URL
    ) async throws -> URL {
        guard let url = URL(string: candidate.downloadURL),
              url.scheme == "https" || url.scheme == "http" else {
            throw ExtensionError.invalidRegistryURL
        }

        downloadingCandidateIDs.insert(candidate.id)
        defer { downloadingCandidateIDs.remove(candidate.id) }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
        request.setValue("LosslessPlayer/1.0", forHTTPHeaderField: "User-Agent")
        candidate.headers?.forEach { key, value in
            request.setValue(value, forHTTPHeaderField: key)
        }

        let (tempURL, response) = try await URLSession.shared.download(for: request)
        defer { try? fm.removeItem(at: tempURL) }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw ExtensionError.badHTTPStatus(http.statusCode)
        }

        if !fm.fileExists(atPath: tracksDirectory.path) {
            try fm.createDirectory(at: tracksDirectory, withIntermediateDirectories: true)
        }

        let fileExt = resolvedFileExtension(for: candidate, response: response, sourceURL: url)
        let baseName = sanitizedFileName("\(candidate.artist) - \(candidate.title)")
        let destinationURL = uniqueDestinationURL(
            in: tracksDirectory,
            baseName: baseName,
            fileExtension: fileExt
        )

        do {
            try fm.moveItem(at: tempURL, to: destinationURL)
            lastStatus = "Сохранено: \(destinationURL.lastPathComponent)"
            return destinationURL
        } catch {
            throw ExtensionError.fileWriteFailed(error.localizedDescription)
        }
    }

    private func executeSearch(
        query: String,
        script: String,
        ext: InstalledExtension
    ) async throws -> [RemoteTrackCandidate] {
        try await withCheckedThrowingContinuation { continuation in
            workerQueue.async {
                guard let context = JSContext() else {
                    continuation.resume(returning: [])
                    return
                }

                var jsErrorMessage: String?
                context.exceptionHandler = { _, exception in
                    jsErrorMessage = exception?.toString()
                }

                self.installHostBridge(into: context)
                context.evaluateScript(script)

                if let jsErrorMessage {
                    continuation.resume(throwing: ExtensionError.archiveInvalid(jsErrorMessage))
                    return
                }

                let escapedQuery = Self.jsonLiteral(query)
                let invocation = """
                (function() {
                    var fn = (typeof searchTracks === 'function') ? searchTracks
                           : (typeof search === 'function') ? search
                           : (globalThis.default && typeof globalThis.default.search === 'function') ? globalThis.default.search
                           : (globalThis.plugin && typeof globalThis.plugin.search === 'function') ? globalThis.plugin.search
                           : null;
                    if (!fn) { return JSON.stringify([]); }
                    var result = fn(\(escapedQuery));
                    if (result && typeof result.then === 'function') {
                        return null;
                    }
                    return JSON.stringify(result || []);
                })();
                """

                if let rawValue = context.evaluateScript(invocation) {
                    if let jsonString = rawValue.toString(),
                       jsonString != "null",
                       jsonString != "undefined",
                       let data = jsonString.data(using: .utf8) {
                        let parsed = Self.parseCandidates(from: data, extensionID: ext.id)
                        continuation.resume(returning: parsed)
                        return
                    }
                }

                continuation.resume(returning: [])
            }
        }
    }

    private func installHostBridge(into context: JSContext) {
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

        let consoleLog: @convention(block) (String) -> Void = { _ in }
        let consoleObj = JSValue(newObjectIn: context)
        consoleObj?.setObject(consoleLog, forKeyedSubscript: "log" as NSString)
        consoleObj?.setObject(consoleLog, forKeyedSubscript: "warn" as NSString)
        consoleObj?.setObject(consoleLog, forKeyedSubscript: "error" as NSString)
        context.setObject(consoleObj, forKeyedSubscript: "console" as NSString)

        let syncFetch: @convention(block) (String, String?) -> String = { urlString, optionsJSON in
            guard let url = URL(string: urlString),
                  url.scheme == "https" || url.scheme == "http" else {
                return "{\"ok\":false,\"status\":0,\"body\":\"\"}"
            }

            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            if let optionsJSON,
               let data = optionsJSON.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let method = dict["method"] as? String {
                    request.httpMethod = method
                }
                if let headers = dict["headers"] as? [String: String] {
                    headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
                }
                if let body = dict["body"] as? String {
                    request.httpBody = body.data(using: .utf8)
                }
            }

            let semaphore = DispatchSemaphore(value: 0)
            var statusCode = 0
            var bodyString = ""

            let task = URLSession.shared.dataTask(with: request) { data, response, _ in
                if let http = response as? HTTPURLResponse {
                    statusCode = http.statusCode
                }
                if let data {
                    bodyString = String(data: data, encoding: .utf8) ?? ""
                }
                semaphore.signal()
            }
            task.resume()
            _ = semaphore.wait(timeout: .now() + 25)

            let payload: [String: Any] = [
                "ok": (200...299).contains(statusCode),
                "status": statusCode,
                "body": bodyString
            ]

            guard let encoded = try? JSONSerialization.data(withJSONObject: payload),
                  let text = String(data: encoded, encoding: .utf8) else {
                return "{\"ok\":false,\"status\":0,\"body\":\"\"}"
            }
            return text
        }
        context.setObject(syncFetch, forKeyedSubscript: "__nativeFetch" as NSString)

        let polyfill = """
        function fetch(url, options) {
            var raw = __nativeFetch(String(url), options ? JSON.stringify(options) : null);
            var parsed = JSON.parse(raw);
            return {
                ok: parsed.ok,
                status: parsed.status,
                text: function() { return parsed.body; },
                json: function() { return JSON.parse(parsed.body || "{}"); }
            };
        }
        """
        context.evaluateScript(polyfill)
    }

    private static func parseCandidates(from data: Data, extensionID: String) -> [RemoteTrackCandidate] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }

        let items: [[String: Any]]
        if let array = root as? [[String: Any]] {
            items = array
        } else if let dict = root as? [String: Any],
                  let nested = (dict["tracks"] as? [[String: Any]])
                    ?? (dict["items"] as? [[String: Any]])
                    ?? (dict["results"] as? [[String: Any]]) {
            items = nested
        } else {
            return []
        }

        return items.compactMap { item in
            guard let downloadURL = (item["download_url"] as? String)
                ?? (item["downloadURL"] as? String)
                ?? (item["url"] as? String),
                  !downloadURL.isEmpty else {
                return nil
            }

            let title = (item["title"] as? String) ?? (item["name"] as? String) ?? "Без названия"
            let artist = (item["artist"] as? String) ?? (item["artist_name"] as? String) ?? "Неизвестный исполнитель"
            let album = (item["album"] as? String) ?? (item["album_name"] as? String) ?? ""
            let id = (item["id"] as? String) ?? "\(extensionID)-\(downloadURL.hashValue)"
            let duration = (item["duration"] as? TimeInterval)
                ?? (item["duration_sec"] as? TimeInterval)
                ?? 0
            let quality = (item["quality"] as? String)
                ?? (item["format"] as? String)?.uppercased()
                ?? "LOSSLESS"
            let ext = ((item["ext"] as? String)
                ?? (item["file_extension"] as? String)
                ?? (item["format"] as? String)
                ?? "flac")
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                .lowercased()
            let headers = item["headers"] as? [String: String]
            let artworkURL = (item["artwork_url"] as? String) ?? (item["cover"] as? String)

            return RemoteTrackCandidate(
                id: id,
                extensionID: extensionID,
                title: title,
                artist: artist,
                album: album,
                duration: duration,
                qualityBadge: quality,
                fileExtension: ext.isEmpty ? "flac" : ext,
                downloadURL: downloadURL,
                headers: headers,
                artworkURL: artworkURL
            )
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
        return candidate.fileExtension.isEmpty ? "flac" : candidate.fileExtension
    }

    private func sanitizedFileName(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = raw.components(separatedBy: forbidden).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "track_\(Int(Date().timeIntervalSince1970))" : cleaned
    }

    private func uniqueDestinationURL(
        in directory: URL,
        baseName: String,
        fileExtension: String
    ) -> URL {
        var candidate = directory.appendingPathComponent("\(baseName).\(fileExtension)")
        var index = 1
        while fm.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName) (\(index)).\(fileExtension)")
            index += 1
        }
        return candidate
    }

    private static func jsonLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let arrayString = String(data: data, encoding: .utf8),
              arrayString.count >= 2 else {
            return "\"\""
        }
        return String(arrayString.dropFirst().dropLast())
    }
}
