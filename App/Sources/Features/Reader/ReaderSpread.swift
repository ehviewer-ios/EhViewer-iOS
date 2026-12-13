import UIKit
import EhStorage

extension EhSettings {
    /// 仅 iPad 使用，保留原有的单页默认值。
    var landscapeSpreads: Bool {
        get { bool("ios_landscape_spreads", false) }
        set { setBool("ios_landscape_spreads", newValue) }
    }
}

/// 书页编号从零开始。翻页按整屏移动，每页仍独立缩放、重试和分享。
struct ReaderSpread {
    let pages: Int
    let rtl: Bool
    let columns: Int

    init(pages: Int, config: ReaderConfig, size: CGSize, idiom: UIUserInterfaceIdiom) {
        self.pages = pages
        rtl = config.isRTL
        columns = config.landscapeSpreads && idiom == .pad && size.width >= 700 && size.width > size.height
            && config.direction != .topToBottom && pages > 1 ? 2 : 1
    }

    var count: Int { (pages + columns - 1) / columns }

    func screen(for page: Int) -> Int {
        rtl ? count - 1 - page / columns : page / columns
    }

    func firstPage(on screen: Int) -> Int {
        (rtl ? count - 1 - screen : screen) * columns
    }

    /// 奇数尾页留空半屏，保证反向阅读的第一页始终在最右边。
    func insets(itemWidth: CGFloat) -> UIEdgeInsets {
        let blank = pages % columns == 0 ? 0 : itemWidth
        return UIEdgeInsets(top: 0, left: rtl ? blank : 0, bottom: 0, right: rtl ? 0 : blank)
    }

    static func pageLabel(_ page: Int, pages: Int, paired: Bool) -> String {
        let first = paired ? page / 2 * 2 : page
        return paired && first + 1 < pages ? "\(first + 1)–\(first + 2)" : "\(first + 1)"
    }
}
