import SwiftUI
import UIKit
import ImageIO
import CryptoKit

/// 商品图片共享加载器：内存缓存（NSCache）+ 磁盘缓存 + 后台线程降采样解码，
/// 解决列表快速滑动时每行重复下载、在主线程解码大图导致掉帧卡顿的问题。
final class DXImageLoader: @unchecked Sendable {
    static let shared = DXImageLoader()

    private let memory = NSCache<NSString, UIImage>()
    private let diskQueue = DispatchQueue(label: "com.qianggou.imageloader.disk", qos: .utility)
    private let lock = NSLock()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    private let session: URLSession
    private let cacheDirectory: URL

    private init() {
        memory.totalCostLimit = 48 * 1024 * 1024
        let fm = FileManager.default
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent("dx_imgcache", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        cacheDirectory = dir
        let cfg = URLSessionConfiguration.default
        cfg.urlCache = URLCache(memoryCapacity: 24 * 1024 * 1024, diskCapacity: 120 * 1024 * 1024)
        cfg.requestCachePolicy = .returnCacheDataElseLoad
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.timeoutIntervalForRequest = 15
        session = URLSession(configuration: cfg)
    }

    static func key(url: URL, maxPixelSize: CGFloat) -> String {
        let u = url.absoluteString + "#" + String(Int(maxPixelSize))
        let digest = SHA256.hash(data: Data(u.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func memoryKey(_ url: URL, _ maxPixelSize: CGFloat) -> NSString {
        (url.absoluteString + "#" + String(Int(maxPixelSize))) as NSString
    }

    /// 同步命中内存缓存（视图初始化时可立刻显示已解码图片，避免回滑时闪占位图）
    func memoryHit(url: URL, maxPixelSize: CGFloat) -> UIImage? {
        memory.object(forKey: memoryKey(url, maxPixelSize))
    }

    func load(url: URL, referer: String, origin: String, userAgent: String, maxPixelSize: CGFloat) async -> UIImage? {
        let mKey = memoryKey(url, maxPixelSize)
        if let hit = memory.object(forKey: mKey) { return hit }
        let key = Self.key(url: url, maxPixelSize: maxPixelSize)
        lock.lock()
        if let existing = inFlight[key] {
            lock.unlock()
            return await existing.value
        }
        let task = Task.detached(priority: .userInitiated) { [weak self] () -> UIImage? in
            guard let self = self else { return nil }
            // 1) 磁盘缓存
            let fileURL = self.cacheDirectory.appendingPathComponent(key + ".img")
            if let data = try? Data(contentsOf: fileURL), let img = await Self.decode(data: data, maxPixelSize: maxPixelSize) {
                return img
            }
            // 2) 网络下载
            var req = URLRequest(url: url)
            req.setValue(referer, forHTTPHeaderField: "Referer")
            req.setValue(origin, forHTTPHeaderField: "Origin")
            req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            do {
                let (data, resp) = try await self.session.data(for: req)
                if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    return nil
                }
                guard let img = await Self.decode(data: data, maxPixelSize: maxPixelSize) else { return nil }
                // 写磁盘缓存（降采样后的图片，下次启动直接解码小图）
                if let out = dataForCache(img) {
                    self.diskQueue.async {
                        try? out.write(to: fileURL, options: .atomic)
                    }
                }
                return img
            } catch {
                return nil
            }
        }
        inFlight[key] = task
        lock.unlock()
        let img = await task.value
        lock.lock()
        inFlight[key] = nil
        lock.unlock()
        if let img = img {
            let cost = Int(img.size.width * img.size.height * img.scale * img.scale * 4)
            memory.setObject(img, forKey: mKey, cost: cost)
        }
        return img
    }

    private func dataForCache(_ image: UIImage) -> Data? {
        // 小尺寸降采样图体积通常 20-80KB，PNG 保留透明背景
        let w = image.size.width * image.scale
        let h = image.size.height * image.scale
        guard w > 0, h > 0, w < 4000, h < 4000 else { return nil }
        return image.pngData()
    }

    /// 后台线程降采样解码（ImageIO，仅解码到目标尺寸，避免整张原图解码占用内存/主线程）
    private static func decode(data: Data, maxPixelSize: CGFloat) async -> UIImage? {
        let target = max(48, Int(maxPixelSize))
        return autoreleasepool {
            let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let src = CGImageSourceCreateWithData(data as CFData, srcOpts as CFDictionary) else {
                return UIImage(data: data)?.preparingThumbnail(of: CGSize(width: target, height: target))
            }
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: target
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) {
                return UIImage(cgImage: cg)
            }
            return UIImage(data: data)?.preparingThumbnail(of: CGSize(width: target, height: target))
        }
    }

    /// App 退到后台时可由调用方清理部分内存缓存（保留磁盘缓存）
    func trimMemory() {
        memory.removeAllObjects()
    }
}
