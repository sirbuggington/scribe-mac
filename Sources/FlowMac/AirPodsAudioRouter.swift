// Built-in AirPods 48 kHz High Stereo & Zero-Stream Instant Mic + Seamless Mic Routing.
//
// CoreAudio BTAudioHALPlugin Stereo HFP property handling (`btfo`, `shsp`, `shal`, `avcp`),
// volume/balance transition guards, and zero-stream `IOProc` transport warming are adapted from
// Airband (https://tangled.org/kaeden.codes/airband), MIT License, Copyright (c) 2026 Kaeden Murphy.

import Foundation
import AppKit
import AudioToolbox
import CoreAudio
import FlowCore

// MARK: - BTAudioHALPlugin CoreAudio Selectors

enum BTAudioProperty {
    /// `'shsp'` — kBluetoothAudioDevicePropertyStereoHFPSupported (UInt32: 0 or 1)
    static let stereoHFPSupported: AudioObjectPropertySelector = 0x7368_7370
    /// `'shal'` — kBluetoothAudioDevicePropertyStereoHFPAllowed (UInt32: 0 or 1; 0 when BT HID blocks Stereo HFP)
    static let stereoHFPAllowed: AudioObjectPropertySelector = 0x7368_616C
    /// `'btfo'` — kBluetoothAudioDevicePropertyFormat (CFDictionary { "kBluetoothAudioDevicePropertyFormat": NSNumber })
    static let format: AudioObjectPropertySelector = 0x6274_666F
    /// `'avcp'` — kBluetoothAudioDevicePropertyCurrentAudioProfile (UInt32 FourCC)
    static let currentAudioProfile: AudioObjectPropertySelector = 0x6176_6370

    static let formatDictKey = "kBluetoothAudioDevicePropertyFormat"
    static let formatA2DP: UInt32 = 0
    static let formatStereoHFP: UInt32 = 1

    /// `'tacl'` — A2DP output-only stereo
    static let profileA2DP: UInt32 = 0x7461_636C
    /// `'tsco'` — SCO / Stereo HFP bidirectional
    static let profileSCO: UInt32 = 0x7473_636F
}

// MARK: - Public Status Snapshot

public enum AirPodsHighStereoState: Sendable, Equatable {
    case dormant
    case switching
    case active48kHz(instantMic: Bool)
    case waitingForAudioPause
    case blockedByBluetoothHID
    case pausedForIdle
    case managedByExternalAirband
    case unsupported

    public var label: String {
        switch self {
        case .dormant: return "Off"
        case .switching: return "Switching…"
        case .active48kHz(let instant): return instant ? "48 kHz High Stereo · Instant Mic" : "48 kHz High Stereo"
        case .waitingForAudioPause: return "48 kHz A2DP · Waiting for brief pause"
        case .blockedByBluetoothHID: return "Blocked by Bluetooth keyboard/mouse (using MacBook mic)"
        case .pausedForIdle: return "Paused to save AirPods battery"
        case .managedByExternalAirband: return "Managed by Airband app"
        case .unsupported: return "Not supported by this headset (using MacBook mic)"
        }
    }
}

public struct AudioRoutingSnapshot: Sendable, Equatable {
    public let activeInputName: String
    public let activeInputDeviceID: AudioDeviceID?
    public let connectedHeadsetName: String?
    public let headsetSampleRateHz: Double
    public let highStereoState: AirPodsHighStereoState
    public let isStandaloneAirbandRunning: Bool
    public let usingBuiltInFallbackForAirPods: Bool

    public init(
        activeInputName: String,
        activeInputDeviceID: AudioDeviceID?,
        connectedHeadsetName: String?,
        headsetSampleRateHz: Double,
        highStereoState: AirPodsHighStereoState,
        isStandaloneAirbandRunning: Bool,
        usingBuiltInFallbackForAirPods: Bool
    ) {
        self.activeInputName = activeInputName
        self.activeInputDeviceID = activeInputDeviceID
        self.connectedHeadsetName = connectedHeadsetName
        self.headsetSampleRateHz = headsetSampleRateHz
        self.highStereoState = highStereoState
        self.isStandaloneAirbandRunning = isStandaloneAirbandRunning
        self.usingBuiltInFallbackForAirPods = usingBuiltInFallbackForAirPods
    }

    public static let initial = AudioRoutingSnapshot(
        activeInputName: "System Default",
        activeInputDeviceID: nil,
        connectedHeadsetName: nil,
        headsetSampleRateHz: 0,
        highStereoState: .dormant,
        isStandaloneAirbandRunning: false,
        usingBuiltInFallbackForAirPods: false
    )
}

public struct BluetoothHeadsetSnapshot: Sendable, Equatable {
    public let outputDeviceID: AudioDeviceID
    public let inputDeviceID: AudioDeviceID?
    public let name: String
    public let outputUID: String
    public let stereoHFPSupported: Bool
    public let stereoHFPAllowed: Bool?
    public let formatSettable: Bool
    public let currentProfileRaw: UInt32?
    public let nominalSampleRate: Double
    public let isOutputRunning: Bool
    public let isInputRunning: Bool
    public let isDefaultOutput: Bool

    public var isBlockedByHID: Bool {
        stereoHFPSupported && stereoHFPAllowed == false
    }

    public var canUseStereoHFP: Bool {
        stereoHFPSupported && formatSettable && !isBlockedByHID
    }

    public var isInSCO: Bool {
        currentProfileRaw == BTAudioProperty.profileSCO
    }

    public var isInA2DP: Bool {
        currentProfileRaw == BTAudioProperty.profileA2DP
    }

    public var isHighStereo: Bool {
        isInSCO && nominalSampleRate >= 44_100.0
    }

    public var isLowStereo: Bool {
        isInSCO && nominalSampleRate > 16_000.0 && nominalSampleRate < 44_100.0
    }
}

// MARK: - Leak-Free CoreAudio Property Listener Token

final class CadenceCoreAudioListenerToken: @unchecked Sendable {
    private final class Context: @unchecked Sendable {
        let queue: DispatchQueue
        let block: @Sendable () -> Void
        private let lock = NSLock()
        private var invalidated = false

        init(queue: DispatchQueue, block: @escaping @Sendable () -> Void) {
            self.queue = queue
            self.block = block
        }

        var isInvalidated: Bool { lock.withLock { invalidated } }
        func markInvalidated() { lock.withLock { invalidated = true } }
    }

    private final class RegistryBox: @unchecked Sendable {
        private let lock = NSLock()
        private var nextTokenID: UInt = 1
        private var map: [UInt: Context] = [:]

        func insert(_ ctx: Context) -> UInt {
            lock.withLock {
                let assigned = nextTokenID
                nextTokenID &+= 1
                if nextTokenID == 0 { nextTokenID = 1 }
                map[assigned] = ctx
                return assigned
            }
        }

        func lookup(_ id: UInt) -> Context? {
            lock.withLock { map[id] }
        }

        @discardableResult
        func remove(_ id: UInt) -> Context? {
            lock.withLock { map.removeValue(forKey: id) }
        }
    }

    private static let sharedRegistry = RegistryBox()

    private static let trampoline: AudioObjectPropertyListenerProc = { _, _, _, clientData in
        guard let clientData else { return noErr }
        let id = UInt(bitPattern: clientData)
        guard let ctx = sharedRegistry.lookup(id) else { return noErr }
        ctx.queue.async {
            guard !ctx.isInvalidated else { return }
            ctx.block()
        }
        return noErr
    }

    private let objectID: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let tokenID: UInt
    private let lock = NSLock()
    private var invalidated = false

    static func register(
        objectID: AudioObjectID,
        address: AudioObjectPropertyAddress,
        queue: DispatchQueue,
        block: @escaping @Sendable () -> Void
    ) -> CadenceCoreAudioListenerToken? {
        let ctx = Context(queue: queue, block: block)
        let id = sharedRegistry.insert(ctx)
        guard let clientData = UnsafeMutableRawPointer(bitPattern: id) else {
            sharedRegistry.remove(id)
            return nil
        }
        var addr = address
        let status = AudioObjectAddPropertyListener(objectID, &addr, Self.trampoline, clientData)
        guard status == noErr else {
            sharedRegistry.remove(id)
            return nil
        }
        return CadenceCoreAudioListenerToken(objectID: objectID, address: address, tokenID: id)
    }

