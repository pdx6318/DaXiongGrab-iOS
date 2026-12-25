import AVFoundation
import CoreLocation
import UIKit

/// 后台保活（不使用 VPN / Network Extension）：音频与定位两条通道二选一（默认音频）
/// 1) 极低振幅静音白噪音（UIBackgroundModes=audio，volume 0.001）保持音频会话活跃，人耳不可闻；
/// 2) 后台定位（UIBackgroundModes=location，需「始终允许」）持续位置更新让进程一直获得后台运行时间，
///    并注册显著位置变化，进程被系统回收后还能被重新拉起。
///
/// 两条通道互斥：开启其中一条会自动关闭另一条；均关闭时不做保活。
/// 看门狗每 2 秒检查当前开启的通道并自动修复。
///
/// 注意：从多任务界面上划「强制退出」仍会终止普通 App 进程（这是 Apple 对非 VPN 扩展 App 的系统限制），
/// 此时依靠开抢前 2 秒的定时提醒点击补抢 / 重新打开 App 后 30 秒内补抢。
/// 后台保活通道（三选一）：关闭 / 低音量音频 / 后台定位 / VPN 隧道定时任务
enum DXKeepAliveChannel: String {
    case off = "已关闭"
    case audio = "低音量音频"
    case location = "后台定位"
    case vpn = "VPN 隧道"

    @MainActor static var current: DXKeepAliveChannel {
        let st = DXStore.shared
        if st.vpnTunnelEnabled { return .vpn }
        if st.audioKeepAliveEnabled { return .audio }
        if st.locationKeepAliveEnabled { return .location }
        return .off
    }
}

@MainActor
final class DXKeepAlive: NSObject, AVAudioPlayerDelegate {
    static let shared = DXKeepAlive()

    private var player: AVAudioPlayer?
    private var audioFile: URL?
    private var observers: [NSObjectProtocol] = []
    private var watchdog: Timer?
    private var restartCount = 0
    private(set) var isActive = false

    /// 后台定位通道
    let location = DXLocationKeeper()

    var isPlaying: Bool { player?.isPlaying == true }

    /// 音频通道是否开启（与定位二选一）
    private var audioEnabled: Bool { DXStore.shared.audioKeepAliveEnabled }
    private var locationEnabled: Bool { DXStore.shared.locationKeepAliveEnabled }

    /// 音频通道状态文案
    var audioStateText: String {
        if !audioEnabled { return "已关闭" }
        if !isActive { return "待命" }
        return isPlaying ? "运行中" : "重启中"
    }

    /// 所有通道的简要状态（写日志用）
    var channelSummary: String {
        "音频:\(audioStateText)（\(statusText)）· 定位:\(location.statusText)"
    }

    /// 状态文案（写入日志用）
    var statusText: String {
        if !isActive { return "未启用" }
        return isPlaying ? "播放中" : "未播放"
    }

