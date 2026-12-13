import SwiftUI
import PhotosUI
import UIKit
import ImageIO
import EhCore

/// 以图搜图：从相册选图 + 选项，生成 `.imageSearch` 模式的列表条件。对应 Android `ImageSearchLayout`
struct ImageSearchSheet: View {
    @Environment(\.dismiss) private var dismiss

    var onSearch: (ListUrlBuilder) -> Void

    @State private var item: PhotosPickerItem?
    @State private var image: UIImage?
    @State private var imageData: Data?
    @State private var loading = false
    @State private var loadTask: Task<Void, Never>?
    @State private var errorText: String?
    @State private var similarityScan = true
    @State private var onlyCovers = false
    @State private var showExpunged = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    PhotosPicker(selection: $item, matching: .images, photoLibrary: .shared()) { [image, loading] in
                        ZStack {
                            if let image {
                                Image(uiImage: image)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(maxHeight: 240)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .overlay(alignment: .bottom) {
                                        if !loading {
                                            Label("更换图片", systemImage: "photo.badge.arrow.down")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 10).padding(.vertical, 5)
                                                .background(.black.opacity(0.6), in: Capsule())
                                                .padding(8)
                                        }
                                    }
                                    .overlay {
                                        if loading {
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .fill(.black.opacity(0.4))
                                                .overlay { ProgressView().tint(.white) }
                                        }
                                    }
                            } else {
                                VStack(spacing: 8) {
                                    if loading {
                                        ProgressView()
                                            .controlSize(.large)
                                        Text("正在读取图片…")
                                    } else {
                                        Image(systemName: "photo.on.rectangle.angled")
                                            .font(.largeTitle)
                                            .accessibilityHidden(true)
                                        Text("选择图片")
                                    }
                                }
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, minHeight: 160)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(image == nil ? "选择图片" : "更换图片"))
                    if let errorText {
                        Text(errorText).font(.footnote).foregroundStyle(.red)
                    }
                }

                Section {
                    Toggle("相似扫描", isOn: $similarityScan)
                    Toggle("只搜索封面", isOn: $onlyCovers)
                    Toggle("显示已删除的画廊", isOn: $showExpunged)
                } footer: {
                    Text("相似扫描可以找到经过缩放或轻微修改的图片。")
                }
            }
            .interactiveDismissDisabled(imageData != nil || loading)
            .navigationTitle("以图搜图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("搜索") { submit() }
                        .disabled(imageData == nil || loading)
                }
            }
            .onChange(of: item) { _, newItem in
                loadTask?.cancel()
                loadTask = Task { await load(newItem) }
            }
            .onDisappear { loadTask?.cancel() }
        }
    }

    private func load(_ item: PhotosPickerItem?) async {
        guard let item else { return }
        loading = true
        errorText = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                guard !Task.isCancelled else { return }
                errorText = "无法读取图片"
                return
            }
            guard !Task.isCancelled else { return }
            let encoded = await Task.detached(priority: .userInitiated) { () -> (UIImage, Data)? in
                Self.prepareSearchImage(from: data)
            }.value
            guard !Task.isCancelled else { return }
            guard let (ui, jpeg) = encoded else {
                errorText = "无法读取图片"
                return
            }
            image = ui
            imageData = jpeg
        } catch {
            guard !Task.isCancelled else { return }
            errorText = "无法读取图片：\(error.localizedDescription)"
        }
    }

    /// 后台解码并限制长边至 2048px 后转为 JPEG，避免高像素照片卡顿、内存峰值过高或超出上传限制
    private nonisolated static func prepareSearchImage(from data: Data) -> (UIImage, Data)? {
        let ui: UIImage
        if let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048,
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                ui = UIImage(cgImage: cg)
            } else if let fallback = UIImage(data: data) {
                ui = fallback
            } else {
                return nil
            }
        } else if let fallback = UIImage(data: data) {
            ui = fallback
        } else {
            return nil
        }
        return (ui, ui.jpegData(compressionQuality: 0.85) ?? data)
    }

    private func submit() {
        guard let imageData else { return }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("image-search-\(UUID().uuidString).jpg")
        do {
            try imageData.write(to: url, options: .atomic)
        } catch {
            errorText = "无法写入临时文件：\(error.localizedDescription)"
            return
        }
        var b = ListUrlBuilder()
        b.mode = .imageSearch
        b.imagePath = url.path
        b.useSimilarityScan = similarityScan
        b.onlySearchCovers = onlyCovers
        b.showExpunged = showExpunged
        onSearch(b)
        dismiss()
    }
}
