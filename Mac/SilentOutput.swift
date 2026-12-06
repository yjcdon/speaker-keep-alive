import AudioToolbox
import CoreAudio
import Darwin

struct AudioFailure: Error, CustomStringConvertible {
    let operation: String
    let status: OSStatus

    var description: String { "\(operation) (\(status))" }
}

func checkAudio(_ status: OSStatus, _ operation: String) throws {
    guard status == noErr else { throw AudioFailure(operation: operation, status: status) }
}

// The realtime callback only clears the already allocated PCM buffers.
private let renderSilence: AURenderCallback = { _, _, _, _, _, data in
    if let data {
        for buffer in UnsafeMutableAudioBufferListPointer(data) {
            if let samples = buffer.mData { memset(samples, 0, Int(buffer.mDataByteSize)) }
        }
    }
    return noErr
}

final class SilentOutput {
    let device: BluetoothOutput
    private let unit: AudioUnit

    /// Opens a playback-only stream on the selected device, independent of system audio routing.
    init(device: BluetoothOutput) throws {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw AudioFailure(operation: "Find HAL output unit", status: kAudio_ParamError)
        }
        var newUnit: AudioUnit?
        try checkAudio(AudioComponentInstanceNew(component, &newUnit), "Create output unit")
        guard let newUnit else { throw AudioFailure(operation: "Create output unit", status: kAudio_ParamError) }

        do {
            var inputEnabled: UInt32 = 0
            try checkAudio(AudioUnitSetProperty(newUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                                &inputEnabled, UInt32(MemoryLayout<UInt32>.size)), "Disable input")
            var deviceID = device.id
            try checkAudio(AudioUnitSetProperty(newUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                                &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)), "Select output device")

            var format = AudioStreamBasicDescription()
            var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try checkAudio(AudioUnitGetProperty(newUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0,
                                                &format, &formatSize), "Read output format")
            let sampleBytes = UInt32(MemoryLayout<Float32>.size)
            format = AudioStreamBasicDescription(
                mSampleRate: format.mSampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: sampleBytes,
                mFramesPerPacket: 1,
                mBytesPerFrame: sampleBytes,
                mChannelsPerFrame: format.mChannelsPerFrame,
                mBitsPerChannel: sampleBytes * 8,
                mReserved: 0
            )
            try checkAudio(AudioUnitSetProperty(newUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                                &format, formatSize), "Set PCM format")
            var callback = AURenderCallbackStruct(inputProc: renderSilence, inputProcRefCon: nil)
            try checkAudio(AudioUnitSetProperty(newUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                                &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "Set render callback")
            try checkAudio(AudioUnitInitialize(newUnit), "Initialize output")
            try checkAudio(AudioOutputUnitStart(newUnit), "Start output")
        } catch {
            AudioUnitUninitialize(newUnit)
            AudioComponentInstanceDispose(newUnit)
            throw error
        }

        self.device = device
        self.unit = newUnit
    }

    deinit {
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }
}