    override init() {
        super.init()
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: .main
        ) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            let raw = AVAudioSession.InterruptionType(rawValue: type ?? 0)
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if raw == .began {
                    self.keepLog("音频被系统打断（来电 / 其他 App 占用音频）")
                } else if raw == .ended {
                    self.keepLog("音频打断结束，准备恢复保活")
                    self.restartIfNeeded(reason: "打断结束")
                    // 打断结束后系统偶尔延迟释放音频资源，稍后再补一次
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    self.restartIfNeeded(reason: "打断结束后复检")
                }
            }
        })

        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
        ) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.keepLog("音频路由变化（reason=\(reason ?? 0)），确认保活")
                self.restartIfNeeded(reason: "路由变化")
            }
        })

        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.keepLog("系统媒体服务重置，重建保活音频")
                self.hardRestart(reason: "媒体服务重置")
            }
        })

        observers.append(center.addObserver(
            forName: UIApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.keepLog("收到应用即将终止通知")
            }
        })
    }

    // MARK: - 生命周期

    func start() {
        let wasActive = isActive
        isActive = true
        restartCount = 0
        if !wasActive {
            let channel = audioEnabled ? "极低音量音频" : (locationEnabled ? "后台定位" : "无可用通道")
            keepLog("启动后台保活（\(channel)）")
        }
        if audioEnabled {
            startInternal(reason: "start")
        } else {
            stopAudio(deactivateSession: true)
        }
        if locationEnabled {
            location.start()
        } else {
            location.stop()
        }
        startWatchdog()
        UIApplication.shared.isIdleTimerDisabled = true
        if !wasActive {
            keepLog("保活通道状态：\(channelSummary)")
        }
    }

    func stop() {
        guard isActive || player != nil || location.isWanted else { return }
        isActive = false
        watchdog?.invalidate()
        watchdog = nil
        stopAudio(deactivateSession: true)
        location.stop()
        UIApplication.shared.isIdleTimerDisabled = false
        keepLog("停止后台保活（音频 / 定位）")
    }

    /// 停止并释放音频播放器与音频会话
    private func stopAudio(deactivateSession: Bool) {
        player?.stop()
        player?.delegate = nil
        player = nil
        if deactivateSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    /// 请求后台保活所需权限：定位「始终允许」（需先在保活卡片中打开定位通道开关）
    func requestPermissions() {
        guard locationEnabled else {
            keepLog("后台定位通道未开启，先在保活卡片中打开定位开关再授权")
            return
        }
        location.requestAuthorization()
    }

    /// 三选一统一入口：切换任一通道都会先关闭其余通道，避免后台通道叠加
    static func selectChannel(_ channel: DXKeepAliveChannel) async {
        switch channel {
        case .audio:
            if DXStore.shared.vpnTunnelEnabled {
                await DXVPNTunnelManager.shared.setEnabled(false)
            }
            shared.setAudioEnabled(true)
            DXStore.shared.logSystem("保活", "保活通道已切换为：低音量音频")
        case .location:
            if DXStore.shared.vpnTunnelEnabled {
                await DXVPNTunnelManager.shared.setEnabled(false)
            }
            shared.setLocationEnabled(true)
            DXStore.shared.logSystem("保活", "保活通道已切换为：后台定位")
        case .vpn:
            if DXStore.shared.audioKeepAliveEnabled { shared.setAudioEnabled(false) }
            if DXStore.shared.locationKeepAliveEnabled { shared.setLocationEnabled(false) }
            await DXVPNTunnelManager.shared.setEnabled(true)
        case .off:
            if DXStore.shared.vpnTunnelEnabled {
                await DXVPNTunnelManager.shared.setEnabled(false)
            } else {
                if DXStore.shared.audioKeepAliveEnabled { shared.setAudioEnabled(false) }
                if DXStore.shared.locationKeepAliveEnabled { shared.setLocationEnabled(false) }
                DXStore.shared.logSystem("保活", "已关闭后台保活")
            }
        }
    }

    /// 音频保活通道开关：打开时自动关闭定位（二选一）
    func setAudioEnabled(_ enabled: Bool) {
        if enabled {
            DXStore.shared.locationKeepAliveEnabled = false
            location.stop()
        }
        DXStore.shared.audioKeepAliveEnabled = enabled
        DXStore.shared.save()
        if enabled {
            if isActive {
                restartCount = 0
                startInternal(reason: "用户开启音频通道")
            } else {
                keepLog("用户开启音频保活通道（有定时任务或关键词提醒时生效）")
            }
        } else {
            stopAudio(deactivateSession: true)
            keepLog("用户关闭音频保活通道")
        }
        DXScheduler.shared.syncKeepAlive()
    }

    /// 后台定位保活通道开关：打开时自动关闭音频（二选一）
    func setLocationEnabled(_ enabled: Bool) {
        if enabled {
            DXStore.shared.audioKeepAliveEnabled = false
            stopAudio(deactivateSession: true)
        }
        DXStore.shared.locationKeepAliveEnabled = enabled
        DXStore.shared.save()
        if enabled {
            if isActive {
                location.start()
            } else {
                keepLog("用户开启后台定位保活通道（有定时任务或关键词提醒时生效）")
            }
        } else {
            location.stop()
            keepLog("用户关闭后台定位保活通道")
        }
        DXScheduler.shared.syncKeepAlive()
    }

    /// 进入后台 / 回到前台时确认各通道仍在运行（定时任务等待期才需要）
    func ensureRunning() {
        guard isActive else { return }
        if audioEnabled && player?.isPlaying != true {
            restartIfNeeded(reason: "ensureRunning")
        }
        if locationEnabled {
            location.ensureRunning()
        }
    }

    /// 进入后台后立即复检，并在 1.5 秒 / 6 秒后再补检两次，避免刚切后台通道被系统停掉无人重启
    func reassertAfterBackground() {
        guard isActive else { return }
        if audioEnabled && player?.isPlaying != true {
            restartIfNeeded(reason: "进入后台确认")
        }
        if locationEnabled { location.ensureRunning() }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self = self, self.isActive else { return }
            if self.audioEnabled { self.restartIfNeeded(reason: "进后台 1.5 秒复检") }
            if self.locationEnabled { self.location.ensureRunning() }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self = self, self.isActive else { return }
            if self.audioEnabled { self.restartIfNeeded(reason: "进后台 6 秒复检") }
            if self.locationEnabled { self.location.ensureRunning() }
            self.keepLog("进后台 6 秒复检 · \(self.channelSummary)")
        }
    }

    private func startWatchdog() {
        watchdog?.invalidate()
        // 每 2 秒检查一次：当前开启的音频 / 定位通道异常就立刻重启
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, self.isActive else { return }
                if self.audioEnabled && self.player?.isPlaying != true {
                    self.restartIfNeeded(reason: "watchdog 检测到未播放")
                }
                if self.locationEnabled { self.location.checkAlive() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    private func restartIfNeeded(reason: String) {
        guard isActive, audioEnabled else { return }
        if player?.isPlaying == true { return }
        restartCount += 1
        if restartCount <= 5 || restartCount % 30 == 0 {
            keepLog("音频未在播放，自动重启（第 \(restartCount) 次，\(reason)）")
        }
        startInternal(reason: reason, throttleFailureLog: restartCount > 5)
    }

    private func hardRestart(reason: String) {
        guard isActive, audioEnabled else { return }
        stopAudio(deactivateSession: false)
        startInternal(reason: reason)
    }

    private func startInternal(reason: String, throttleFailureLog: Bool = false) {
        guard isActive, audioEnabled else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let url = try lowLevelNoiseWAV()
            if let p = player, p.url == url, p.isPlaying { return }
            player?.stop()
            player?.delegate = nil
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.numberOfLoops = -1
            // 音频文件本身只有 ±1 LSB 振幅（约 -90dBFS），再叠加 0.001 播放音量（约 -60dB）
            // 实际输出约 -150dBFS，任何设备 / 耳机上都完全不可闻
            p.volume = 0.001
            p.prepareToPlay()
            let ok = p.play()
            player = p
            if !ok {
                if !throttleFailureLog {
                    keepLog("保活音频 play() 返回失败（\(reason)）")
                }
            } else if restartCount > 0 {
                keepLog("保活音频已恢复播放（\(reason)）")
            } else {
                keepLog("保活音频开始播放（\(reason)，极低音量人耳不可闻，时长 \(String(format: "%.1f", p.duration)) 秒）")

            }
        } catch {
            player = nil
            if !throttleFailureLog {
                keepLog("保活音频启动失败（\(reason)）：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - AVAudioPlayerDelegate

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.restartIfNeeded(reason: "播放结束回调")
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let msg = error?.localizedDescription ?? "未知错误"
        Task { @MainActor [weak self] in
            self?.keepLog("音频解码错误（\(msg)），重建播放器")
            self?.hardRestart(reason: "解码错误")
        }
    }

    nonisolated func audioPlayerBeginInterruption(_ player: AVAudioPlayer) {
        Task { @MainActor [weak self] in
            self?.keepLog("播放器回调：音频被中断")
        }
    }

    nonisolated func audioPlayerEndInterruption(_ player: AVAudioPlayer, withOptions flags: Int) {
        Task { @MainActor [weak self] in
            self?.restartIfNeeded(reason: "播放器中断结束回调")
        }
    }

    // MARK: - 极低振幅白噪音（人耳不可闻）

    /// 生成 1 秒 44.1kHz 16bit 单声道 PCM 白噪声，采样仅 ±1 LSB（约 -90dBFS）。
    /// 与旧版保持一致的“无声”保活：声音完全不可闻。
    private func lowLevelNoiseWAV() throws -> URL {
        if let audioFile = audioFile, FileManager.default.fileExists(atPath: audioFile.path) {
            return audioFile
        }
        let sampleRate: UInt32 = 44100
        let sampleCount: UInt32 = 44100
        let dataBytes = sampleCount * 2
        // 使用新文件名，避免复用旧版本生成的较大振幅临时文件
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dx_keepalive_tiny.wav")
        if FileManager.default.fileExists(atPath: url.path) {
            audioFile = url
            return url
        }
        var data = Data()
        data.append(contentsOf: "RIFF".utf8)
        data.append(le32(36 + dataBytes))
        data.append(contentsOf: "WAVEfmt ".utf8)
        data.append(le32(16))
        data.append(le16(1))
        data.append(le16(1))
        data.append(le32(sampleRate))
        data.append(le32(sampleRate * 2))
        data.append(le16(2))
        data.append(le16(16))
        data.append(contentsOf: "data".utf8)
        data.append(le32(dataBytes))
        var samples = [Int16](repeating: 0, count: Int(sampleCount))
        var seed: UInt32 = 0x9E3779B9
        for i in 0..<Int(sampleCount) {
            seed = seed &* 1664525 &+ 1013904223
            samples[i] = (seed & 0x8000) == 0 ? 1 : -1
        }
        samples.withUnsafeBytes { raw in
            data.append(contentsOf: raw)
        }
        try data.write(to: url, options: .atomic)
        audioFile = url
        return url
    }

    // MARK: - 日志

    private func keepLog(_ text: String) {
        DXStore.shared.logSystem("保活", text)
        // 后台随时可能被系统终止，保活日志立即落盘
        DXStore.shared.save()
    }

    private func le16(_ v: UInt16) -> Data {
        Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)])
    }

    private func le32(_ v: UInt32) -> Data {
        Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
    }
}

