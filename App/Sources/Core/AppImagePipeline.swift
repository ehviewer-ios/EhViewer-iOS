import Foundation
import Nuke
import UIKit
import EhNetwork
import EhSpider

/// Nuke 数据加载器：所有缩略图/预览请求走 `EhHTTPClient`，从而支持域前置、自定义 hosts、Cookie 与 Referer。
/// 对于已下载画廊的封面请求（携带 `thumbGalleryIDHeader` 或 `localThumbScheme`），
/// 读写穿透画廊目录的 `.thumb`（对应 Android `ThumbDataContainer`），清缓存或离线时仍可展示。
final class EhDataLoader: DataLoading, @unchecked Sendable {
    typealias ThumbResolver = @Sendable (Int64) -> URL?

    /// 内部请求头：标记该封面所属画廊 gid（仅本机读取，不会发往网络）
    static let thumbGalleryIDHeader = "X-Eh-Thumb-GID"
    /// 无远端封面 URL 时（如离线恢复的画廊目录）直接按 gid 读取本地 `.thumb` 的合成 scheme
    static let localThumbScheme = "eh-local-thumb"

    private let clientProvider: @Sendable () -> EhHTTPClient?
    private let thumbResolverProvider: @Sendable () -> ThumbResolver?

    init(clientProvider: @escaping @Sendable () -> EhHTTPClient?,
         thumbResolverProvider: @escaping @Sendable () -> ThumbResolver? = { nil }) {
        self.clientProvider = clientProvider
        self.thumbResolverProvider = thumbResolverProvider
    }

    private final class TaskBox: Cancellable, @unchecked Sendable {
        var task: Task<Void, Never>?
        func cancel() { task?.cancel() }
    }

    func loadData(with request: URLRequest,
                  didReceiveData: @escaping (Data, URLResponse) -> Void,
                  completion: @escaping (Error?) -> Void) -> any Cancellable {
        let box = TaskBox()
        // 调试：启动参数 -EHDisableImages YES 时不加载任何图片（用于截图/自动化测试）
        if UserDefaults.standard.bool(forKey: "EHDisableImages") {
            completion(URLError(.cancelled))
            return box
        }
        guard let url = request.url else {
            completion(URLError(.badURL))
            return box
        }
        // 本地文件直接读
        if url.isFileURL {
            do {
                let data = try Data(contentsOf: url)
                didReceiveData(data, URLResponse(url: url, mimeType: nil, expectedContentLength: data.count, textEncodingName: nil))
                completion(nil)
            } catch {
                completion(error)
            }
            return box
        }
        // 仅本地 .thumb（无远端 URL 的离线恢复画廊）
        if url.scheme == Self.localThumbScheme {
            guard let gid = url.host.flatMap(Int64.init),
                  let resolver = thumbResolverProvider() else {
                completion(URLError(.fileDoesNotExist))
                return box
            }
            box.task = Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled else { return }
                if let thumbURL = resolver(gid),
                   let data = DownloadThumbStore.readValidData(at: thumbURL) {
                    didReceiveData(data, URLResponse(url: thumbURL, mimeType: nil, expectedContentLength: data.count, textEncodingName: nil))
                    completion(nil)
                } else {
                    completion(URLError(.fileDoesNotExist))
                }
            }
            return box
        }
        let thumbGid = request.value(forHTTPHeaderField: Self.thumbGalleryIDHeader).flatMap(Int64.init)
        let thumbResolver = thumbResolverProvider()
        let referer = request.value(forHTTPHeaderField: "Referer")
        box.task = Task.detached(priority: .userInitiated) { [clientProvider] in
            guard !Task.isCancelled else { return }
            let localThumbURL = thumbGid.flatMap { thumbResolver?($0) }
            // 优先命中画廊目录持久化的 .thumb（离线、清缓存或跨包迁移后均无需联网）
            if let localThumbURL, let cached = DownloadThumbStore.readValidData(at: localThumbURL) {
                didReceiveData(cached, URLResponse(url: url, mimeType: nil, expectedContentLength: cached.count, textEncodingName: nil))
                completion(nil)
                return
            }
            guard let client = clientProvider() else {
                completion(URLError(.notConnectedToInternet))
                return
            }
            do {
                var req = client.makeRequest(url, referer: referer)
                req.timeout = client.config.imageTimeout
                req.followRedirects = true
                let resp = try await client.execute(req, validate: false)
                guard (200..<300).contains(resp.status) else {
                    completion(EhError.http(status: resp.status))
                    return
                }
                // 已下载画廊的封面拉取成功后顺手落盘为 .thumb
                if let localThumbURL {
                    DownloadThumbStore.writeIfValid(resp.body, to: localThumbURL)
                }
                var fields: [String: String] = [:]
                for f in resp.headers { fields[f.name] = f.value }
                let urlResponse = HTTPURLResponse(url: resp.url, statusCode: resp.status, httpVersion: "HTTP/1.1", headerFields: fields)
                    ?? URLResponse(url: resp.url, mimeType: nil, expectedContentLength: resp.body.count, textEncodingName: nil)
                didReceiveData(resp.body, urlResponse)
                completion(nil)
            } catch {
                completion(error)
            }
        }
        return box
    }
}

