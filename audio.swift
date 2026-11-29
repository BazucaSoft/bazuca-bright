import AppKit
import CoreAudio

private func get<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ value: inout T) -> Bool {
    var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<T>.size)
    return withUnsafeMutableBytes(of: &value) { AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0.baseAddress!) } == noErr
}

/// The monitor the sound goes to, when macOS can't set its volume itself (DisplayPort/HDMI audio).
/// Headphones on the monitor's jack are the same audio device; Bluetooth and the Mac's own outputs stay with macOS.
func audioMonitor() -> Display? {
    var dev = AudioObjectID(0), transport: UInt32 = 0
    guard get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, &dev), dev != 0,
          get(dev, kAudioDevicePropertyTransportType, &transport),
          transport == kAudioDeviceTransportTypeDisplayPort || transport == kAudioDeviceTransportTypeHDMI else { return nil }
    for el in [kAudioObjectPropertyElementMain, 1] {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: el)
        var settable: DarwinBoolean = false
        if AudioObjectHasProperty(dev, &a), AudioObjectIsPropertySettable(dev, &a, &settable) == noErr, settable.boolValue { return nil }
    }
    var name: Unmanaged<CFString>?
    _ = get(dev, kAudioObjectPropertyName, &name)
    let n = name?.takeRetainedValue() as String?
    let ext = externalDisplays
    return ext.first { $0.name == n } ?? (ext.count == 1 ? ext[0] : nil)
}
