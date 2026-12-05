import SwiftUI

/// 星级显示（0–5，支持半星）
struct RatingView: View {
    let rating: Float
    /// 默认字号下的星星尺寸，随动态字体缩放
    var size: CGFloat = 11
    var color: Color = .orange
    /// 当前用户已评分（星星颜色区分之外，读屏也会说明）
    var userRated: Bool = false
    @ScaledMetric(relativeTo: .caption) private var scale: CGFloat = 1

    var body: some View {
        let effectiveSize = min(size * scale, size * 1.45)
        HStack(spacing: 1) {
            ForEach(0..<5, id: \.self) { i in
                Image(systemName: symbol(for: i))
                    .font(.system(size: effectiveSize))
                    .foregroundStyle(color)
            }
        }
        .accessibilityElement()
        .accessibilityLabel(Text("评分 \(String(format: "%.1f", rating))" + (userRated ? "，已评分" : "")))
    }

    private func symbol(for i: Int) -> String {
        let v = rating - Float(i)
        if v >= 0.75 { return "star.fill" }
        if v >= 0.25 { return "star.leadinghalf.filled" }
        return "star"
    }
}

/// 可交互评分（0.5 步进），用于评分对话框
struct RatingPicker: View {
    @Binding var rating: Float
    var size: CGFloat = 34

    var body: some View {
        RatingView(rating: rating, size: size)
            .padding(.vertical, 6)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .overlay {
                // 直接测量 RatingView 实际渲染宽度，避免按字号公式估算导致星星落点横向偏移
                GeometryReader { geo in
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                            let width = max(geo.size.width, 1)
                            let x = min(max(value.location.x, 0), width)
                            let raw = Float(x / width * 5)
                            rating = max(0.5, (raw * 2).rounded(.up) / 2)
                        })
                }
            }
            .accessibilityRepresentation {
                Slider(value: Binding(get: { Double(rating) }, set: { rating = Float($0) }), in: 0.5...5, step: 0.5) {
                    Text("评分")
                }
                .accessibilityValue(Text(String(format: "%.1f 星", rating)))
            }
            .sensoryFeedback(.selection, trigger: rating)
    }
}