    private init(objectID: AudioObjectID, address: AudioObjectPropertyAddress, tokenID: UInt) {
        self.objectID = objectID
        self.address = address
        self.tokenID = tokenID
    }

    func invalidate() {
        let shouldRemove = lock.withLock { () -> Bool in
            if invalidated { return false }
            invalidated = true
            return true
        }
        guard shouldRemove else { return }
        let removed = Self.sharedRegistry.remove(tokenID)
        removed?.markInvalidated()
        var addr = address
        let clientData = UnsafeMutableRawPointer(bitPattern: tokenID)
        _ = AudioObjectRemovePropertyListener(objectID, &addr, Self.trampoline, clientData)
    }

    deinit { invalidate() }
}

// MARK: - CoreAudio Hardware Queries & Volume Helpers

public enum CadenceCoreAudio {
    public static func allDevices() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        let status = devices.withUnsafeMutableBytes { buf in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, buf.baseAddress!)
        }
        return status == noErr ? devices : []
    }

    public static func defaultOutputDeviceID() -> AudioDeviceID {
        getUInt32(AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultOutputDevice) ?? 0
    }

    public static func defaultInputDeviceID() -> AudioDeviceID {
        getUInt32(AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultInputDevice) ?? 0
    }

    public static func isAlive(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0 else { return false }
        return (getUInt32(deviceID, selector: kAudioDevicePropertyDeviceIsAlive) ?? 0) != 0
    }

    public static func isRunningSomewhere(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0 else { return false }
        return (getUInt32(deviceID, selector: kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0) != 0
    }

    public static func transportType(_ deviceID: AudioDeviceID) -> UInt32? {
        guard deviceID != 0 else { return nil }
        return getUInt32(deviceID, selector: kAudioDevicePropertyTransportType)
    }

    public static func isBluetoothTransport(_ transport: UInt32?) -> Bool {
        guard let t = transport else { return false }
        return t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE
    }

    public static func deviceName(_ deviceID: AudioDeviceID) -> String? {
        guard deviceID != 0 else { return nil }
        return getCFString(deviceID, selector: kAudioObjectPropertyName)
    }

    public static func deviceUID(_ deviceID: AudioDeviceID) -> String? {
        guard deviceID != 0 else { return nil }
        return getCFString(deviceID, selector: kAudioDevicePropertyDeviceUID)
    }

    public static func nominalSampleRate(_ deviceID: AudioDeviceID) -> Double {
        guard deviceID != 0 else { return 0 }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate) == noErr ? rate : 0
    }

    public static func streamCount(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        guard deviceID != 0 else { return 0 }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr else { return 0 }
        return Int(size) / MemoryLayout<AudioStreamID>.size
    }

    public static func relatedDevices(_ deviceID: AudioDeviceID) -> [AudioDeviceID] {
        guard deviceID != 0 else { return [] }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyRelatedDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        let status = devices.withUnsafeMutableBytes { buf in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, buf.baseAddress!)
        }
        return status == noErr ? devices : []
    }

    public static func findBuiltInInputDevice() -> (id: AudioDeviceID, name: String)? {
        for dev in allDevices() where isAlive(dev) {
            guard transportType(dev) == kAudioDeviceTransportTypeBuiltIn,
                  streamCount(dev, scope: kAudioDevicePropertyScopeInput) > 0 else { continue }
            return (dev, deviceName(dev) ?? "MacBook Microphone")
        }
        return nil
    }

    public static func findWiredExternalInputDevice() -> (id: AudioDeviceID, name: String)? {
        let wiredTransports: Set<UInt32> = [
            kAudioDeviceTransportTypeUSB,
            kAudioDeviceTransportTypeThunderbolt,
            kAudioDeviceTransportTypeFireWire,
            kAudioDeviceTransportTypePCI,
            kAudioDeviceTransportTypeDisplayPort,
            kAudioDeviceTransportTypeHDMI
        ]
        for dev in allDevices() where isAlive(dev) {
            guard let t = transportType(dev),
                  wiredTransports.contains(t),
                  streamCount(dev, scope: kAudioDevicePropertyScopeInput) > 0 else { continue }
            return (dev, deviceName(dev) ?? "External Microphone")
        }
        return nil
    }

    public static func preferredNonBluetoothInputDevice() -> (id: AudioDeviceID?, name: String) {
        let defaultIn = defaultInputDeviceID()
        let defaultInName = deviceName(defaultIn) ?? "System Default"
        if defaultIn != 0,
           isAlive(defaultIn),
           !isBluetoothTransport(transportType(defaultIn)) {
            return (defaultIn, defaultInName)
        }
        if let builtIn = findBuiltInInputDevice() {
            return (builtIn.id, builtIn.name)
        }
        if let wired = findWiredExternalInputDevice() {
            return (wired.id, wired.name)
        }
        return (defaultIn != 0 ? defaultIn : nil, defaultInName)
    }

    public static func stereoHFPSupported(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0 else { return false }
        return getUInt32(deviceID, selector: BTAudioProperty.stereoHFPSupported) == 1
    }

    public static func stereoHFPAllowed(_ deviceID: AudioDeviceID) -> Bool? {
        guard deviceID != 0 else { return nil }
        return getUInt32(deviceID, selector: BTAudioProperty.stereoHFPAllowed).map { $0 == 1 }
    }

    public static func isFormatSettable(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0 else { return false }
        var address = AudioObjectPropertyAddress(
            mSelector: BTAudioProperty.format,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr && settable.boolValue
    }

    public static func currentAudioProfile(_ deviceID: AudioDeviceID) -> UInt32? {
        guard deviceID != 0 else { return nil }
        return getUInt32(deviceID, selector: BTAudioProperty.currentAudioProfile)
    }

    @discardableResult
    public static func setBluetoothFormat(_ deviceID: AudioDeviceID, format: UInt32) -> OSStatus {
        guard deviceID != 0 else { return kAudioHardwareBadDeviceError }
        var address = AudioObjectPropertyAddress(
            mSelector: BTAudioProperty.format,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let dict: CFDictionary = [
            BTAudioProperty.formatDictKey: NSNumber(value: format)
        ] as NSDictionary
        var rawRef = Unmanaged.passUnretained(dict)
        return withExtendedLifetime(dict) {
            withUnsafePointer(to: &rawRef) { ptr in
                AudioObjectSetPropertyData(
                    deviceID,
                    &address,
                    0,
                    nil,
                    UInt32(MemoryLayout<Unmanaged<CFDictionary>>.size),
                    ptr
                )
            }
        }
    }

    public static func discoverBluetoothHeadsets() -> [BluetoothHeadsetSnapshot] {
        let devices = allDevices()
        let defaultOut = defaultOutputDeviceID()

        var byUID: [String: AudioDeviceID] = [:]
        for dev in devices {
            if let uid = deviceUID(dev) { byUID[uid] = dev }
        }

        var results: [BluetoothHeadsetSnapshot] = []
        for dev in devices {
            guard isAlive(dev),
                  isBluetoothTransport(transportType(dev)),
                  streamCount(dev, scope: kAudioDevicePropertyScopeOutput) > 0,
                  let uid = deviceUID(dev) else { continue }

            let inputID = findPairedInputDevice(outputDeviceID: dev, outputUID: uid, byUID: byUID)
            results.append(BluetoothHeadsetSnapshot(
                outputDeviceID: dev,
                inputDeviceID: inputID,
                name: deviceName(dev) ?? "Bluetooth Audio",
                outputUID: uid,
                stereoHFPSupported: stereoHFPSupported(dev),
                stereoHFPAllowed: stereoHFPAllowed(dev),
                formatSettable: isFormatSettable(dev),
                currentProfileRaw: currentAudioProfile(dev),
                nominalSampleRate: nominalSampleRate(dev),
                isOutputRunning: isRunningSomewhere(dev),
                isInputRunning: inputID.map { isRunningSomewhere($0) } ?? false,
                isDefaultOutput: dev == defaultOut
            ))
        }

        return results.sorted { lhs, rhs in
            if lhs.isDefaultOutput != rhs.isDefaultOutput { return lhs.isDefaultOutput }
            if lhs.canUseStereoHFP != rhs.canUseStereoHFP { return lhs.canUseStereoHFP }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private static func findPairedInputDevice(
        outputDeviceID: AudioDeviceID,
        outputUID: String,
        byUID: [String: AudioDeviceID]
    ) -> AudioDeviceID? {
        for related in relatedDevices(outputDeviceID) where related != outputDeviceID && related != 0 {
            if isBluetoothTransport(transportType(related)),
               streamCount(related, scope: kAudioDevicePropertyScopeInput) > 0 {
                return related
            }
        }
        if outputUID.hasSuffix(":output") {
            let inputUID = String(outputUID.dropLast(":output".count)) + ":input"
            if let candidate = byUID[inputUID],
               streamCount(candidate, scope: kAudioDevicePropertyScopeInput) > 0 {
                return candidate
            }
        }
        if streamCount(outputDeviceID, scope: kAudioDevicePropertyScopeInput) > 0 {
            return outputDeviceID
        }
        return nil
    }

    // MARK: Volume & Balance

    static func getOutputVolume(_ deviceID: AudioDeviceID) -> Float? {
        guard deviceID != 0 else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &addr) {
            var vol: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &vol) == noErr {
                return vol
            }
        }
        if let main = getChannelVolume(deviceID, element: kAudioObjectPropertyElementMain) {
            return main
        }
        if let l = getChannelVolume(deviceID, element: 1), let r = getChannelVolume(deviceID, element: 2) {
            return (l + r) * 0.5
        }
        return nil
    }

    static func getChannelVolume(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Float? {
        guard deviceID != 0 else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return nil }
        var vol: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &vol) == noErr ? vol : nil
    }

    static func hasSettableVolume(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool {
        guard deviceID != 0 else { return false }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr && settable.boolValue
    }

    @discardableResult
    static func setChannelVolume(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement, volume: Float) -> OSStatus {
        guard deviceID != 0 else { return kAudioHardwareBadDeviceError }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )
        var v: Float32 = min(max(volume, 0.0), 1.0)
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
    }

    @discardableResult
    static func setCenteredOutputVolume(_ deviceID: AudioDeviceID, volume: Float, expectedProfile: UInt32?) -> Bool {
        guard deviceID != 0 else { return false }
        let clamped = min(max(volume, 0.0), 1.0)
        func profileOK() -> Bool {
            guard let expected = expectedProfile else { return true }
            return currentAudioProfile(deviceID) == expected
        }

        if hasSettableVolume(deviceID, element: kAudioObjectPropertyElementMain) {
            guard profileOK() else { return false }
            return setChannelVolume(deviceID, element: kAudioObjectPropertyElementMain, volume: clamped) == noErr
        }
        if hasSettableVolume(deviceID, element: 1) && hasSettableVolume(deviceID, element: 2) {
            guard let priorLeft = getChannelVolume(deviceID, element: 1) else { return false }
            guard profileOK() else { return false }
            guard setChannelVolume(deviceID, element: 1, volume: clamped) == noErr else { return false }
            let rightOK = profileOK() && setChannelVolume(deviceID, element: 2, volume: clamped) == noErr
            if !rightOK && profileOK() {
                _ = setChannelVolume(deviceID, element: 1, volume: priorLeft)
                return false
            }
            return rightOK
        }
        guard profileOK() else { return false }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var v: Float32 = clamped
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v) == noErr
    }

    static func rebalanceIfDrifted(_ deviceID: AudioDeviceID, expectedProfile: UInt32?, preferredVolume: Float?) {
        guard deviceID != 0, isAlive(deviceID) else { return }
        if let expected = expectedProfile, currentAudioProfile(deviceID) != expected { return }
        guard let l = getChannelVolume(deviceID, element: 1),
              let r = getChannelVolume(deviceID, element: 2),
              abs(l - r) > 0.005 else { return }
        let target = min(max(preferredVolume ?? max(l, r), 0.0), 1.0)
        _ = setCenteredOutputVolume(deviceID, volume: target, expectedProfile: expectedProfile)
    }

    private static func getUInt32(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> UInt32? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func getCFString(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &cfStr) == noErr,
              let retained = cfStr?.takeRetainedValue() else { return nil }
        return retained as String
    }
}

