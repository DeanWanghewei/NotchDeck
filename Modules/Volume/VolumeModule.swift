import Combine
import CoreAudio
import SwiftUI

struct VolumeSnapshot: Equatable {
    var volume: Double = 0
    var muted = false
    var canSetVolume = false
    var canMute = false
}

/// 使用 CoreAudio 读写默认输出设备，不执行 AppleScript。
final class VolumeModule: ObservableObject, NotchModule {
    static let descriptor = ModuleDescriptor(id: "volume", title: "音量", systemImage: "speaker.wave.2.fill",
        summary: "调节系统音量与静音", defaultConfig: ModuleConfig(enabled: true, pinned: true))

    @Published private var output = VolumeSnapshot()
    var volume: Double { output.volume }
    var muted: Bool { output.muted }
    var canSetVolume: Bool { output.canSetVolume }
    var canMute: Bool { output.canMute }

    private let queue = DispatchQueue(label: "com.notchdeck.volume", qos: .utility)
    private var pollTimer: Timer?
    private var pendingWrite: DispatchWorkItem?
    private var revision = 0
    private var polling = false
    private var editing = false

    deinit { stop() }

    func start() {
        guard pollTimer == nil else { return }
        // 系统音量变化（含媒体键）即时推送；2 秒轮询仅作一致性兜底
        AudioOutput.installListeners { [weak self] in self?.poll() }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.poll() }
        poll()
    }

    func stop() {
        guard pollTimer != nil else { return }
        revision += 1
        pollTimer?.invalidate()
        pollTimer = nil
        pendingWrite?.cancel()
        pendingWrite = nil
        editing = false
        AudioOutput.removeListeners()
    }

    func content() -> some View { VolumeView(module: self) }

    func setEditing(_ editing: Bool) {
        self.editing = editing
        if !editing { setVolume(volume, immediate: true) }
    }

    func setVolume(_ value: Double, immediate: Bool) {
        guard canSetVolume, value.isFinite, pollTimer != nil else { return }
        output.volume = min(100, max(0, value))
        revision += 1
        pendingWrite?.cancel()
        let desired = Float32(volume / 100)
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.queue.async {
                AudioOutput.setVolume(desired)
                DispatchQueue.main.async { self.poll() }
            }
        }
        pendingWrite = item
        if immediate { item.perform() }
        else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: item) }
    }

    func toggleMute() {
        guard canMute, pollTimer != nil else { return }
        output.muted.toggle()
        revision += 1
        let desired = muted
        queue.async { [weak self] in
            AudioOutput.setMuted(desired)
            DispatchQueue.main.async { self?.poll() }
        }
    }

    private func poll() {
        guard pollTimer != nil, !polling else { return }
        polling = true
        let version = revision
        queue.async { [weak self] in
            let snapshot = AudioOutput.snapshot()
            DispatchQueue.main.async {
                guard let self else { return }
                self.polling = false
                guard self.pollTimer != nil, self.revision == version, !self.editing else { return }
                self.apply(snapshot)
            }
        }
    }

    /// 通知会逐层转发到注册表，设备切换的多个属性合并成一次更新，兜底轮询无变化时静默。
    func apply(_ snapshot: VolumeSnapshot) {
        if output != snapshot { output = snapshot }
    }
}

private enum AudioOutput {
    // MARK: - 属性监听（即时反映媒体键/其他 App 的音量变化）

    // 注册、切换与注销均在同一条串行队列。停用后仍可能收到已在途的设备切换回调。
    private static let listenerQueue = DispatchQueue(label: "com.notchdeck.volume.listener")
    private static var onChangeHandler: (() -> Void)?
    private static var listeners: [(AudioDeviceID, AudioObjectPropertyAddress)] = []

    private static let deviceChangedCallback: AudioObjectPropertyListenerBlock = { _, _ in
        guard onChangeHandler != nil else { return }
        reinstallDeviceListeners()
        notifyChange()
    }
    private static let propertyChangedCallback: AudioObjectPropertyListenerBlock = { _, _ in
        notifyChange()
    }

    private static func notifyChange() {
        guard let handler = onChangeHandler else { return }
        DispatchQueue.main.async { handler() }
    }

