import Foundation
import CoreAudio

public struct OutputDeviceInfo: Equatable, Sendable {
    public var id: AudioDeviceID
    public var uid: String
    public var name: String
    public var sampleRate: Double
    /// kAudioDevicePropertyLatency (output scope) + kAudioStreamPropertyLatency of the first output stream.
    public var latencyFrames: UInt32
    public var safetyOffsetFrames: UInt32
    public var bufferFrames: UInt32
    public var transportType: UInt32

    public init(id: AudioDeviceID, uid: String, name: String, sampleRate: Double, latencyFrames: UInt32,
                safetyOffsetFrames: UInt32, bufferFrames: UInt32, transportType: UInt32) {
        self.id = id; self.uid = uid; self.name = name; self.sampleRate = sampleRate
        self.latencyFrames = latencyFrames; self.safetyOffsetFrames = safetyOffsetFrames
        self.bufferFrames = bufferFrames; self.transportType = transportType
    }

    /// Time from the AUHAL output timestamp to sound leaving the device.
    public var latencyNs: Int64 {
        sampleRate > 0 ? Int64(Double(latencyFrames) / sampleRate * 1e9) : 0
    }
}

/// Core Audio HAL helpers (implemented by the Output module).
public enum AudioDevices {
    public static func defaultOutputDevice() -> AudioDeviceID? {
        var address = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        guard let device: AudioDeviceID = getScalar(AudioObjectID(kAudioObjectSystemObject), &address),
              device != kAudioObjectUnknown else { return nil }
        return device
    }

    public static func info(for device: AudioDeviceID) -> OutputDeviceInfo? {
        var nameAddress = propertyAddress(kAudioObjectPropertyName)
        var rateAddress = propertyAddress(kAudioDevicePropertyNominalSampleRate)
        guard let name = getString(device, &nameAddress),
              let sampleRate: Float64 = getScalar(device, &rateAddress), sampleRate > 0 else { return nil }

        var latencyAddress = propertyAddress(kAudioDevicePropertyLatency, scope: kAudioObjectPropertyScopeOutput)
        var safetyAddress = propertyAddress(kAudioDevicePropertySafetyOffset, scope: kAudioObjectPropertyScopeOutput)
        var bufferAddress = propertyAddress(kAudioDevicePropertyBufferFrameSize)
        var transportAddress = propertyAddress(kAudioDevicePropertyTransportType)

        let deviceLatency: UInt32 = getScalar(device, &latencyAddress) ?? 0
        return OutputDeviceInfo(
            id: device,
            uid: deviceUID(device) ?? "",
            name: name,
            sampleRate: sampleRate,
            latencyFrames: deviceLatency &+ firstOutputStreamLatency(device),
            safetyOffsetFrames: getScalar(device, &safetyAddress) ?? 0,
            bufferFrames: getScalar(device, &bufferAddress) ?? 0,
            transportType: getScalar(device, &transportAddress) ?? 0
        )
    }

    public static func deviceUID(_ device: AudioDeviceID) -> String? {
        var address = propertyAddress(kAudioDevicePropertyDeviceUID)
        return getString(device, &address)
    }

    /// Calls `block` on `queue` whenever the default output device changes. Keep the token alive;
    /// releasing it removes the listener.
    public static func observeDefaultOutputDevice(queue: DispatchQueue, _ block: @escaping () -> Void) -> AnyObject {
        _ = halNotificationThread
        return PropertyListenerToken(
            object: AudioObjectID(kAudioObjectSystemObject),
            addresses: [propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)],
            queue: queue,
            block: block
        )
    }

    /// Calls `block` on `queue` when the device's nominal sample rate, latency, or stream
    /// configuration changes, or the device dies. Releasing the token removes the listener.
    public static func observeDevice(_ device: AudioDeviceID, queue: DispatchQueue, _ block: @escaping () -> Void) -> AnyObject {
        _ = halNotificationThread
        return PropertyListenerToken(
            object: device,
            addresses: [
                propertyAddress(kAudioDevicePropertyNominalSampleRate),
                propertyAddress(kAudioDevicePropertyLatency, scope: kAudioObjectPropertyScopeOutput),
                propertyAddress(kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeOutput),
                propertyAddress(kAudioDevicePropertyDeviceIsAlive),
            ],
            queue: queue,
            block: block
        )
    }

    /// Lets the HAL deliver property notifications from its own thread instead of the main run loop,
    /// so listeners also fire in processes whose main thread doesn't run a run loop (CLI, tests).
    /// Process-wide and set once; block listeners are dispatched to their queues either way.
    private static let halNotificationThread: Void = {
        var address = propertyAddress(kAudioHardwarePropertyRunLoop)
        var runLoop: CFRunLoop?
        _ = withUnsafeMutablePointer(to: &runLoop) {
            AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                       UInt32(MemoryLayout<CFRunLoop?>.size), $0)
        }
    }()

    // MARK: - Property access

    private static func propertyAddress(_ selector: AudioObjectPropertySelector,
                                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func getScalar<T>(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress) -> T? {
        guard AudioObjectHasProperty(object, &address) else { return nil }
        var size = UInt32(MemoryLayout<T>.size)
        let value = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { value.deallocate() }
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, value)
        guard status == noErr, size == UInt32(MemoryLayout<T>.size) else { return nil }
        return value.pointee
    }

    private static func getString(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress) -> String? {
        guard AudioObjectHasProperty(object, &address) else { return nil }
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        // Pass a typed pointer so the compiler doesn't flag a raw pointer to a reference-holding variable.
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func firstOutputStreamLatency(_ device: AudioDeviceID) -> UInt32 {
        var streamsAddress = propertyAddress(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &streamsAddress, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioStreamID>.size) else { return 0 }
        var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
        guard AudioObjectGetPropertyData(device, &streamsAddress, 0, nil, &size, &streams) == noErr,
              let first = streams.first else { return 0 }
        var latencyAddress = propertyAddress(kAudioStreamPropertyLatency)
        return getScalar(first, &latencyAddress) ?? 0
    }
}

/// Removes its property listeners when released. The block is stored with its imported block type so
/// the exact same block object is passed to Add and Remove (bridging a Swift closure twice would
/// create two distinct blocks and the removal would silently fail).
private final class PropertyListenerToken {
    private let object: AudioObjectID
    private let addresses: [AudioObjectPropertyAddress]
    private let queue: DispatchQueue
    private let listener: AudioObjectPropertyListenerBlock

    init(object: AudioObjectID, addresses: [AudioObjectPropertyAddress], queue: DispatchQueue,
         block: @escaping () -> Void) {
        let listener: AudioObjectPropertyListenerBlock = { _, _ in block() }
        var registered: [AudioObjectPropertyAddress] = []
        for var address in addresses
        where AudioObjectAddPropertyListenerBlock(object, &address, queue, listener) == noErr {
            registered.append(address)
        }
        self.object = object
        self.queue = queue
        self.listener = listener
        self.addresses = registered
    }

    deinit {
        for var address in addresses {
            AudioObjectRemovePropertyListenerBlock(object, &address, queue, listener)
        }
    }
}
