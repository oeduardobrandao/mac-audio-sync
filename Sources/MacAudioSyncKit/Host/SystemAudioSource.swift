import Foundation
import CoreAudio

public enum SystemAudioError: Error, CustomStringConvertible {
    case unsupportedOS
    case ownProcessNotFound
    case tapCreationFailed(OSStatus)
    case aggregateDeviceFailed(OSStatus)
    case ioProcFailed(OSStatus)
    case noOutputDevice

    public var description: String {
        switch self {
        case .unsupportedOS: return "System audio capture needs macOS 14.2 or later."
        case .ownProcessNotFound: return "Could not identify this app's audio process (start local output first)."
        case .tapCreationFailed(let s): return "Could not tap system audio (\(s)). Allow \"System Audio Recording\" in System Settings › Privacy & Security."
        case .aggregateDeviceFailed(let s): return "Could not create the capture device (\(s))."
        case .ioProcFailed(let s): return "Could not start capture (\(s))."
        case .noOutputDevice: return "No default output device."
        }
    }
}

/// Captures everything other apps play (Core Audio process tap, macOS 14.2+), mutes the
/// originals, and streams it so every device — including this one — plays it at
/// capture time + latencyMs.
///
/// Behaviour:
///  - Resolve own process AudioObjectID (kAudioHardwarePropertyTranslatePIDToProcessObject);
///    if unknown → throw ownProcessNotFound (a tap including ourselves would feed back).
///  - CATapDescription(stereoGlobalTapButExcludeProcesses: [own]), muteBehavior .mutedWhenTapped,
///    isPrivate, AudioHardwareCreateProcessTap; private aggregate device whose main sub-device is
///    the default output device and whose tap list contains the tap (drift compensation on,
///    tap auto-start); IOProc via AudioDeviceCreateIOProcIDWithBlock on a dedicated queue.
///  - IOProc (RT): sc_ring_write_abl into engine.ring at an atomic frame counter starting at the
///    engine's producedEnd at activation; record the latest (frame, inInputTime host ns) stamp
///    (try-lock, skip if busy). Discontinuities in mSampleTime restart the frame/time pairing.
///  - A 250 ms timer on engine.queue: on the first stamp beginSegment(startFrame: firstFrame,
///    anchorFrame: firstFrame, anchorHostNs: captureNs + latency, fps: tap nominal rate); then
///    every ~2 s re-anchor with fps = least-squares slope of (frame, captureNs) over the last 60 s
///    (clamped to nominal ± 0.1 %) at the latest stamp.
///  - deactivate(): stop + destroy IOProc, aggregate device and tap (order matters), end segment
///    at producedEnd. Also restarts itself if the default output device changes.
public final class SystemAudioSource: HostSource {
    public init(latencyMs: Double = AppConstants.defaultLiveLatencyMs) {
        self.latencyMs = latencyMs
    }

    public static var isSupported: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    public var kind: SourceKind { .systemAudio }
    /// Applies on the next activation.
    public var latencyMs: Double
    /// Main queue: asynchronous failures after activation.
    public var onError: ((String) -> Void)?

    public func activate(engine: HostEngine) throws { fatalError("unimplemented") }
    public func deactivate() { fatalError("unimplemented") }
}
