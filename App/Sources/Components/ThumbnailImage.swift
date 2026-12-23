import SwiftUI
import NukeUI
import Nuke
import EhCore

/// 画廊封面缩略图
struct ThumbnailImage: View {
    let url: String?
    var referer: String?
    /// 所属画廊 gid；传入时对已下载画廊读写目录内 `.thumb`
    var galleryID: Int64? = nil
    var contentMode: ContentMode = .fill
    /// 已知展示尺寸（pt）时按目标尺寸后台下采样（不放大），减轻大图封面解码与 GPU 纹理开销
    var targetSize: CGSize? = nil

    var body: some View {
        let processors: [any ImageProcessing] = {
            guard let targetSize, targetSize.width > 0, targetSize.height > 0 else { return [] }
            return [ImageProcessors.Resize(
                size: targetSize,
                unit: .points,
                contentMode: contentMode == .fit ? .aspectFit : .aspectFill,
                upscale: false
            )]
        }()
        LazyImage(request: ImageRequest.eh(url, referer: referer, galleryID: galleryID, processors: processors)) { state in
            if let image = state.image {
                image.resizable().aspectRatio(contentMode: contentMode)
            } else if state.error != nil {
                placeholder(systemName: "photo.badge.exclamationmark")
            } else {
                placeholder(systemName: "photo")
            }
        }
        .clipped()
    }

    private func placeholder(systemName: String) -> some View {
        ZStack {
            Rectangle().fill(.quaternary)
            Image(systemName: systemName).foregroundStyle(.secondary)
        }
    }
}

/// 预览缩略图（雪碧图自动裁剪）
struct PreviewThumbnail: View {
    let preview: GalleryPreview
    var referer: String?

    var body: some View {
        let processors: [any ImageProcessing] = preview.clip.map {
            [SpriteCropProcessor(x: $0.x, y: $0.y, width: $0.width, height: $0.height)]
        } ?? []
        LazyImage(request: ImageRequest.eh(preview.imageUrl, referer: referer, processors: processors)) { state in
            if let image = state.image {
                image.resizable().aspectRatio(contentMode: .fit)
            } else {
                Rectangle().fill(.quaternary)
                    .aspectRatio(aspect, contentMode: .fit)
                    .overlay { if state.error != nil { Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary) } }
            }
        }
    }

    private var aspect: CGFloat {
        if let c = preview.clip, c.height > 0 { return CGFloat(c.width) / CGFloat(c.height) }
        return 0.7
    }
}
