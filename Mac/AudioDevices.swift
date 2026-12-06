import CoreAudio
import Foundation
import os

struct BluetoothOutput {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

@MainActor
final class AudioDevices {
    private let system = AudioObjectID(kAudioObjectSystemObject)
    private let logger = Logger(subsystem: "com.yjcdon.speaker-keep-alive", category: "devices")
    private let systemSelectors = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyServiceRestarted]
    private var watchedDevices: Set<AudioDeviceID> = []
    private var watchedSelectors: Set<AudioObjectPropertySelector> = []
    var onChange: ((Bool) -> Void)?

    private lazy var systemListener: AudioObjectPropertyListenerBlock = { [weak self] count, addresses in
        let restarted = UnsafeBufferPointer(start: addresses, count: Int(count)).contains {
            $0.mSelector == kAudioHardwarePropertyServiceRestarted
        }
        MainActor.assumeIsolated { self?.onChange?(restarted) }
    }

    private lazy var deviceListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        MainActor.assumeIsolated { self?.onChange?(false) }
    }

    /// Finds connected Bluetooth playback outputs and subscribes to device events without polling.
    func scan(afterRestart: Bool = false) throws -> [BluetoothOutput] {
        if afterRestart { stopWatching() }
        for selector in systemSelectors where !watchedSelectors.contains(selector) {
            var address = property(selector)
            let status = AudioObjectAddPropertyListenerBlock(system, &address, .main, systemListener)
            if status == noErr {
                watchedSelectors.insert(selector)
            } else if selector == kAudioHardwarePropertyDevices {
                throw AudioFailure(operation: "Watch devices", status: status)
            } else {
                logger.error("Could not watch for audio service restarts: \(status)")
            }
        }

        let bluetoothDevices = try deviceIDs().filter { id in
            let transport: UInt32? = number(id, kAudioDevicePropertyTransportType)
            return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        }
        let currentIDs = Set(bluetoothDevices)
        for id in watchedDevices.subtracting(currentIDs) {
            removeDeviceListener(id)
            watchedDevices.remove(id)
        }
        for id in currentIDs.subtracting(watchedDevices) {
            var address = property(kAudioDevicePropertyDeviceIsAlive)
            if AudioObjectAddPropertyListenerBlock(id, &address, .main, deviceListener) == noErr {
                watchedDevices.insert(id)
            }
        }

        return bluetoothDevices.compactMap { id in
            guard number(id, kAudioDevicePropertyDeviceIsAlive) == UInt32(1),
                  hasOutput(id), let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            return BluetoothOutput(id: id, uid: uid, name: name)
        }.sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.uid < rhs.uid : order == .orderedAscending
        }
    }

    func stopWatching() {
        for selector in watchedSelectors {
            var address = property(selector)
            AudioObjectRemovePropertyListenerBlock(system, &address, .main, systemListener)
        }
        for id in watchedDevices { removeDeviceListener(id) }
        watchedSelectors.removeAll()
        watchedDevices.removeAll()
    }

    private func removeDeviceListener(_ id: AudioDeviceID) {
        var address = property(kAudioDevicePropertyDeviceIsAlive)
        AudioObjectRemovePropertyListenerBlock(id, &address, .main, deviceListener)
    }

    private func deviceIDs() throws -> [AudioDeviceID] {
        var address = property(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        try checkAudio(AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size), "Get device list size")
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.stride)
        guard !ids.isEmpty else { return [] }
        try ids.withUnsafeMutableBytes { bytes in
            try checkAudio(AudioObjectGetPropertyData(system, &address, 0, nil, &size, bytes.baseAddress!), "Read device list")
        }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioDeviceID>.stride))
    }

    private func hasOutput(_ id: AudioDeviceID) -> Bool {
        var address = property(kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, storage) == noErr else { return false }
        let buffers = UnsafeMutableAudioBufferListPointer(storage.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.contains { $0.mNumberChannels > 0 }
    }

    private func number(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = property(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = property(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value.map { $0.takeRetainedValue() as String }
    }

    private func property(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
}