// MARK: - Zero-Stream AirPods Instant Mic Keeper (No Orange Mic Dot)

/// Holds a silent zero-stream CoreAudio `IOProc` on an AirPods input device while 48 kHz High Stereo
/// is engaged so dictation starts in under 100 ms with zero recording and no macOS orange mic dot.
final class AirPodsInputKeeper: @unchecked Sendable {
    private let lock = NSLock()
    private let listenerQueue = DispatchQueue(label: "com.parker.cadence.airpods-keeper", qos: .utility)
    private var heldDeviceID: AudioDeviceID = 0
    private var ioProcID: AudioDeviceIOProcID?
    private var aliveListener: CadenceCoreAudioListenerToken?
    private var holdGen: UInt64 = 0

    var onDeviceDied: (@Sendable (AudioDeviceID) -> Void)?

    var isHolding: Bool {
        lock.withLock { ioProcID != nil && heldDeviceID != 0 }
    }

    var heldInputDeviceID: AudioDeviceID {
        lock.withLock { heldDeviceID }
    }

    @discardableResult
    func startHolding(inputDeviceID: AudioDeviceID) -> Bool {
        if lock.withLock({ heldDeviceID == inputDeviceID && ioProcID != nil }) {
            return true
        }
        stopHolding()
        guard inputDeviceID != 0 else { return false }

        var procID: AudioDeviceIOProcID?
        let createStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, inputDeviceID, nil) { _, _, _, _, _ in
            // Intentional no-op: all streams are disabled via kAudioDevicePropertyIOProcStreamUsage.
        }
        guard createStatus == noErr, let validProc = procID else { return false }

        guard disableAllStreams(deviceID: inputDeviceID, procID: validProc, scope: kAudioDevicePropertyScopeInput),
              disableAllStreams(deviceID: inputDeviceID, procID: validProc, scope: kAudioDevicePropertyScopeOutput) else {
            _ = AudioDeviceDestroyIOProcID(inputDeviceID, validProc)
            return false
        }

        guard AudioDeviceStart(inputDeviceID, validProc) == noErr else {
            _ = AudioDeviceDestroyIOProcID(inputDeviceID, validProc)
            return false
        }

        let gen: UInt64 = lock.withLock {
            holdGen &+= 1
            heldDeviceID = inputDeviceID
            ioProcID = validProc
            return holdGen
        }

        let aliveAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let token = CadenceCoreAudioListenerToken.register(
            objectID: inputDeviceID,
            address: aliveAddr,
            queue: listenerQueue
        ) { [weak self] in
            guard let self else { return }
            let stillSame = self.lock.withLock { self.heldDeviceID == inputDeviceID && self.holdGen == gen && self.ioProcID != nil }
            guard stillSame, !CadenceCoreAudio.isAlive(inputDeviceID) else { return }
            self.stopHolding()
            self.onDeviceDied?(inputDeviceID)
        }

        let stillActive = lock.withLock { () -> Bool in
            guard holdGen == gen, heldDeviceID == inputDeviceID else { return false }
            aliveListener = token
            return true
        }
        if !stillActive { token?.invalidate() }
        return true
    }

    func stopHolding() {
        let (deviceID, procID, token): (AudioDeviceID, AudioDeviceIOProcID?, CadenceCoreAudioListenerToken?) = lock.withLock {
            let d = heldDeviceID
            let p = ioProcID
            let t = aliveListener
            holdGen &+= 1
            heldDeviceID = 0
            ioProcID = nil
            aliveListener = nil
            return (d, p, t)
        }
        token?.invalidate()
        if let procID, deviceID != 0 {
            _ = AudioDeviceStop(deviceID, procID)
            _ = AudioDeviceDestroyIOProcID(deviceID, procID)
        }
    }

    deinit { stopHolding() }

    private func disableAllStreams(
        deviceID: AudioDeviceID,
        procID: AudioDeviceIOProcID,
        scope: AudioObjectPropertyScope
    ) -> Bool {
        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamsSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &streamsAddr, 0, nil, &streamsSize) == noErr else {
            return true
        }
        let streamCount = Int(streamsSize) / MemoryLayout<AudioStreamID>.size
        guard streamCount > 0 else { return true }

        let headerSize = MemoryLayout<UnsafeMutableRawPointer>.size + MemoryLayout<UInt32>.size
        let totalSize = headerSize + streamCount * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: totalSize, alignment: MemoryLayout<UnsafeMutableRawPointer>.alignment)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: totalSize)
        raw.storeBytes(of: procID, toByteOffset: 0, as: AudioDeviceIOProcID.self)
        raw.storeBytes(of: UInt32(streamCount), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)

        var usageAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIOProcStreamUsage,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        return AudioObjectSetPropertyData(deviceID, &usageAddr, 0, nil, UInt32(totalSize), raw) == noErr
    }
}