/// 全局图片管线
enum AppImagePipeline {
    nonisolated(unsafe) private static var client: EhHTTPClient?
    nonisolated(unsafe) private static var downloadThumbResolver: EhDataLoader.ThumbResolver?

    static func configure(client: EhHTTPClient, downloadThumbResolver: EhDataLoader.ThumbResolver? = nil) {
        Self.client = client
        Self.downloadThumbResolver = downloadThumbResolver
        let loader = EhDataLoader(
            clientProvider: { AppImagePipeline.client },
            thumbResolverProvider: { AppImagePipeline.downloadThumbResolver }
        )
        var config = ImagePipeline.Configuration.withDataCache(name: "com.xjs.ehviewer.thumbs", sizeLimit: 300 * 1024 * 1024)
        config.dataLoader = loader
        config.isProgressiveDecodingEnabled = false
        ImagePipeline.shared = ImagePipeline(configuration: config)
    }

    static func clearCaches() {
        ImagePipeline.shared.cache.removeAll()
    }

    /// 从 Nuke 磁盘缓存读取原始图片字节（纯本地，不发起网络请求）
    static func cachedImageData(for urlString: String) -> Data? {
        guard let req = ImageRequest.eh(urlString) else { return nil }
        return ImagePipeline.shared.cache.cachedData(for: req)
    }
}

/// 雪碧图预览裁剪
struct SpriteCropProcessor: ImageProcessing, Hashable {
    let x: Int, y: Int, width: Int, height: Int

    var identifier: String { "eh.sprite.\(x).\(y).\(width).\(height)" }

    func process(_ image: PlatformImage) -> PlatformImage? {
        guard let cg = image.cgImage else { return image }
        // 站点给出的裁剪坐标基于原始像素
        let rect = CGRect(x: x, y: y, width: width, height: height)
            .intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        guard !rect.isNull, rect.width > 0, rect.height > 0, let cropped = cg.cropping(to: rect) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: image.imageOrientation)
    }
}

extension ImageRequest {
    /// 带 Referer 的图片请求；传入 `galleryID` 时允许对已下载画廊读写目录内 `.thumb`
    static func eh(_ urlString: String?, referer: String? = nil, galleryID: Int64? = nil,
                   processors: [any ImageProcessing] = []) -> ImageRequest? {
        if let s = urlString, !s.isEmpty, let url = URL(string: s) {
            var r = URLRequest(url: url)
            if let referer { r.setValue(referer, forHTTPHeaderField: "Referer") }
            if let galleryID, galleryID > 0, !url.isFileURL {
                r.setValue(String(galleryID), forHTTPHeaderField: EhDataLoader.thumbGalleryIDHeader)
            }
            return ImageRequest(urlRequest: r, processors: processors)
        }
        if let galleryID, galleryID > 0,
           let url = URL(string: "\(EhDataLoader.localThumbScheme)://\(galleryID)") {
            return ImageRequest(urlRequest: URLRequest(url: url), processors: processors)
        }
        return nil
    }
}
