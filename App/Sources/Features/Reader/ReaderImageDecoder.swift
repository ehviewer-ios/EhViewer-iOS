import UIKit
import ImageIO
import UniformTypeIdentifiers

/// 解码后的页图片
final class ReaderDecodedImage: Sendable {
    /// 降采样后的位图（静态图或动图第一帧）
    let image: UIImage
    /// 原图像素尺寸（已应用 EXIF 方向）
    let pixelSize: CGSize
    /// 是否为多帧动图（GIF / APNG / 动态 WebP）
    let isAnimated: Bool
    /// 内存占用（字节），用于 NSCache 计费
    let cost: Int

    init(image: UIImage, pixelSize: CGSize, isAnimated: Bool, cost: Int) {
        self.image = image
        self.pixelSize = pixelSize
        self.isAnimated = isAnimated
        self.cost = cost
    }
}

/// 阅读器图片解码器：ImageIO 降采样，后台队列解码，带内存缓存。
/// 对应 Android glgallery 中 `ImageWrapper` / `GalleryProvider` 的解码部分（Android 用 Image 原生解码 + 纹理分块）。
@MainActor
final class ReaderImageDecoder: NSObject {
    /// 解码尺寸策略
    enum Policy: Hashable {
        /// 翻页模式：长边不超过 maxDimension 像素
        case page(maxDimension: Int)
        /// 条漫模式：宽度不超过 width 像素（长图不按长边缩小，避免变糊）
        case strip(width: Int)
    }

    /// 单张位图像素上限（约 96MB RGBA），防止超大图撑爆内存
    nonisolated static let maxPixelArea: CGFloat = 24_000_000
    /// Metal / GPU 2D 纹理单边上限，防止超长条漫解码出无法渲染的位图
    nonisolated static let maxTextureDimension: CGFloat = 16_384

    /// 内存缓存；所有读写、失效和路径代数均在同一把锁下同步，防止单页刷新与在途解码/预解码竞态回填旧图
    private final class Cache: @unchecked Sendable {
        struct Token: Equatable, Sendable {
            let global: UInt64
            let path: UInt64
        }

        let storage = NSCache<NSString, ReaderDecodedImage>()
        private let lock = NSLock()
        private var keysByPath: [String: Set<String>] = [:]
        private var globalGeneration: UInt64 = 0
        private var pathGenerations: [String: UInt64] = [:]

        func token(for path: String) -> Token {
            lock.withLock { Token(global: globalGeneration, path: pathGenerations[path] ?? 0) }
        }

        func isCurrent(_ token: Token, for path: String) -> Bool {
            lock.withLock { globalGeneration == token.global && (pathGenerations[path] ?? 0) == token.path }
        }

        func get(_ key: String) -> ReaderDecodedImage? {
            lock.withLock { storage.object(forKey: key as NSString) }
        }

        func set(_ value: ReaderDecodedImage, _ key: String, path: String, expected: Token) -> Bool {
            lock.withLock {
                guard globalGeneration == expected.global, (pathGenerations[path] ?? 0) == expected.path else {
                    return false
                }
                storage.setObject(value, forKey: key as NSString, cost: value.cost)
                keysByPath[path, default: []].insert(key)
                return true
            }
        }

        func remove(path: String) {
            lock.withLock {
                pathGenerations[path, default: 0] &+= 1
                let keys = keysByPath.removeValue(forKey: path) ?? []
                for key in keys { storage.removeObject(forKey: key as NSString) }
            }
        }

        func removeAll() {
            lock.withLock {
                globalGeneration &+= 1
                storage.removeAllObjects()
                keysByPath.removeAll()
            }
        }
    }

