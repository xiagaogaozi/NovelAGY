import UIKit

struct PageSlice: Equatable {
    let pageIndex: Int
    let range: NSRange
    let attributedText: NSAttributedString
}

enum PaginationEngine {
    static func paginate(
        text: String,
        containerSize: CGSize,
        fontSize: CGFloat,
        lineSpacing: CGFloat,
        paragraphSpacing: CGFloat,
        firstLineIndent: Bool,
        textColor: UIColor
    ) -> [PageSlice] {
        guard containerSize.width > 40, containerSize.height > 40 else {
            return []
        }

        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        if normalized.isEmpty {
            let emptyAttr = NSAttributedString(string: "（本章暂无内容）", attributes: [
                .font: UIFont.systemFont(ofSize: fontSize),
                .foregroundColor: textColor,
            ])
            return [PageSlice(pageIndex: 0, range: NSRange(location: 0, length: 0), attributedText: emptyAttr)]
        }

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = lineSpacing
        paragraphStyle.paragraphSpacing = paragraphSpacing
        paragraphStyle.firstLineHeadIndent = firstLineIndent ? (fontSize * 2.0) : 0
        paragraphStyle.alignment = .justified

        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: textColor,
            .paragraphStyle: paragraphStyle,
        ]

        let fullAttr = NSAttributedString(string: normalized, attributes: attributes)
        let storage = NSTextStorage(attributedString: fullAttr)
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)

        var slices: [PageSlice] = []
        var glyphOffset = 0
        let totalGlyphs = layoutManager.numberOfGlyphs
        var pageIndex = 0

        while glyphOffset < totalGlyphs {
            let container = NSTextContainer(size: containerSize)
            container.lineFragmentPadding = 0
            layoutManager.addTextContainer(container)

            let glyphRange = layoutManager.glyphRange(for: container)
            if glyphRange.length == 0 {
                break
            }
            let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
            let subAttr = fullAttr.attributedSubstring(from: charRange)
            slices.append(PageSlice(pageIndex: pageIndex, range: charRange, attributedText: subAttr))
            pageIndex += 1
            glyphOffset = NSMaxRange(glyphRange)
        }

        return slices
    }
}