// MARK: - 后台定位保活通道

/// 使用 UIBackgroundModes=location + allowsBackgroundLocationUpdates 持续获取位置更新，
/// 使 App 在锁屏 / 后台期间保持运行（类似导航 App）。需用户授权「始终允许」。
/// 同时开启显著位置变化监听，App 被系统回收后仍可能被位置变化重新拉起。
@MainActor
final class DXLocationKeeper: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private(set) var isWanted = false
    private(set) var startedUpdating = false
    private var didRequestWhenInUse = false
    private var didRequestAlways = false
    private var loggedDenied = false
    private var receivedFirstFix = false
    private(set) var lastUpdateAt: TimeInterval = 0
    private var kickCount = 0
    private var lastKickLogAt: TimeInterval = 0
    private var lastFailLogAt: TimeInterval = 0

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        // 不做距离过滤：静止时也持续收到定位回调，保证后台运行时间
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
        manager.activityType = .otherNavigation
        if let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String],
           modes.contains("location") {
            manager.allowsBackgroundLocationUpdates = true
        }
        manager.showsBackgroundLocationIndicator = false
    }

    private var authStatus: CLAuthorizationStatus { manager.authorizationStatus }

    private var hasAuth: Bool {
        authStatus == .authorizedAlways || authStatus == .authorizedWhenInUse
    }

    private var authText: String {
        switch authStatus {
        case .authorizedAlways: return "始终允许"
        case .authorizedWhenInUse: return "仅使用期间"
        case .notDetermined: return "等待授权"
        case .denied, .restricted: return "未授权"
        @unknown default: return "未知"
        }
    }

    var isRunning: Bool {
        isWanted && startedUpdating && authStatus == .authorizedAlways
    }

    var statusText: String {
        if !isWanted { return "未启用" }
        switch authStatus {
        case .authorizedAlways:
            return startedUpdating ? "运行中（始终允许）" : "启动中"
        case .authorizedWhenInUse:
            return "仅使用期间（需改为始终允许）"
        case .notDetermined:
            return "等待授权"
        case .denied, .restricted:
            return "未授权"
        @unknown default:
            return "未知"
        }
    }

    func start() {
        isWanted = true
        loggedDenied = false
        apply()
    }

    func stop() {
        guard isWanted || startedUpdating else { return }
        isWanted = false
        startedUpdating = false
        manager.stopUpdatingLocation()
        manager.stopMonitoringSignificantLocationChanges()
        log("已停止后台定位保活")
    }

    /// 仅请求定位权限（不改动保活开关）
    func requestAuthorization() {
        switch authStatus {
        case .notDetermined:
            didRequestWhenInUse = true
            log("请求定位权限：请先选择「使用App时允许」，随后在弹窗中选择「始终允许」")
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            requestAlwaysIfNeeded()
        case .authorizedAlways:
            if isWanted { ensureRunning() }
        case .denied, .restricted:
            log("定位权限已被拒绝，请到 系统设置 → 隐私与安全性 → 定位服务 中将本 App 设为「始终」")
        @unknown default:
            break
        }
    }

    func ensureRunning() {
        guard isWanted else { return }
        apply()
    }

    /// 看门狗每 2 秒调用：确认仍在持续定位；超过 60 秒没有回调则重启定位
    func checkAlive() {
        guard isWanted else { return }
        guard hasAuth else { return }
        if !startedUpdating {
            beginUpdates()
            return
        }
        let now = Date().timeIntervalSince1970
        if now - lastUpdateAt > 60 {
            kickCount += 1
            lastUpdateAt = now
            manager.stopUpdatingLocation()
            manager.startUpdatingLocation()
            if kickCount <= 5 || now - lastKickLogAt >= 300 {
                lastKickLogAt = now
                log("超过 60 秒未收到位置更新，重启后台定位（第 \(kickCount) 次）")
            }
        }
    }

    private func apply() {
        switch authStatus {
        case .authorizedAlways:
            beginUpdates()
        case .authorizedWhenInUse:
            if isWanted {
                beginUpdates()
                requestAlwaysIfNeeded()
            }
        case .notDetermined:
            if isWanted, !didRequestWhenInUse {
                didRequestWhenInUse = true
                log("启动后台定位：请求定位权限（请选择「始终允许」）")
                manager.requestWhenInUseAuthorization()
            }
        case .denied, .restricted:
            startedUpdating = false
            if !loggedDenied {
                loggedDenied = true
                log("定位权限未授权（需「始终允许」），后台定位保活不可用；可点「授权保活权限」或在系统设置中开启")
            }
        @unknown default:
            break
        }
    }

    private func requestAlwaysIfNeeded() {
        guard !didRequestAlways else { return }
        didRequestAlways = true
        log("定位权限当前为「使用App期间」，正在申请升级为「始终允许」")
        manager.requestAlwaysAuthorization()
    }

    private func beginUpdates() {
        guard isWanted else { return }
        if let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String],
           modes.contains("location"),
           manager.allowsBackgroundLocationUpdates == false {
            manager.allowsBackgroundLocationUpdates = true
        }
        manager.startUpdatingLocation()
        manager.startMonitoringSignificantLocationChanges()
        let now = Date().timeIntervalSince1970
        if !startedUpdating {
            startedUpdating = true
            receivedFirstFix = false
            lastUpdateAt = now
            log("后台定位保活已启动（权限：\(authText)）")
        }
    }

    // MARK: - CLLocationManagerDelegate

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let before = self.statusText
            self.apply()
            let after = self.statusText
            if self.isWanted && before != after {
                self.log("定位权限状态变化：\(after)")
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let now = Date().timeIntervalSince1970
            self.lastUpdateAt = now
            if !self.receivedFirstFix {
                self.receivedFirstFix = true
                self.log("后台定位保活收到位置更新，定位通道正常")
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let msg = error.localizedDescription
        let code = (error as NSError).code
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            // locationUnknown 是暂时定位失败，系统会继续回调，不打扰日志
            if code == CLError.locationUnknown.rawValue { return }
            let now = Date().timeIntervalSince1970
            if now - self.lastFailLogAt >= 60 {
                self.lastFailLogAt = now
                self.log("定位更新失败（code=\(code)）：\(msg)")
            }
        }
    }

    private func log(_ text: String) {
        DXStore.shared.logSystem("保活", text)
        DXStore.shared.save()
    }
}
