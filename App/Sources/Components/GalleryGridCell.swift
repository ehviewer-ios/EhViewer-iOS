import SwiftUI
import EhCore

/// 画廊网格单元：固定比例封面（分类、收藏、下载状态、语言/页数叠加在封面上）+ 标题 + 评分。
/// 对应 Android `GalleryAdapter`（缩略图模式 grid item）。
/// 放在 `LazyVGrid(columns: [GridItem(.adaptive(minimum: GalleryCellStyle.gridMinimumWidth(for:)))])` 中自适应多列。
/// `accessory` 为封面底部的叠加插槽（如下载进度条）。
struct GalleryGridCell<Accessory: View>: View {
    @Environment(AppModel.self) private var model

    let info: GalleryInfo
    var showsTitle: Bool
    /// 下载状态角标（与右下角元信息同行排布，不顶起元信息胶囊）
    var downloadState: Int?
    /// 多选编辑态：描边与勾选仅作用于封面容器，避免压住下方标题与心形角标
    var isEditing: Bool
    var isSelected: Bool
    private let accessory: Accessory

    init(info: GalleryInfo, showsTitle: Bool = true, downloadState: Int? = nil,
         isEditing: Bool = false, isSelected: Bool = false,
         @ViewBuilder accessory: () -> Accessory) {
        self.info = info
        self.showsTitle = showsTitle
        self.downloadState = downloadState
        self.isEditing = isEditing
        self.isSelected = isSelected
        self.accessory = accessory()
    }

    var body: some View {
        let resolved = model.resolved(info)
        VStack(alignment: .leading, spacing: 4) {
            Color.clear
                .aspectRatio(GalleryCellStyle.coverAspect, contentMode: .fit)
                .overlay { ThumbnailImage(url: resolved.thumb, referer: model.site.referer, galleryID: resolved.gid) }
                .overlay(alignment: .top) {
                    HStack(alignment: .top, spacing: 4) {
                        CategoryBadge(category: resolved.category, compact: true)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Spacer(minLength: 2)
                        if isEditing {
                            SelectionCheckmark(selected: isSelected)
                        } else if GalleryCellStyle.isFavorited(resolved) {
                            GalleryFavoriteMark(info: resolved, size: 11)
                                .padding(4)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                    }
                    .padding(4)
                }
                .overlay(alignment: .bottom) {
                    VStack(spacing: 0) {
                        let meta = GalleryCellStyle.metaText(resolved)
                        if downloadState != nil || !meta.isEmpty {
                            HStack(alignment: .bottom, spacing: 4) {
                                if let state = downloadState {
                                    GalleryDownloadBadge(state: state)
                                        .padding(4)
                                        .background(.ultraThinMaterial, in: Circle())
                                }
                                Spacer(minLength: 2)
                                if !meta.isEmpty {
                                    Text(meta)
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .lineLimit(1)
                                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 5).padding(.vertical, 2)
                                        .background(.black.opacity(0.55), in: Capsule())
                                }
                            }
                            .padding(4)
                        }
                        accessory
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    if isEditing, isSelected {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.accentColor, lineWidth: 3)
                    }
                }

            if showsTitle {
                Text(model.title(of: resolved))
                    .font(.caption)
                    .lineLimit(2, reservesSpace: true)
                    .foregroundStyle(.primary)
                RatingView(rating: resolved.rating, size: 10, color: resolved.rated ? .blue : .orange, userRated: resolved.rated)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

extension GalleryGridCell where Accessory == EmptyView {
    init(info: GalleryInfo, showsTitle: Bool = true, downloadState: Int? = nil,
         isEditing: Bool = false, isSelected: Bool = false) {
        self.init(info: info, showsTitle: showsTitle, downloadState: downloadState,
                  isEditing: isEditing, isSelected: isSelected) { EmptyView() }
    }
}

extension GalleryCellStyle {
    /// 根据缩略图尺寸设置（`EhSettings.thumbSize`：0 大 / 1 中 / 2 小）给出网格最小列宽
    static func gridMinimumWidth(for thumbSize: Int) -> CGFloat {
        switch thumbSize {
        case 0: return 150
        case 2: return 92
        default: return 115
        }
    }
}
