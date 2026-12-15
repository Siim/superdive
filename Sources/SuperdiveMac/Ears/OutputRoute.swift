import CoreAudio
import Foundation
import SuperdiveCore

/// Reads where sound goes and whether another app is playing, from CoreAudio. Reads only: nothing is played or changed.
public enum OutputRouteReader {
    /// The default output device's route.
    public static func current() -> OutputRoute {
        guard let device = defaultOutputDevice() else { return .unknown }
        guard let transport: UInt32 = property(device, kAudioDevicePropertyTransportType, scope: kAudioObjectPropertyScopeGlobal)
        else { return .unknown }
        return route(transport: transport,
                     dataSource: property(device, kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeOutput))
    }

    /// The route for a device's transport type and, for the built-in device, its selected output data source.
    public static func route(transport: UInt32, dataSource: UInt32?) -> OutputRoute {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn:
            // 'hdpn' is the headphone jack; 'ispk' (and older Macs without a data source) the speakers.
            return dataSource == fourCC("hdpn") ? .headphones : .builtInSpeakers
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return .bluetooth
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeAirPlay:
            // A display's speakers or AirPlay speakers: out in the room, like the built-in ones.
            return .externalSpeakers
        case kAudioDeviceTransportTypeUnknown:
            return .unknown
        default:
            return .external
        }
    }

    /// True while a process other than this one is running audio output (playing, or holding the output open).
    public static func otherProcessPlaying() -> Bool {
        let own = ProcessInfo.processInfo.processIdentifier
        for process in objects(kAudioHardwarePropertyProcessObjectList) {
            guard let pid: pid_t = property(process, kAudioProcessPropertyPID, scope: kAudioObjectPropertyScopeGlobal),
                  pid != own,
                  let running: UInt32 = property(process, kAudioProcessPropertyIsRunningOutput,
                                                 scope: kAudioObjectPropertyScopeGlobal)
            else { continue }
            if running != 0 { return true }
        }
        return false
    }

    /// The bundle IDs of the other processes recording from an input now, for `AddressPolicy.inCall(micHolders:)`: a
    /// call app or a browser among them means a call is on, even behind the app in front.
    public static func micHolders() -> [String] {
        let own = ProcessInfo.processInfo.processIdentifier
        return objects(kAudioHardwarePropertyProcessObjectList).compactMap { process in
            guard let pid: pid_t = property(process, kAudioProcessPropertyPID, scope: kAudioObjectPropertyScopeGlobal),
                  pid != own,
                  let running: UInt32 = property(process, kAudioProcessPropertyIsRunningInput,
                                                 scope: kAudioObjectPropertyScopeGlobal),
                  running != 0
            else { return nil }
            return bundleID(of: process)
        }
    }

    private static func bundleID(of process: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(process, &address) else { return nil }
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(process, &address, 0, nil, &size, &value) == noErr,
              let id = value?.takeRetainedValue() as String?, !id.isEmpty else { return nil }
        return id
    }

    static func fourCC(_ code: String) -> UInt32 {
        code.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func defaultOutputDevice() -> AudioObjectID? {
        let device: AudioObjectID? = property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                                              scope: kAudioObjectPropertyScopeGlobal)
        return device == kAudioObjectUnknown ? nil : device
    }

    private static func property<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                    scope: AudioObjectPropertyScope) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(object, &address) else { return nil }
        var size = UInt32(MemoryLayout<T>.size)
        let value = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<T>.size, alignment: MemoryLayout<T>.alignment)
        defer { value.deallocate() }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, value) == noErr else { return nil }
        return value.load(as: T.self)
    }

    private static func objects(_ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }
}
