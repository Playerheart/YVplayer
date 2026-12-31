import Foundation
import ActivityKit

public struct PlaybackActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        public var title: String
        public var artist: String
        public var formatBadge: String
        public var routeName: String
        public var isPlaying: Bool
        public var currentTime: TimeInterval
        public var duration: TimeInterval
        public var sampleRate: Double
        public var peakDBFS: Float

        public init(
            title: String,
            artist: String,
            formatBadge: String,
            routeName: String,
            isPlaying: Bool,
            currentTime: TimeInterval,
            duration: TimeInterval,
            sampleRate: Double,
            peakDBFS: Float
        ) {
            self.title = title
            self.artist = artist
            self.formatBadge = formatBadge
            self.routeName = routeName
            self.isPlaying = isPlaying
            self.currentTime = currentTime
            self.duration = duration
            self.sampleRate = sampleRate
            self.peakDBFS = peakDBFS
        }

        public var progress: Double {
            guard duration > 0 else { return 0 }
            return min(max(currentTime / duration, 0), 1)
        }
    }

    public var sessionID: String

    public init(sessionID: String) {
        self.sessionID = sessionID
    }
}

public enum PlaybackCommand: String, CaseIterable {
    case togglePlayPause = "com.local.losslessplayer.cmd.toggle"
    case skipBackward15 = "com.local.losslessplayer.cmd.back15"
    case skipForward15 = "com.local.losslessplayer.cmd.fwd15"
    case nextTrack = "com.local.losslessplayer.cmd.next"
    case previousTrack = "com.local.losslessplayer.cmd.prev"

    public func postDarwinNotification() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(
            center,
            CFNotificationName(rawValue as CFString),
            nil,
            nil,
            true
        )
    }
}