// MARK: - Unified Seamless AirPods + MacBook Mic Router

/// Event-driven audio router that combines:
/// 1. Built-in 48 kHz High Stereo HFP + volume/balance protection + zero-stream Instant Mic for supported AirPods
/// 2. Seamless automatic switching between AirPods and the MacBook Pro Built-in Microphone
/// 3. Zero idle CPU wakeups when AirPods are disconnected, plus automatic 10-minute idle & sleep release.
public final class AirPodsAudioRouter: @unchecked Sendable {
    public var onStatusChanged: (@Sendable (AudioRoutingSnapshot) -> Void)?

    private let hardwareQueue = DispatchQueue(label: "com.parker.cadence.airpods-hw", qos: .userInitiated)
    private let discoveryQueue = DispatchQueue(label: "com.parker.cadence.airpods-discovery", qos: .utility)
    private let stateLock = NSLock()
    private let keeper = AirPodsInputKeeper()

    // Configuration
    private var routingMode: MicrophoneRoutingMode = .automatic
    private var highStereoEnabled: Bool = true
    private var instantMicEnabled: Bool = true

    // Live hardware bookkeeping (protected by stateLock where read cross-thread; transitions serialized on hardwareQueue)
    private var snapshot: AudioRoutingSnapshot = .initial
    private var activeHeadset: BluetoothHeadsetSnapshot?
    private var engagedOutputID: AudioDeviceID = 0
    private var engagedInputID: AudioDeviceID = 0
    private var savedA2DPVolume: Float?
    private var busyEngageFailedUIDs: Set<String> = []
    private var isPausedForIdle: Bool = false
    private var isCaptureActive: Bool = false
    private var transitionGen: UInt64 = 0
    private var connectRetryHeadsetUID: String = ""
    private var connectRetryCount: Int = 0

    // Listeners & one-shot timers (zero periodic polling!)
    private var systemListeners: [CadenceCoreAudioListenerToken] = []
    private var deviceListeners: [CadenceCoreAudioListenerToken] = []
    private var listenedHeadsetID: AudioDeviceID = 0
    private var idlePauseWorkItem: DispatchWorkItem?
    private var connectRetryWorkItem: DispatchWorkItem?
    private var qualityCheckWorkItems: [DispatchWorkItem] = []
    private var started = false

    private static let idleReleaseSeconds: TimeInterval = 600 // 10 minutes idle -> return AirPods to Normal Audio
    private static let connectRetryDelays: [TimeInterval] = [0.35, 0.85, 1.6, 3.0]

    public enum CaptureRoutingDecision: Sendable, Equatable {
        case useBluetoothImmediate
        case tryFastUpgradeThenFallback
        case useNonBluetoothFallback
    }

    /// Pure routing decision helper for `.automatic` / `.builtInOnly` / `.preferBluetooth`
    /// guaranteeing AirPods are NEVER forced from 48 kHz A2DP into muffled 24 kHz / 16 kHz call mode.
    public static func decideCaptureRouting(
        mode: MicrophoneRoutingMode,
        highStereoEnabled: Bool,
        standaloneAirband: Bool,
        headsetPresent: Bool,
        headsetIsDefaultOutput: Bool,
        headsetCanUseStereoHFP: Bool,
        liveProfileIsSCO: Bool,
        liveSampleRateHz: Double,
        liveOutputBusy: Bool
    ) -> CaptureRoutingDecision {
        let liveHighStereo = liveProfileIsSCO && liveSampleRateHz >= 44_100.0
        switch mode {
        case .builtInOnly:
            return .useNonBluetoothFallback
        case .preferBluetooth:
            guard headsetPresent else { return .useNonBluetoothFallback }
            if liveHighStereo { return .useBluetoothImmediate }
            if highStereoEnabled && headsetCanUseStereoHFP && !standaloneAirband && !liveOutputBusy {
                return .tryFastUpgradeThenFallback
            }
            return .useBluetoothImmediate
        case .automatic:
            guard headsetPresent, headsetIsDefaultOutput else {
                return .useNonBluetoothFallback
            }
            // Fast path: AirPods are ALREADY confirmed in 48 kHz High Stereo -> instant AirPods mic!
            if liveHighStereo {
                return .useBluetoothImmediate
            }
            // AirPods are currently in A2DP (e.g., woke from 10-min idle pause or media just auto-paused):
            // only attempt fast ~63 ms upgrade to 48 kHz High Stereo when output is idle; never slam busy A2DP into 24 kHz!
            if highStereoEnabled && headsetCanUseStereoHFP && !standaloneAirband && !liveOutputBusy {
                return .tryFastUpgradeThenFallback
            }
            // Fallback seamlessly to MacBook / wired mic so AirPods stay in crisp 48 kHz A2DP!
            return .useNonBluetoothFallback
        }
    }

    public init() {
        keeper.onDeviceDied = { [weak self] _ in
            self?.scheduleRefresh()
        }
    }

    public func currentSnapshot() -> AudioRoutingSnapshot {
        stateLock.withLock { snapshot }
    }

    public func start() {
        let shouldStart = stateLock.withLock { () -> Bool in
            if started { return false }
            started = true
            return true
        }
        guard shouldStart else { return }
        installSystemListeners()
        scheduleRefresh()
    }

    public func updateConfiguration(
        routingMode: MicrophoneRoutingMode,
        enableHighStereo: Bool,
        instantMic: Bool
    ) {
        let changed = stateLock.withLock { () -> Bool in
            let diff = self.routingMode != routingMode
                || self.highStereoEnabled != enableHighStereo
                || self.instantMicEnabled != instantMic
            self.routingMode = routingMode
            self.highStereoEnabled = enableHighStereo
            self.instantMicEnabled = instantMic
            if diff {
                self.isPausedForIdle = false
                self.connectRetryCount = 0
                self.connectRetryHeadsetUID = ""
            }
            return diff
        }
        if changed {
            scheduleRefresh()
        }
    }

