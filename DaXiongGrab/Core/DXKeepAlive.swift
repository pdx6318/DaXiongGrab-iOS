import AVFoundation
import UIKit

/// 静音音频保活：声明 UIBackgroundModes=audio，循环播放一段近乎无声的 PCM，
/// 让 iOS 在锁屏 / 后台时继续保持进程存活，从而由进程内单调时钟准点发起抢购。
/// 仅适用于全能签等自签名安装，不用于 App Store 上架。
@MainActor
final class DXKeepAlive {
    static let shared = DXKeepAlive()

    private var player: AVAudioPlayer?
    private var audioFile: URL?
    private var observers: [NSObjectProtocol] = []
    private var watchdog: Timer?
    private(set) var isActive = false

    var isPlaying: Bool { player?.isPlaying == true }

    init() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: .main
        ) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            if type == AVAudioSession.InterruptionType.ended.rawValue {
                Task { @MainActor in self?.restartIfNeeded() }
            }
        })

        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.restartIfNeeded() }
        })

        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.hardRestart() }
        })
    }

    func start() {
        isActive = true
        startInternal()
        startWatchdog()
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func stop() {
        isActive = false
        watchdog?.invalidate()
        watchdog = nil
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        UIApplication.shared.isIdleTimerDisabled = false
    }

    /// 进入后台 / 回到前台时确认音频仍在播放（定时任务等待期才需要）
    func ensureRunning() {
        guard isActive else { return }
        if player?.isPlaying != true {
            restartIfNeeded()
        }
    }

    private func startWatchdog() {
        watchdog?.invalidate()
        // 每 2 秒检查一次：只要音频被系统或来电打断停止，就立刻重启
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, self.isActive else { return }
                if self.player?.isPlaying != true {
                    self.restartIfNeeded()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    private func restartIfNeeded() {
        guard isActive else { return }
        if player?.isPlaying == true { return }
        startInternal()
    }

    private func hardRestart() {
        guard isActive else { return }
        player?.stop()
        player = nil
        startInternal()
    }

    private func startInternal() {
        guard isActive else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let url = try nearSilentWAV()
            if player?.url == url, player?.isPlaying == true { return }
            let p = try AVAudioPlayer(contentsOf: url)
            p.numberOfLoops = -1
            p.volume = 1.0
            p.prepareToPlay()
            guard p.play() else {
                player = p
                return
            }
            player = p
        } catch {
            // 音频保活失败不影响前台抢购，仍由本地通知兜底提醒
        }
    }

    /// 生成 0.5 秒 44.1kHz 16bit 单声道 PCM：样本只取 ±1 LSB（约 -90dBFS，人耳不可闻），
    /// 避免全零数字静音被系统判定为「无音频输出」而挂起进程。
    private func nearSilentWAV() throws -> URL {
        if let audioFile = audioFile, FileManager.default.fileExists(atPath: audioFile.path) {
            return audioFile
        }
        let sampleRate: UInt32 = 44100
        let sampleCount: UInt32 = 22050
        let dataBytes = sampleCount * 2
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dx_keepalive.wav")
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
            samples[i] = (seed & 1) == 0 ? 1 : -1
        }
        samples.withUnsafeBytes { raw in
            data.append(contentsOf: raw)
        }
        try data.write(to: url, options: .atomic)
        audioFile = url
        return url
    }

    private func le16(_ v: UInt16) -> Data {
        Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)])
    }

    private func le32(_ v: UInt32) -> Data {
        Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
    }
}
