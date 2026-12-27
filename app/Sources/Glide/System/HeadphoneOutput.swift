import CoreAudio

/// Whether sound currently plays through headphones, where the microphone can't pick up spoken replies.
enum HeadphoneOutput {
    static var isActive: Bool {
        guard let device: AudioObjectID = read(AudioObjectID(kAudioObjectSystemObject),
                                               kAudioHardwarePropertyDefaultOutputDevice, initial: 0),
              device != kAudioObjectUnknown else { return false }
        // The Mac's headphone jack reports the data source 'hdpn'.
        if let source: UInt32 = read(device, kAudioDevicePropertyDataSource,
                                     scope: kAudioObjectPropertyScopeOutput, initial: 0),
           source == 0x6864_706E { return true }
        return outputStreams(of: device).contains { stream in
            let type: UInt32? = read(stream, kAudioStreamPropertyTerminalType, initial: 0)
            return type == kAudioStreamTerminalTypeHeadphones
        }
    }

    private static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                                initial: T) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        return status == noErr ? value : nil
    }

    private static func outputStreams(of device: AudioObjectID) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                 mScope: kAudioObjectPropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var streams = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &streams) == noErr else { return [] }
        return streams
    }
}