    private let cache = Cache()
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "ehviewer.reader.decode"
        q.maxConcurrentOperationCount = 2
        q.qualityOfService = .userInitiated
        return q
    }()
    private var prefetchOps: [String: Operation] = [:]

    override init() {
        super.init()
        cache.storage.totalCostLimit = 160 * 1024 * 1024
        cache.storage.countLimit = 12
        NotificationCenter.default.addObserver(self, selector: #selector(memoryWarning(_:)),
                                               name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    @objc private func memoryWarning(_ notification: Notification) { purge() }

    deinit { queue.cancelAllOperations() }

    /// 清空缓存（屏幕上的 cell 自己持有图片，不受影响）
    func purge() {
        for op in prefetchOps.values { op.cancel() }
        prefetchOps.removeAll()
        cache.removeAll()
    }

    /// 清除单个路径的所有策略缓存及在途预解码（单页重新下载写入同路径前调用）
    func invalidate(_ url: URL) {
        let path = url.path
        let prefix = path + "|"
        for (key, op) in prefetchOps where key.hasPrefix(prefix) {
            op.cancel()
            prefetchOps.removeValue(forKey: key)
        }
        cache.remove(path: path)
    }

    private static func key(_ url: URL, _ policy: Policy) -> String {
        switch policy {
        case let .page(d): return "\(url.path)|p\(d)"
        case let .strip(w): return "\(url.path)|s\(w)"
        }
    }

    func cached(_ url: URL, policy: Policy) -> ReaderDecodedImage? {
        cache.get(Self.key(url, policy))
    }

    /// 后台解码。返回的 Operation 可取消；被取消时不写入缓存也不回调
    @discardableResult
    func decode(_ url: URL, policy: Policy, priority: Operation.QueuePriority = .normal,
                completion: @escaping @MainActor @Sendable (ReaderDecodedImage?) -> Void) -> Operation {
        let key = Self.key(url, policy)
        let path = url.path
        let cache = self.cache
        let expectedToken = cache.token(for: path)
        let op = BlockOperation()
        op.queuePriority = priority
        op.addExecutionBlock { [weak op] in
            guard let op, !op.isCancelled, cache.isCurrent(expectedToken, for: path) else { return }
            let result: ReaderDecodedImage?
            if let hit = cache.get(key), cache.isCurrent(expectedToken, for: path) {
                result = hit
            } else {
                result = Self.decodeImage(at: url, policy: policy)
                guard !op.isCancelled, cache.isCurrent(expectedToken, for: path) else { return }
                if let result, !cache.set(result, key, path: path, expected: expectedToken) {
                    return
                }
            }
            guard !op.isCancelled, cache.isCurrent(expectedToken, for: path) else { return }
            Task { @MainActor in
                guard !op.isCancelled, cache.isCurrent(expectedToken, for: path) else { return }
                completion(result)
            }
        }
        queue.addOperation(op)
        return op
    }

    /// 预解码到缓存（低优先级）
    func prefetch(_ url: URL, policy: Policy) {
        let key = Self.key(url, policy)
        guard cache.get(key) == nil, prefetchOps[key] == nil else { return }
        // decode 在主线程回调前再次检查取消，避免用闭包捕获并持有操作本身。
        prefetchOps[key] = decode(url, policy: policy, priority: .low) { [weak self] _ in
            self?.prefetchOps.removeValue(forKey: key)
        }
    }

    /// 取消对应条目的预解码
    func cancelPrefetch(_ url: URL, policy: Policy) {
        let key = Self.key(url, policy)
        prefetchOps.removeValue(forKey: key)?.cancel()
    }

    // MARK: - ImageIO

    /// 读取图片像素尺寸（只读文件头，很快）
    nonisolated static func pixelSize(of url: URL) -> CGSize? {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts) else { return nil }
        return pixelSize(of: src)
    }

    nonisolated private static func pixelSize(of src: CGImageSource) -> CGSize? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        guard w > 0, h > 0 else { return nil }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation) ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }

    nonisolated static func decodeImage(at url: URL, policy: Policy) -> ReaderDecodedImage? {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts), CGImageSourceGetCount(src) > 0 else { return nil }
        let frameCount = CGImageSourceGetCount(src)
        let size = pixelSize(of: src)

        var maxPixel: CGFloat = 4096
        if let size {
            let longSide = max(size.width, size.height)
            var scale: CGFloat
            switch policy {
            case let .page(d): scale = min(1, CGFloat(d) / longSide)
            case let .strip(w): scale = min(1, CGFloat(w) / size.width)
            }
            let area = size.width * size.height * scale * scale
            if area > maxPixelArea { scale = sqrt(maxPixelArea / (size.width * size.height)) }
            maxPixel = min(max(1, (longSide * scale).rounded(.up)), maxTextureDimension)
        }

        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        let image: UIImage
        let cg: CGImage
        if let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) {
            cg = thumb
            image = UIImage(cgImage: thumb)
        } else if let full = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) {
            cg = full
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
            let exif = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            image = UIImage(cgImage: full, scale: 1, orientation: Self.uiOrientation(fromEXIF: exif))
        } else {
            return nil
        }
        let pixel = size ?? CGSize(width: cg.width, height: cg.height)
        // 调试：-EHDisableImages YES 时以同尺寸的占位图代替真实内容（用于截图/自动化测试）
        if UserDefaults.standard.bool(forKey: "EHDisableImages") {
            return ReaderDecodedImage(image: placeholder(width: cg.width, height: cg.height, url: url), pixelSize: pixel,
                                      isAnimated: false, cost: cg.bytesPerRow * cg.height)
        }
        return ReaderDecodedImage(image: image, pixelSize: pixel,
                                  isAnimated: frameCount > 1, cost: cg.bytesPerRow * cg.height)
    }

    nonisolated private static func uiOrientation(fromEXIF exif: Int) -> UIImage.Orientation {
        switch exif {
        case 2: .upMirrored
        case 3: .down
        case 4: .downMirrored
        case 5: .leftMirrored
        case 6: .right
        case 7: .rightMirrored
        case 8: .left
        default: .up
        }
    }

    nonisolated private static func placeholder(width: Int, height: Int, url: URL) -> UIImage {
        let size = CGSize(width: max(width, 1), height: max(height, 1))
        return UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor.systemTeal.withAlphaComponent(0.35).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let text = "\(url.lastPathComponent)\n\(width)×\(height)" as NSString
            text.draw(at: CGPoint(x: 20, y: 20),
                      withAttributes: [.font: UIFont.systemFont(ofSize: max(size.width / 18, 14)), .foregroundColor: UIColor.label])
        }
    }

    /// 小缩略图（滑块气泡用）
    nonisolated static func thumbnail(at url: URL, maxPixel: CGFloat) -> UIImage? {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts) else { return nil }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else { return nil }
        if UserDefaults.standard.bool(forKey: "EHDisableImages") { return nil }
        return UIImage(cgImage: cg)
    }

    /// 根据文件内容判断图片类型（下载 / 缓存文件可能没有扩展名）
    nonisolated static func imageType(of url: URL) -> UTType? {
        if !url.pathExtension.isEmpty, let t = UTType(filenameExtension: url.pathExtension), t.conforms(to: .image) {
            return t
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let id = CGImageSourceGetType(src) as String? else { return nil }
        return UTType(id)
    }
}