    static func installListeners(onChange: @escaping () -> Void) {
        listenerQueue.async {
            var systemAddress = address(kAudioHardwarePropertyDefaultOutputDevice, scope: kAudioObjectPropertyScopeGlobal)
            // 注册失败时仍有两秒轮询兜底，不保存无效的回调。
            guard AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                &systemAddress, listenerQueue, deviceChangedCallback) == noErr else { return }
            onChangeHandler = onChange
            reinstallDeviceListeners()
        }
    }

    static func removeListeners() {
        listenerQueue.async {
            guard onChangeHandler != nil else { return }
            onChangeHandler = nil
            removeDeviceListeners()
            var systemAddress = address(kAudioHardwarePropertyDefaultOutputDevice, scope: kAudioObjectPropertyScopeGlobal)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                                   &systemAddress, listenerQueue, deviceChangedCallback)
        }
    }

    private static func removeDeviceListeners() {
        // 拔出设备后无法再查询声道布局，按注册成功时的属性地址撤销。
        for (device, address) in listeners {
            var property = address
            AudioObjectRemovePropertyListenerBlock(device, &property, listenerQueue, propertyChangedCallback)
        }
        listeners.removeAll()
    }

    private static func deviceListenerAddresses(_ device: AudioDeviceID) -> [AudioObjectPropertyAddress] {
        var addresses: [AudioObjectPropertyAddress] = [
            address(kAudioDevicePropertyMute),
        ]
        for channel in volumeChannels(device) {
            addresses.append(address(kAudioDevicePropertyVolumeScalar, element: channel))
        }
        return addresses
    }

    private static func reinstallDeviceListeners() {
        removeDeviceListeners()
        guard let device = device() else { return }
        for var property in deviceListenerAddresses(device) where AudioObjectHasProperty(device, &property) {
            if AudioObjectAddPropertyListenerBlock(device, &property, listenerQueue, propertyChangedCallback) == noErr {
                listeners.append((device, property))
            }
        }
    }

    // MARK: - 读取与设置

    private static func address(_ selector: AudioObjectPropertySelector,
                                element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeOutput) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    private static func device() -> AudioDeviceID? {
        var property = address(kAudioHardwarePropertyDefaultOutputDevice, scope: kAudioObjectPropertyScopeGlobal)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }
        return device
    }

    private static func writable(_ device: AudioDeviceID, _ property: AudioObjectPropertyAddress) -> Bool {
        var property = property
        var result = DarwinBoolean(false)
        return AudioObjectIsPropertySettable(device, &property, &result) == noErr && result.boolValue
    }

    private static func volumeChannels(_ device: AudioDeviceID) -> [AudioObjectPropertyElement] {
        // 优先主音量；部分 USB/内置设备只有左右声道音量。
        for channels: [AudioObjectPropertyElement] in [[kAudioObjectPropertyElementMain], [1, 2]] {
            let available = channels.filter {
                var property = address(kAudioDevicePropertyVolumeScalar, element: $0)
                return AudioObjectHasProperty(device, &property)
            }
            if !available.isEmpty { return available }
        }
        return []
    }

    static func snapshot() -> VolumeSnapshot {
        guard let device = device() else { return VolumeSnapshot() }
        var snapshot = VolumeSnapshot()
        let channels = volumeChannels(device)
        var values: [Double] = []
        for channel in channels {
            var property = address(kAudioDevicePropertyVolumeScalar, element: channel)
            var value: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr, value.isFinite {
                values.append(Double(value))
            }
        }
        if !values.isEmpty { snapshot.volume = min(100, max(0, values.reduce(0, +) / Double(values.count) * 100)) }
        snapshot.canSetVolume = !values.isEmpty && channels.allSatisfy {
            writable(device, address(kAudioDevicePropertyVolumeScalar, element: $0))
        }
        var property = address(kAudioDevicePropertyMute)
        var mute: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectGetPropertyData(device, &property, 0, nil, &size, &mute) == noErr {
            snapshot.muted = mute != 0
            snapshot.canMute = writable(device, property)
        }
        return snapshot
    }

    static func setVolume(_ value: Float32) {
        guard let device = device() else { return }
        for channel in volumeChannels(device) {
            var property = address(kAudioDevicePropertyVolumeScalar, element: channel)
            var value = value
            guard writable(device, property) else { continue }
            _ = AudioObjectSetPropertyData(device, &property, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
        }
    }

    static func setMuted(_ muted: Bool) {
        guard let device = device() else { return }
        var property = address(kAudioDevicePropertyMute)
        var value: UInt32 = muted ? 1 : 0
        guard writable(device, property) else { return }
        _ = AudioObjectSetPropertyData(device, &property, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
    }
}