    /// Prepares audio routing right before `AVAudioEngine` starts capturing and returns the exact
    /// CoreAudio input `AudioDeviceID` to pin to.
    /// Guarantees best-of-both-worlds behavior:
    /// - Instant (<50 ms) AirPods capture whenever AirPods are in verified 48 kHz High Stereo.
    /// - Fast bounded (~63 ms) upgrade from A2DP to 48 kHz High Stereo when output is idle (e.g., after auto-pause or idle release).
    /// - Seamless fallback to MacBook / wired mic whenever AirPods cannot guarantee 48 kHz (never drops Spotify to 24 kHz call mode!).
    public func prepareForCapture() -> (deviceID: AudioDeviceID?, name: String) {
        cancelIdlePauseTimer()
        cancelConnectRetry()
        cancelQualityChecks()
        let (mode, hsEnabled, instantMic, headset, standaloneAirband) = stateLock.withLock {
            () -> (MicrophoneRoutingMode, Bool, Bool, BluetoothHeadsetSnapshot?, Bool) in
            isCaptureActive = true
            isPausedForIdle = false
            return (routingMode, highStereoEnabled, instantMicEnabled, activeHeadset, Self.isStandaloneAirbandActive())
        }

        let liveHeadset: BluetoothHeadsetSnapshot? = {
            if let cached = headset, CadenceCoreAudio.isAlive(cached.outputDeviceID) {
                return cached
            }
            let fresh = CadenceCoreAudio.discoverBluetoothHeadsets()
            return fresh.first(where: { $0.isDefaultOutput }) ?? fresh.first
        }()

        let nonBluetoothFallback: () -> (AudioDeviceID?, String) = {
            if mode == .builtInOnly {
                if let b = CadenceCoreAudio.findBuiltInInputDevice() {
                    return (b.id, b.name)
                }
            }
            let pref = CadenceCoreAudio.preferredNonBluetoothInputDevice()
            return (pref.id, pref.name)
        }

        guard let hs = liveHeadset,
              let inID = hs.inputDeviceID,
              CadenceCoreAudio.isAlive(inID) else {
            return nonBluetoothFallback()
        }

        let liveProfile = CadenceCoreAudio.currentAudioProfile(hs.outputDeviceID)
        let liveRate = CadenceCoreAudio.nominalSampleRate(hs.outputDeviceID)
        let liveOutputBusy = CadenceCoreAudio.isRunningSomewhere(hs.outputDeviceID)
        let liveIsDefaultOut = (hs.outputDeviceID == CadenceCoreAudio.defaultOutputDeviceID())

        let decision = Self.decideCaptureRouting(
            mode: mode,
            highStereoEnabled: hsEnabled,
            standaloneAirband: standaloneAirband,
            headsetPresent: true,
            headsetIsDefaultOutput: liveIsDefaultOut,
            headsetCanUseStereoHFP: hs.canUseStereoHFP,
            liveProfileIsSCO: liveProfile == BTAudioProperty.profileSCO,
            liveSampleRateHz: liveRate,
            liveOutputBusy: liveOutputBusy
        )

        switch decision {
        case .useBluetoothImmediate:
            return (inID, hs.name)

        case .tryFastUpgradeThenFallback:
            let upgradedTo48k = hardwareQueue.sync {
                self.tryFastEngage48kHzForCaptureOnHardwareQueue(headset: hs, instantMic: instantMic, timeout: 0.35)
            }
            if upgradedTo48k {
                return (inID, hs.name)
            }
            if mode == .preferBluetooth {
                return (inID, hs.name)
            }
            DiagnosticLogger.shared.info("audio", "capture.fallback.non_bt", fields: [
                "reason": "upgrade_48khz_unavailable",
                "headset": hs.name
            ])
            return nonBluetoothFallback()

        case .useNonBluetoothFallback:
            return nonBluetoothFallback()
        }
    }

    /// Called right after `AVAudioEngine` has completely stopped and released input.
    /// Resumes idle battery-saver timer and runs a quick post-capture 48 kHz quality guard so
    /// AirPods never remain stuck in 24 kHz Low Stereo after recording finishes.
    public func endCaptureSession() {
        let engagedOut = stateLock.withLock { () -> AudioDeviceID in
            isCaptureActive = false
            return engagedOutputID
        }
        if engagedOut != 0 {
            scheduleIdlePauseTimer()
            schedulePostEngageQualityChecks(outputID: engagedOut, outputUID: stateLock.withLock { activeHeadset?.outputUID ?? "" })
        } else {
            scheduleRefresh()
        }
    }

    /// Read-only resolution of the active input device (used for UI display / callers that only inspect state).
    public func resolveCaptureInputDevice() -> (deviceID: AudioDeviceID?, name: String) {
        let (mode, hsEnabled, headset, standaloneAirband) = stateLock.withLock {
            (routingMode, highStereoEnabled, activeHeadset, Self.isStandaloneAirbandActive())
        }
        return resolveCaptureInputDeviceWithoutWaking(
            mode: mode,
            hsEnabled: hsEnabled,
            headset: headset,
            standaloneAirband: standaloneAirband
        )
    }

    /// Resets the 10-minute AirPods idle timer whenever a real dictation happens so AirPods stay instant while active.
    public func noteDictationActivity() {
        let shouldReschedule = stateLock.withLock { () -> Bool in
            guard engagedOutputID != 0 else { return false }
            isPausedForIdle = false
            return true
        }
        if shouldReschedule {
            scheduleIdlePauseTimer()
        }
    }

    /// Immediately releases High Stereo & Instant Mic before Mac sleep (so AirPods return to Normal Audio cleanly).
    public func handleSystemWillSleep() {
        cancelTimers()
        stateLock.withLock { isCaptureActive = false }
        hardwareQueue.async { [weak self] in
            self?.releaseEngagedOnHardwareQueue(reason: "system-sleep", waitForA2DP: false)
        }
    }

    public func handleSystemDidWake() {
        stateLock.withLock {
            isPausedForIdle = false
            connectRetryCount = 0
            connectRetryHeadsetUID = ""
        }
        scheduleRefresh()
    }

    /// Synchronous shutdown on app exit so AirPods never remain pinned in SCO after quitting Cadence.
    public func shutdownSynchronously() {
        cancelTimers()
        let (sys, dev) = stateLock.withLock { () -> ([CadenceCoreAudioListenerToken], [CadenceCoreAudioListenerToken]) in
            started = false
            isCaptureActive = false
            let s = systemListeners
            let d = deviceListeners
            systemListeners.removeAll()
            deviceListeners.removeAll()
            listenedHeadsetID = 0
            return (s, d)
        }
        sys.forEach { $0.invalidate() }
        dev.forEach { $0.invalidate() }

        hardwareQueue.sync {
            releaseEngagedOnHardwareQueue(reason: "app-quit", waitForA2DP: false)
        }
    }

    // MARK: - Event-Driven Listeners (0% Idle CPU)

