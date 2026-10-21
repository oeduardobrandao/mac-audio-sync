import Foundation
import SyncCore

public enum AppConstants {
    /// Default TCP port the Host listens on (falls back to an ephemeral port if busy).
    public static let tcpPort: UInt16 = 52740
    /// Stream sample rate for file and click sources (host converts files to this rate).
    public static let fileStreamRate: Double = 44_100
    /// File/click producers stay this far ahead of playback.
    public static let fileLeadNs: Int64 = 3_000_000_000
    /// Delay between a transport command on the Host and its audible effect everywhere.
    public static let commandDelayNs: Int64 = 250_000_000
    /// Default capture-to-speaker latency for system audio.
    public static let defaultLiveLatencyMs: Double = 300
    /// Ring capacity (2^21 frames ≈ 47 s at 44.1 kHz).
    public static let ringCapacityLog2: UInt32 = 21
    /// Frames of history the Host sends to a Speaker that joins mid-stream.
    public static let joinBacklogFrames: Int64 = 5 * 48_000
    /// Max frames per audio wire message.
    public static let maxFramesPerChunk = 4096
    public static let appVersion = "1.0"
}

/// The single source of local time for anything sync-related. Never use Date/DispatchTime for
/// timestamps: the fake-clock test hook only applies through SyncCore.
public enum HostClock {
    public static func nowNs() -> Int64 { sc_now_ns() }
    public static func ticksToNs(_ ticks: UInt64) -> Int64 { sc_ticks_to_ns(ticks) }
}

public enum DeviceIdentity {
    public static var name: String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }

    /// Stable per-install identifier.
    public static var id: String {
        let key = "deviceID"
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }
}
