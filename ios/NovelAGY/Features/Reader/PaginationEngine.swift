import UIKit

struct PageSlice: Equatable {
    let pageIndex: Int
    let range: NSRange
    let attributedText: NSAttributedString
}

enum PaginationEngine {
    static func isChapterHeadingLine(_ line: String, chapterTitle: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 48 else { return false }
        let titleTrim = chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !titleTrim.isEmpty && (trimmed == titleTrim || trimmed.contains(titleTrim) || titleTrim.contains(trimmed)) {
            return true
        }
        if trimmed.hasPrefix("第") && (trimmed.contains("章") || trimmed.contains("节") || trimmed.contains("回") || trimmed.contains("卷")) {
            return true
        }
        return false
    }

    static func paginate(
        text: String,
        chapterTitle: String,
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

        let bodyPara = NSMutableParagraphStyle()
        bodyPara.lineSpacing = lineSpacing
        bodyPara.paragraphSpacing = paragraphSpacing
        bodyPara.firstLineHeadIndent = firstLineIndent ? (fontSize * 2.0) : 0
        bodyPara.alignment = .justified

        let fullAttr = NSMutableAttributedString(string: normalized, attributes: [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: textColor,
            .paragraphStyle: bodyPara,
        ])

        // 1. 识别正文首行章节标题：始终比正文大两号且加粗，不受首行缩进影响，其余排版一致
        let fullNS = normalized as NSString
        var firstNonEmptyStart = 0
        while firstNonEmptyStart < fullNS.length {
            let ch = fullNS.character(at: firstNonEmptyStart)
            if ch != 10 && ch != 32 && ch != 9 { break }
            firstNonEmptyStart += 1
        }
        if firstNonEmptyStart < fullNS.length {
            let lineEndRange = fullNS.range(of: "\n", options: [], range: NSRange(location: firstNonEmptyStart, length: fullNS.length - firstNonEmptyStart))
            let lineEnd = (lineEndRange.location != NSNotFound) ? lineEndRange.location : fullNS.length
            let titleRange = NSRange(location: firstNonEmptyStart, length: lineEnd - firstNonEmptyStart)
            let firstLineText = fullNS.substring(with: titleRange)
            if isChapterHeadingLine(firstLineText, chapterTitle: chapterTitle) {
                let titlePara = NSMutableParagraphStyle()
                titlePara.lineSpacing = lineSpacing
                titlePara.paragraphSpacing = paragraphSpacing
                titlePara.firstLineHeadIndent = 0
                titlePara.alignment = .left
                fullAttr.addAttributes([
                    .font: UIFont.systemFont(ofSize: fontSize + 2, weight: .bold),
                    .paragraphStyle: titlePara,
                ], range: titleRange)
            }
        }

        // 2. 压缩纯空行高度至 0.1pt（零字符删减，保持 100% 原文偏移对齐，同时让段距滑块可缩至极短）
        let collapsedEmptyPara = NSMutableParagraphStyle()
        collapsedEmptyPara.lineSpacing = 0
        collapsedEmptyPara.paragraphSpacing = 0
        collapsedEmptyPara.minimumLineHeight = 0.1
        collapsedEmptyPara.maximumLineHeight = 0.1
        collapsedEmptyPara.firstLineHeadIndent = 0

        var scanIdx = 0
        while scanIdx < fullNS.length {
            let lineRange = fullNS.lineRange(for: NSRange(location: scanIdx, length: 0))
            let lineStr = fullNS.substring(with: lineRange)
            if lineStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                fullAttr.addAttributes([
                    .font: UIFont.systemFont(ofSize: 0.1),
                    .paragraphStyle: collapsedEmptyPara,
                ], range: lineRange)
            }
            scanIdx = NSMaxRange(lineRange)
        }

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
            let mutableSub = NSMutableAttributedString(attributedString: fullAttr.attributedSubstring(from: charRange))

            // 3. 修复跨页残段误缩进：若本页第 0 个字符的前一个原文字符不是换行符 '\n'，
            //    说明首段是上一页没写完的续接段落，取消该残段的首行缩进！
            if firstLineIndent && charRange.location > 0 && fullNS.character(at: charRange.location - 1) != 10 {
                let subNS = mutableSub.string as NSString
                let firstNewline = subNS.range(of: "\n")
                let contLen = (firstNewline.location != NSNotFound) ? (firstNewline.location + 1) : subNS.length
                if contLen > 0 {
                    let contRange = NSRange(location: 0, length: contLen)
                    if let existingPara = mutableSub.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
                       let copiedPara = existingPara.mutableCopy() as? NSMutableParagraphStyle {
                        copiedPara.firstLineHeadIndent = 0
                        mutableSub.addAttribute(.paragraphStyle, value: copiedPara, range: contRange)
                    }
                }
            }

            slices.append(PageSlice(pageIndex: pageIndex, range: charRange, attributedText: mutableSub))
            pageIndex += 1
            glyphOffset = NSMaxRange(glyphRange)
        }

        return slices
    }
}