    private func installSystemListeners() {
        let selectors: [AudioObjectPropertySelector] = [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyDefaultInputDevice
        ]
        var tokens: [CadenceCoreAudioListenerToken] = []
        for sel in selectors {
            let addr = AudioObjectPropertyAddress(
                mSelector: sel,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if let tok = CadenceCoreAudioListenerToken.register(
                objectID: AudioObjectID(kAudioObjectSystemObject),
                address: addr,
                queue: discoveryQueue,
                block: { [weak self] in
                    self?.scheduleRefresh()
                }
            ) {
                tokens.append(tok)
            }
        }
        stateLock.withLock { systemListeners = tokens }
    }

    private func syncDeviceListeners(for headsetID: AudioDeviceID) {
        let previousTokens: [CadenceCoreAudioListenerToken]? = stateLock.withLock {
            guard listenedHeadsetID != headsetID else { return nil }
            let old = deviceListeners
            deviceListeners = []
            listenedHeadsetID = headsetID
            return old
        }
        guard let old = previousTokens else { return }
        old.forEach { $0.invalidate() }
        guard headsetID != 0 else { return }

        let selectors: [AudioObjectPropertySelector] = [
            BTAudioProperty.currentAudioProfile,
            BTAudioProperty.stereoHFPAllowed,
            kAudioDevicePropertyNominalSampleRate,
            kAudioDevicePropertyDeviceIsRunningSomewhere
        ]
        var newTokens: [CadenceCoreAudioListenerToken] = []
        for sel in selectors {
            let addr = AudioObjectPropertyAddress(
                mSelector: sel,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if let tok = CadenceCoreAudioListenerToken.register(
                objectID: headsetID,
                address: addr,
                queue: discoveryQueue,
                block: { [weak self] in
                    self?.scheduleRefresh()
                }
            ) {
                newTokens.append(tok)
            }
        }
        let keep = stateLock.withLock { () -> Bool in
            guard started, listenedHeadsetID == headsetID else { return false }
            deviceListeners = newTokens
            return true
        }
        if !keep { newTokens.forEach { $0.invalidate() } }
    }

    private func scheduleRefresh() {
        discoveryQueue.async { [weak self] in
            self?.refreshOnDiscoveryQueue()
        }
    }

    private func refreshOnDiscoveryQueue() {
        guard stateLock.withLock({ started }) else { return }
        let headsets = CadenceCoreAudio.discoverBluetoothHeadsets()
        let primary = headsets.first(where: { $0.isDefaultOutput }) ?? headsets.first
        let standaloneAirband = Self.isStandaloneAirbandActive()

        stateLock.withLock {
            let prevUID = activeHeadset?.outputUID
            activeHeadset = primary
            if primary?.outputUID != prevUID {
                connectRetryCount = 0
                connectRetryHeadsetUID = primary?.outputUID ?? ""
            }
        }
        syncDeviceListeners(for: primary?.outputDeviceID ?? 0)

        let (mode, hsEnabled, instantMic, pausedForIdle, curEngagedOut, capturing) = stateLock.withLock {
            (routingMode, highStereoEnabled, instantMicEnabled, isPausedForIdle, engagedOutputID, isCaptureActive)
        }

        // Never disturb Bluetooth audio profile mid-recording; `endCaptureSession()` reconciles immediately after!
        if capturing {
            publishSnapshot()
            return
        }

        let shouldEngageAirPods: Bool = {
            guard let hs = primary else { return false }
            guard !standaloneAirband else { return false }
            guard hsEnabled, mode != .builtInOnly else { return false }
            guard hs.isDefaultOutput || mode == .preferBluetooth else { return false }
            guard hs.canUseStereoHFP else { return false }
            guard !pausedForIdle else { return false }
            return true
        }()

        if shouldEngageAirPods, let hs = primary {
            let gen = stateLock.withLock { () -> UInt64 in
                transitionGen &+= 1
                return transitionGen
            }
            hardwareQueue.async { [weak self] in
                self?.engageOnHardwareQueue(headset: hs, instantMic: instantMic, generation: gen)
            }
        } else if curEngagedOut != 0 {
            // Headset disconnected, output switched away, High Stereo disabled, HID blocked, or standalone Airband launched
            cancelIdlePauseTimer()
            cancelConnectRetry()
            cancelQualityChecks()
            let stillSameHeadset = (primary?.outputDeviceID == curEngagedOut)
            hardwareQueue.async { [weak self] in
                if stillSameHeadset {
                    self?.releaseEngagedOnHardwareQueue(reason: "routing-changed", waitForA2DP: true)
                } else {
                    self?.forgetDisconnectedOnHardwareQueue(outputID: curEngagedOut)
                }
                self?.publishSnapshot()
            }
        }

        publishSnapshot()
    }

    // MARK: - Serialized Hardware Transitions (`hardwareQueue`)

    /// Fast bounded (~63 ms typical, 350 ms max) synchronous upgrade to 48 kHz High Stereo right before capture.
    /// Returns `true` ONLY when `'tsco'` AND `nominalSampleRate >= 44100 Hz` are verified; otherwise releases
    /// back to 48 kHz A2DP so capture cleanly falls back to MacBook mic without ever muffling AirPods.
    private func tryFastEngage48kHzForCaptureOnHardwareQueue(
        headset: BluetoothHeadsetSnapshot,
        instantMic: Bool,
        timeout: TimeInterval
    ) -> Bool {
        let outID = headset.outputDeviceID
        let inID = headset.inputDeviceID ?? 0
        guard CadenceCoreAudio.isAlive(outID) else { return false }

        let currentProfile = CadenceCoreAudio.currentAudioProfile(outID)
        let currentRate = CadenceCoreAudio.nominalSampleRate(outID)
        if currentProfile == BTAudioProperty.profileSCO && currentRate >= 44_100.0 {
            stateLock.withLock {
                engagedOutputID = outID
                engagedInputID = inID
            }
            if instantMic && inID != 0 {
                _ = keeper.startHolding(inputDeviceID: inID)
            }
            return true
        }

        // Snapshot A2DP volume before switching so bluetoothd never blasts cached HFP volume
        if currentProfile == BTAudioProperty.profileA2DP,
           let vol = CadenceCoreAudio.getOutputVolume(outID), vol >= 0.02 {
            stateLock.withLock { savedA2DPVolume = vol }
        }

        let status = CadenceCoreAudio.setBluetoothFormat(outID, format: BTAudioProperty.formatStereoHFP)
        guard status == noErr else {
            DiagnosticLogger.shared.info("audio", "airpods.capture_upgrade.failed", fields: ["status": "\(status)"])
            return false
        }
        stateLock.withLock {
            engagedOutputID = outID
            engagedInputID = inID
        }

        let reachedSCO = poll(interval: 0.015, timeout: timeout) {
            CadenceCoreAudio.currentAudioProfile(outID) == BTAudioProperty.profileSCO
        }
        guard reachedSCO else {
            releaseEngagedOnHardwareQueue(reason: "capture-upgrade-timeout", waitForA2DP: false)
            return false
        }

        if let targetVol = stateLock.withLock({ savedA2DPVolume }) {
            _ = CadenceCoreAudio.setCenteredOutputVolume(outID, volume: targetVol, expectedProfile: BTAudioProperty.profileSCO)
        }
        Thread.sleep(forTimeInterval: 0.04)

        let newRate = CadenceCoreAudio.nominalSampleRate(outID)
        guard newRate >= 44_100.0 else {
            DiagnosticLogger.shared.info("audio", "airpods.capture_upgrade.rejected_low_rate", fields: ["rate": "\(Int(newRate))"])
            releaseEngagedOnHardwareQueue(reason: "capture-upgrade-24khz", waitForA2DP: true)
            return false
        }

        if instantMic && inID != 0 {
            _ = keeper.startHolding(inputDeviceID: inID)
        }
        DiagnosticLogger.shared.info("audio", "airpods.capture_upgrade.ready", fields: [
            "headset": headset.name,
            "rate": "\(Int(newRate))"
        ])
        publishSnapshot()
        return true
    }

    private func engageOnHardwareQueue(headset: BluetoothHeadsetSnapshot, instantMic: Bool, generation: UInt64) {
        let isCurrent = { self.stateLock.withLock { self.transitionGen == generation && !self.isCaptureActive } }
        guard isCurrent() else { return }
        let outID = headset.outputDeviceID
        let inID = headset.inputDeviceID ?? 0
        guard CadenceCoreAudio.isAlive(outID) else { return }

        // Release any previously engaged *different* headset first
        let prevOut = stateLock.withLock { engagedOutputID }
        if prevOut != 0 && prevOut != outID {
            releaseEngagedOnHardwareQueue(reason: "switched-headset", waitForA2DP: true)
        }

        let profile = CadenceCoreAudio.currentAudioProfile(outID)
        let rate = CadenceCoreAudio.nominalSampleRate(outID)

        // Already engaged in SCO? Verify 48 kHz High Stereo or IMMEDIATELY release out of 24 kHz muffled call mode!
        if stateLock.withLock({ engagedOutputID == outID }) && profile == BTAudioProperty.profileSCO {
            if rate >= 44_100.0 {
                if instantMic && inID != 0 {
                    _ = keeper.startHolding(inputDeviceID: inID)
                } else if !instantMic {
                    keeper.stopHolding()
                }
                stateLock.withLock {
                    engagedInputID = inID
                    connectRetryCount = 0
                }
                scheduleIdlePauseTimer()
                publishSnapshot()
                return
            } else if rate > 0 && rate < 44_100.0 {
                // ZERO TOLERANCE FOR 24 kHz / 16 kHz MUFFLED AUDIO WHILE IDLE (even while Spotify is playing!).
                let outputBusy = CadenceCoreAudio.isRunningSomewhere(outID)
                DiagnosticLogger.shared.info("audio", "airpods.24khz.guard", fields: [
                    "headset": headset.name,
                    "rate": "\(Int(rate))",
                    "outputBusy": "\(outputBusy)"
                ])
                if outputBusy {
                    stateLock.withLock { _ = busyEngageFailedUIDs.insert(headset.outputUID) }
                }
                releaseEngagedOnHardwareQueue(reason: "guard-24khz", waitForA2DP: true)
                if outputBusy {
                    // Event-driven: `kAudioDevicePropertyDeviceIsRunningSomewhere` fires as soon as audio pauses!
                    publishSnapshot(overrideState: .waitingForAudioPause)
                } else {
                    scheduleConnectRetry(for: headset.outputUID)
                    publishSnapshot()
                }
                return
            } else {
                publishSnapshot()
                return
            }
        }

        // If already in 48 kHz SCO (e.g. brief reconnect), adopt cleanly
        if profile == BTAudioProperty.profileSCO && rate >= 44_100.0 {
            stateLock.withLock {
                engagedOutputID = outID
                engagedInputID = inID
                connectRetryCount = 0
            }
            if instantMic && inID != 0 {
                _ = keeper.startHolding(inputDeviceID: inID)
            }
            schedulePostEngageQualityChecks(outputID: outID, outputUID: headset.outputUID)
            scheduleIdlePauseTimer()
            publishSnapshot()
            return
        }

        // If in another app's active mic SCO session (e.g., Zoom / FaceTime), don't fight it
        if profile == BTAudioProperty.profileSCO && inID != 0 && CadenceCoreAudio.isRunningSomewhere(inID) {
            publishSnapshot()
            return
        }

        // Avoid 24 kHz Low Stereo if this headset requires idle output for 48 kHz upgrade.
        // Purely event-driven: `kAudioDevicePropertyDeviceIsRunningSomewhere` notifies us when playback pauses (0 polling!).
        let outputBusy = CadenceCoreAudio.isRunningSomewhere(outID)
        let previouslyFailedBusy = stateLock.withLock { busyEngageFailedUIDs.contains(headset.outputUID) }
        if outputBusy && previouslyFailedBusy {
            publishSnapshot(overrideState: .waitingForAudioPause)
            return
        }

        // Snapshot A2DP volume before switching so bluetoothd never blasts cached HFP volume
        if profile == BTAudioProperty.profileA2DP, let vol = CadenceCoreAudio.getOutputVolume(outID), vol >= 0.02 {
            stateLock.withLock { savedA2DPVolume = vol }
        }

        publishSnapshot(overrideState: .switching)
        let status = CadenceCoreAudio.setBluetoothFormat(outID, format: BTAudioProperty.formatStereoHFP)
        guard status == noErr else {
            DiagnosticLogger.shared.info("audio", "airpods.btfo.retry_scheduled", fields: [
                "headset": headset.name,
                "status": "\(status)"
            ])
            scheduleConnectRetry(for: headset.outputUID)
            publishSnapshot()
            return
        }
        stateLock.withLock {
            engagedOutputID = outID
            engagedInputID = inID
        }

        // Wait up to 1.5s for BTAudioHALPlugin to report 'tsco'
        let reachedSCO = poll(interval: 0.025, timeout: 1.5) {
            !isCurrent() || CadenceCoreAudio.currentAudioProfile(outID) == BTAudioProperty.profileSCO
        }
        guard isCurrent() else { return }

        if reachedSCO {
            // Restore centered A2DP volume over bluetoothd's cached HFP level
            if let targetVol = stateLock.withLock({ savedA2DPVolume }) {
                _ = CadenceCoreAudio.setCenteredOutputVolume(outID, volume: targetVol, expectedProfile: BTAudioProperty.profileSCO)
                for delay in [0.25, 0.60, 0.95] {
                    hardwareQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self, self.stateLock.withLock({ self.engagedOutputID == outID }) else { return }
                        CadenceCoreAudio.rebalanceIfDrifted(outID, expectedProfile: BTAudioProperty.profileSCO, preferredVolume: targetVol)
                    }
                }
            }

            Thread.sleep(forTimeInterval: 0.10)
            guard isCurrent() else { return }

            // Check if engage landed in 24 kHz Low Stereo -> release IMMEDIATELY to crisp 48 kHz A2DP!
            let newRate = CadenceCoreAudio.nominalSampleRate(outID)
            if newRate > 0 && newRate < 44_100.0 {
                DiagnosticLogger.shared.info("audio", "airpods.engage.rejected_24khz", fields: [
                    "headset": headset.name,
                    "rate": "\(Int(newRate))",
                    "outputBusy": "\(outputBusy)"
                ])
                if outputBusy {
                    stateLock.withLock { _ = busyEngageFailedUIDs.insert(headset.outputUID) }
                }
                releaseEngagedOnHardwareQueue(reason: "avoid-24khz", waitForA2DP: true)
                if outputBusy {
                    publishSnapshot(overrideState: .waitingForAudioPause)
                } else {
                    scheduleConnectRetry(for: headset.outputUID)
                    publishSnapshot()
                }
                return
            }

            // ONLY start zero-stream Instant Mic AFTER confirming true 48 kHz High Stereo!
            if instantMic && inID != 0 {
                _ = keeper.startHolding(inputDeviceID: inID)
            }
            stateLock.withLock { connectRetryCount = 0 }
            schedulePostEngageQualityChecks(outputID: outID, outputUID: headset.outputUID)
            scheduleIdlePauseTimer()
        } else {
            // BTAudioHALPlugin didn't transition in time (e.g. still settling right after connect) -> clean up & retry bounded
            releaseEngagedOnHardwareQueue(reason: "sco-timeout", waitForA2DP: false)
            scheduleConnectRetry(for: headset.outputUID)
        }

        publishSnapshot()
    }

    private func verifyEngagedQualityOnHardwareQueue(outputID: AudioDeviceID, outputUID: String) {
        let shouldCheck = stateLock.withLock {
            started && !isCaptureActive && engagedOutputID == outputID
        }
        guard shouldCheck, CadenceCoreAudio.isAlive(outputID) else { return }
        let profile = CadenceCoreAudio.currentAudioProfile(outputID)
        let rate = CadenceCoreAudio.nominalSampleRate(outputID)
        guard profile == BTAudioProperty.profileSCO, rate > 0, rate < 44_100.0 else { return }

        // Late drop to 24 kHz Low Stereo after initial engage -> release immediately back to 48 kHz A2DP!
        let outputBusy = CadenceCoreAudio.isRunningSomewhere(outputID)
        DiagnosticLogger.shared.info("audio", "airpods.late_24khz.released", fields: [
            "rate": "\(Int(rate))",
            "outputBusy": "\(outputBusy)"
        ])
        if outputBusy && !outputUID.isEmpty {
            stateLock.withLock { _ = busyEngageFailedUIDs.insert(outputUID) }
        }
        releaseEngagedOnHardwareQueue(reason: "late-24khz-guard", waitForA2DP: true)
        if outputBusy {
            publishSnapshot(overrideState: .waitingForAudioPause)
        } else {
            publishSnapshot()
        }
    }

    private func releaseEngagedOnHardwareQueue(reason: String, waitForA2DP: Bool) {
        let (outID, inID, savedVol) = stateLock.withLock { () -> (AudioDeviceID, AudioDeviceID, Float?) in
            let o = engagedOutputID
            let i = engagedInputID
            engagedOutputID = 0
            engagedInputID = 0
            return (o, i, savedA2DPVolume)
        }

        keeper.stopHolding()
        guard outID != 0, CadenceCoreAudio.isAlive(outID) else { return }

        // Wait briefly for zero-stream InputKeeper IO to drain before writing btfo=0 (otherwise BTAudioHALPlugin ignores it!)
        if inID != 0 {
            _ = poll(interval: 0.02, timeout: 0.30) { !CadenceCoreAudio.isRunningSomewhere(inID) }
            // If ANOTHER app (e.g., Zoom / FaceTime) is actively capturing from AirPods mic right now, don't break their call!
            if CadenceCoreAudio.isRunningSomewhere(inID) {
                DiagnosticLogger.shared.info("audio", "airpods.release.deferred_other_mic", fields: ["reason": reason])
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        }

        // Smooth quick fade if audio is actively playing so A2DP handoff doesn't pop
        let isSCO = CadenceCoreAudio.currentAudioProfile(outID) == BTAudioProperty.profileSCO
        let isPlaying = CadenceCoreAudio.isRunningSomewhere(outID)
        var userVol = savedVol
        if isSCO, let cur = CadenceCoreAudio.getOutputVolume(outID), cur >= 0.02 {
            userVol = cur
            stateLock.withLock { savedA2DPVolume = cur }
            if isPlaying {
                for step in 1...4 {
                    let frac = Float(step) / 4.0
                    let level = max(0, cur * (1.0 - frac))
                    _ = CadenceCoreAudio.setCenteredOutputVolume(outID, volume: level, expectedProfile: BTAudioProperty.profileSCO)
                    if step < 4 { Thread.sleep(forTimeInterval: 0.015) }
                }
            }
        }

        _ = CadenceCoreAudio.setBluetoothFormat(outID, format: BTAudioProperty.formatA2DP)

        if waitForA2DP {
            _ = poll(interval: 0.02, timeout: 1.0) {
                !CadenceCoreAudio.isAlive(outID) || CadenceCoreAudio.currentAudioProfile(outID) == BTAudioProperty.profileA2DP
            }
            if let v = userVol, CadenceCoreAudio.currentAudioProfile(outID) == BTAudioProperty.profileA2DP {
                _ = CadenceCoreAudio.setCenteredOutputVolume(outID, volume: v, expectedProfile: BTAudioProperty.profileA2DP)
                CadenceCoreAudio.rebalanceIfDrifted(outID, expectedProfile: BTAudioProperty.profileA2DP, preferredVolume: v)
            }
        }
    }

    private func forgetDisconnectedOnHardwareQueue(outputID: AudioDeviceID) {
        stateLock.withLock {
            if engagedOutputID == outputID {
                engagedOutputID = 0
                engagedInputID = 0
            }
            savedA2DPVolume = nil
        }
        keeper.stopHolding()
    }

    // MARK: - Bounded One-Shot Timers (Zero Periodic Polling)

    private func scheduleIdlePauseTimer() {
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let (outID, capturing) = self.stateLock.withLock { (self.engagedOutputID, self.isCaptureActive) }
            guard outID != 0, !capturing else { return }
            // Don't interrupt active 48 kHz playback — defer cleanly if audio is playing
            if CadenceCoreAudio.isRunningSomewhere(outID) {
                self.scheduleIdlePauseTimer()
                return
            }
            self.stateLock.withLock { self.isPausedForIdle = true }
            self.hardwareQueue.async { [weak self] in
                self?.releaseEngagedOnHardwareQueue(reason: "idle-pause", waitForA2DP: true)
                self?.publishSnapshot()
            }
        }
        stateLock.withLock {
            idlePauseWorkItem?.cancel()
            idlePauseWorkItem = item
        }
        discoveryQueue.asyncAfter(deadline: .now() + Self.idleReleaseSeconds, execute: item)
    }

    private func cancelIdlePauseTimer() {
        stateLock.withLock {
            idlePauseWorkItem?.cancel()
            idlePauseWorkItem = nil
        }
    }

    private func scheduleConnectRetry(for headsetUID: String) {
        let delay: TimeInterval? = stateLock.withLock {
            guard started, !isCaptureActive else { return nil }
            if connectRetryHeadsetUID != headsetUID {
                connectRetryHeadsetUID = headsetUID
                connectRetryCount = 0
            }
            guard connectRetryCount < Self.connectRetryDelays.count else { return nil }
            let d = Self.connectRetryDelays[connectRetryCount]
            connectRetryCount += 1
            return d
        }
        guard let delay else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.scheduleRefresh()
        }
        stateLock.withLock {
            connectRetryWorkItem?.cancel()
            connectRetryWorkItem = item
        }
        discoveryQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelConnectRetry() {
        stateLock.withLock {
            connectRetryWorkItem?.cancel()
            connectRetryWorkItem = nil
        }
    }

    private func schedulePostEngageQualityChecks(outputID: AudioDeviceID, outputUID: String) {
        cancelQualityChecks()
        var items: [DispatchWorkItem] = []
        for delay in [0.35, 1.0] {
            let item = DispatchWorkItem { [weak self] in
                self?.verifyEngagedQualityOnHardwareQueue(outputID: outputID, outputUID: outputUID)
            }
            items.append(item)
            hardwareQueue.asyncAfter(deadline: .now() + delay, execute: item)
        }
        stateLock.withLock { qualityCheckWorkItems = items }
    }

    private func cancelQualityChecks() {
        let old = stateLock.withLock { () -> [DispatchWorkItem] in
            let prev = qualityCheckWorkItems
            qualityCheckWorkItems.removeAll()
            return prev
        }
        old.forEach { $0.cancel() }
    }

    private func cancelTimers() {
        cancelIdlePauseTimer()
        cancelConnectRetry()
        cancelQualityChecks()
    }

    // MARK: - Snapshot Publishing

    private func publishSnapshot(overrideState: AirPodsHighStereoState? = nil) {
        let (mode, hsEnabled, headset, pausedForIdle, engagedOut) = stateLock.withLock {
            (routingMode, highStereoEnabled, activeHeadset, isPausedForIdle, engagedOutputID)
        }
        let standaloneAirband = Self.isStandaloneAirbandActive()
        let resolved = resolveCaptureInputDeviceWithoutWaking(mode: mode, hsEnabled: hsEnabled, headset: headset, standaloneAirband: standaloneAirband)

        let liveProfile = headset.flatMap { CadenceCoreAudio.currentAudioProfile($0.outputDeviceID) }
        let liveRate = headset.map { CadenceCoreAudio.nominalSampleRate($0.outputDeviceID) } ?? 0
        let liveHighStereo = (liveProfile == BTAudioProperty.profileSCO && liveRate >= 44_100.0)

        let hsState: AirPodsHighStereoState
        if let ov = overrideState {
            hsState = ov
        } else if let hs = headset {
            if standaloneAirband {
                hsState = .managedByExternalAirband
            } else if !hsEnabled || mode == .builtInOnly {
                hsState = .dormant
            } else if hs.isBlockedByHID {
                hsState = .blockedByBluetoothHID
            } else if !hs.stereoHFPSupported || !hs.formatSettable {
                hsState = .unsupported
            } else if pausedForIdle {
                hsState = .pausedForIdle
            } else if liveHighStereo {
                hsState = .active48kHz(instantMic: keeper.isHolding && engagedOut == hs.outputDeviceID)
            } else if CadenceCoreAudio.isRunningSomewhere(hs.outputDeviceID) && stateLock.withLock({ busyEngageFailedUIDs.contains(hs.outputUID) }) {
                hsState = .waitingForAudioPause
            } else {
                hsState = .dormant
            }
        } else {
            hsState = .dormant
        }

        let usingFallback = (headset != nil && headset?.isDefaultOutput == true && mode == .automatic && resolved.deviceID != headset?.inputDeviceID)
        let next = AudioRoutingSnapshot(
            activeInputName: resolved.name,
            activeInputDeviceID: resolved.deviceID,
            connectedHeadsetName: headset?.name,
            headsetSampleRateHz: liveRate,
            highStereoState: hsState,
            isStandaloneAirbandRunning: standaloneAirband,
            usingBuiltInFallbackForAirPods: usingFallback
        )

        let changed = stateLock.withLock { () -> Bool in
            guard snapshot != next else { return false }
            snapshot = next
            return true
        }
        if changed {
            onStatusChanged?(next)
        }
    }

    private func resolveCaptureInputDeviceWithoutWaking(
        mode: MicrophoneRoutingMode,
        hsEnabled: Bool,
        headset: BluetoothHeadsetSnapshot?,
        standaloneAirband: Bool
    ) -> (deviceID: AudioDeviceID?, name: String) {
        let nonBT = CadenceCoreAudio.preferredNonBluetoothInputDevice()

        switch mode {
        case .builtInOnly:
            if let b = CadenceCoreAudio.findBuiltInInputDevice() { return (b.id, b.name) }
            return (nonBT.id, nonBT.name)
        case .preferBluetooth:
            if let hs = headset, let inID = hs.inputDeviceID, CadenceCoreAudio.isAlive(inID) {
                return (inID, hs.name)
            }
            return (nonBT.id, nonBT.name)
        case .automatic:
            if let hs = headset, hs.isDefaultOutput, let inID = hs.inputDeviceID, CadenceCoreAudio.isAlive(inID) {
                let liveProfile = CadenceCoreAudio.currentAudioProfile(hs.outputDeviceID)
                let liveRate = CadenceCoreAudio.nominalSampleRate(hs.outputDeviceID)
                let liveOutputBusy = CadenceCoreAudio.isRunningSomewhere(hs.outputDeviceID)
                let decision = Self.decideCaptureRouting(
                    mode: .automatic,
                    highStereoEnabled: hsEnabled,
                    standaloneAirband: standaloneAirband,
                    headsetPresent: true,
                    headsetIsDefaultOutput: true,
                    headsetCanUseStereoHFP: hs.canUseStereoHFP,
                    liveProfileIsSCO: liveProfile == BTAudioProperty.profileSCO,
                    liveSampleRateHz: liveRate,
                    liveOutputBusy: liveOutputBusy
                )
                if decision == .useBluetoothImmediate || decision == .tryFastUpgradeThenFallback {
                    return (inID, hs.name)
                }
            }
            return (nonBT.id, nonBT.name)
        }
    }

    private static func isStandaloneAirbandActive() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "codes.kaeden.airband").isEmpty
    }

    private func poll(interval: TimeInterval, timeout: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = DispatchTime.now() + timeout
        while true {
            if condition() { return true }
            if DispatchTime.now() >= deadline { return false }
            Thread.sleep(forTimeInterval: interval)
        }
    }
}