/// 单个 cell 的图片加载槽：负责解码请求的发起 / 取消，以及动图播放。cell 复用时取消
@MainActor
final class ReaderImageSlot {
    private(set) var url: URL?
    private(set) var decoded: ReaderDecodedImage?
    private var operation: Operation?
    private var requestToken = 0
    private var animationToken = 0
    private(set) var isAnimating = false

    var hasImage: Bool { decoded != nil }
    var isAnimatedImage: Bool { decoded?.isAnimated ?? false }

    /// 加载图片。同一 URL 已加载 / 加载中时不重复请求
    func load(_ url: URL, policy: ReaderImageDecoder.Policy, decoder: ReaderImageDecoder,
              onImage: @escaping @MainActor @Sendable (ReaderDecodedImage) -> Void,
              onFailure: @escaping @MainActor @Sendable () -> Void) {
        if self.url == url, decoded != nil || operation != nil { return }
        cancel()
        self.url = url
        let token = requestToken
        if let hit = decoder.cached(url, policy: policy) {
            decoded = hit
            onImage(hit)
            return
        }
        operation = decoder.decode(url, policy: policy) { [weak self] result in
            guard let self, self.requestToken == token, self.url == url else { return }
            self.operation = nil
            if let result {
                self.decoded = result
                onImage(result)
            } else {
                onFailure()
            }
        }
    }

    /// 取消解码并释放图片
    func cancel() {
        requestToken &+= 1
        operation?.cancel()
        operation = nil
        stopAnimation()
        url = nil
        decoded = nil
    }

    /// 播放动图（逐帧由 ImageIO 解码，内存占用小）。
    /// 系统关闭“自动播放动态图像”时只显示首帧，除非用户手动播放（force）
    func startAnimation(in imageView: UIImageView, force: Bool = false) {
        guard let decoded, decoded.isAnimated, let url, !isAnimating else { return }
        guard force || UIAccessibility.isVideoAutoplayEnabled else { return }
        animationToken &+= 1
        let token = animationToken
        isAnimating = true
        let status = CGAnimateImageAtURLWithBlock(url as CFURL, nil) { [weak self, weak imageView] _, cgImage, stop in
            MainActor.assumeIsolated {
                guard let self, let imageView, self.animationToken == token else {
                    stop.pointee = true
                    return
                }
                imageView.image = UIImage(cgImage: cgImage)
            }
        }
        if status != noErr { isAnimating = false }
    }

    func stopAnimation() {
        animationToken &+= 1
        isAnimating = false
    }
}
