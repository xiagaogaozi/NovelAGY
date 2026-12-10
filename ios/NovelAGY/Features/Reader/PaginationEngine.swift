import UIKit

struct PageSlice: Equatable {
    let pageIndex: Int
    let range: NSRange
    let attributedText: NSAttributedString
}

struct TextSelectionPayload {
    let selectedText: String
    let globalOffset: Int
    let contextBefore: String
    let contextAfter: String

    static func build(from fullText: String, globalRange: NSRange) -> TextSelectionPayload? {
        let ns = fullText.replacingOccurrences(of: "\r\n", with: "\n") as NSString
        let loc = max(0, min(globalRange.location, ns.length))
        let len = max(0, min(globalRange.length, ns.length - loc))
        guard len > 0 else { return nil }
        let bStart = max(0, loc - 120), aStart = min(ns.length, loc + len)
        return TextSelectionPayload(
            selectedText: ns.substring(with: NSRange(location: loc, length: len)),
            globalOffset: loc,
            contextBefore: ns.substring(with: NSRange(location: bStart, length: max(0, loc - bStart))),
            contextAfter: ns.substring(with: NSRange(location: aStart, length: min(120, ns.length - aStart)))
        )
    }
}

/// 高性能分页引擎：内置线程安全 16 章 LRU 缓存 + 后台异步分页，切章命中缓存 < 0.1ms。
enum PaginationEngine {
    private static let cacheLock = NSLock()
    private static var lruKeys: [String] = []
    private static var lruMap: [String: [PageSlice]] = [:]
    private static let maxCacheEntries = 16

    static func isChapterHeadingLine(_ line: String, chapterTitle: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 48 else { return false }
        let title = chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty && (t == title || t.contains(title) || title.contains(t)) { return true }
        return t.hasPrefix("第") && (t.contains("章") || t.contains("节") || t.contains("回") || t.contains("卷"))
    }

    private static func cacheKey(
        text: String, title: String, size: CGSize, fontSize: CGFloat, lineSpacing: CGFloat,
        paragraphSpacing: CGFloat, firstLineIndent: Bool, colorHex: Int
    ) -> String {
        "\(title.hashValue)|\(text.count)|\(text.hashValue)|\(Int(size.width))x\(Int(size.height))|\(Int(fontSize * 10))|\(Int(lineSpacing * 10))|\(Int(paragraphSpacing * 10))|\(firstLineIndent ? 1 : 0)|\(colorHex)"
    }

    static func paginateAsync(
        text: String, chapterTitle: String, containerSize: CGSize, fontSize: CGFloat,
        lineSpacing: CGFloat, paragraphSpacing: CGFloat, firstLineIndent: Bool, textColor: UIColor
    ) async -> [PageSlice] {
        await Task.detached(priority: .userInitiated) {
            paginate(
                text: text, chapterTitle: chapterTitle, containerSize: containerSize, fontSize: fontSize,
                lineSpacing: lineSpacing, paragraphSpacing: paragraphSpacing, firstLineIndent: firstLineIndent, textColor: textColor
            )
        }.value
    }

    static func paginate(
        text: String, chapterTitle: String, containerSize: CGSize, fontSize: CGFloat,
        lineSpacing: CGFloat, paragraphSpacing: CGFloat, firstLineIndent: Bool, textColor: UIColor
    ) -> [PageSlice] {
        guard containerSize.width > 40, containerSize.height > 40 else { return [] }
        let key = cacheKey(
            text: text, title: chapterTitle, size: containerSize, fontSize: fontSize,
            lineSpacing: lineSpacing, paragraphSpacing: paragraphSpacing, firstLineIndent: firstLineIndent,
            colorHex: textColor.hash
        )
        cacheLock.lock()
        if let hit = lruMap[key] {
            if let idx = lruKeys.firstIndex(of: key) { lruKeys.remove(at: idx) }
            lruKeys.append(key)
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()

        let computed = computeSlices(
            text: text, chapterTitle: chapterTitle, containerSize: containerSize, fontSize: fontSize,
            lineSpacing: lineSpacing, paragraphSpacing: paragraphSpacing, firstLineIndent: firstLineIndent, textColor: textColor
        )
        cacheLock.lock()
        lruMap[key] = computed
        lruKeys.append(key)
        if lruKeys.count > maxCacheEntries {
            let evicted = lruKeys.removeFirst()
            lruMap.removeValue(forKey: evicted)
        }
        cacheLock.unlock()
        return computed
    }

    private static func computeSlices(
        text: String, chapterTitle: String, containerSize: CGSize, fontSize: CGFloat,
        lineSpacing: CGFloat, paragraphSpacing: CGFloat, firstLineIndent: Bool, textColor: UIColor
    ) -> [PageSlice] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        if normalized.isEmpty {
            let empty = NSAttributedString(string: "（本章暂无内容）", attributes: [.font: UIFont.systemFont(ofSize: fontSize), .foregroundColor: textColor])
            return [PageSlice(pageIndex: 0, range: NSRange(location: 0, length: 0), attributedText: empty)]
        }

        let bodyPara = NSMutableParagraphStyle()
        bodyPara.lineSpacing = lineSpacing
        bodyPara.paragraphSpacing = paragraphSpacing
        bodyPara.firstLineHeadIndent = firstLineIndent ? fontSize * 2.0 : 0
        bodyPara.alignment = .justified

        let fullAttr = NSMutableAttributedString(string: normalized, attributes: [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: textColor,
            .paragraphStyle: bodyPara,
        ])

        // 1. 首行章节标题放大加粗且不缩进
        let fullNS = normalized as NSString
        var start = 0
        while start < fullNS.length, [10, 32, 9].contains(fullNS.character(at: start)) { start += 1 }
        if start < fullNS.length {
            let nl = fullNS.range(of: "\n", options: [], range: NSRange(location: start, length: fullNS.length - start))
            let end = nl.location != NSNotFound ? nl.location : fullNS.length
            let tRange = NSRange(location: start, length: end - start)
            if isChapterHeadingLine(fullNS.substring(with: tRange), chapterTitle: chapterTitle) {
                let tp = NSMutableParagraphStyle()
                tp.lineSpacing = lineSpacing; tp.paragraphSpacing = paragraphSpacing; tp.alignment = .left
                fullAttr.addAttributes([.font: UIFont.systemFont(ofSize: fontSize + 2, weight: .bold), .paragraphStyle: tp], range: tRange)
            }
        }

        // 2. 纯空行高度压至 0.1pt（保留 100% 字符偏移对齐）
        let emptyPara = NSMutableParagraphStyle()
        emptyPara.minimumLineHeight = 0.1; emptyPara.maximumLineHeight = 0.1
        let emptyAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 0.1), .paragraphStyle: emptyPara]
        var scan = 0
        while scan < fullNS.length {
            let lr = fullNS.lineRange(for: NSRange(location: scan, length: 0))
            if fullNS.substring(with: lr).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                fullAttr.addAttributes(emptyAttrs, range: lr)
            }
            scan = NSMaxRange(lr)
        }

        let storage = NSTextStorage(attributedString: fullAttr)
        let lm = NSLayoutManager()
        storage.addLayoutManager(lm)

        var slices: [PageSlice] = []
        var glyphOffset = 0, pageIdx = 0
        let totalGlyphs = lm.numberOfGlyphs
        while glyphOffset < totalGlyphs {
            let tc = NSTextContainer(size: containerSize)
            tc.lineFragmentPadding = 0
            lm.addTextContainer(tc)
            let gr = lm.glyphRange(for: tc)
            if gr.length == 0 { break }
            let cr = lm.characterRange(forGlyphRange: gr, actualGlyphRange: nil)
            let sub = NSMutableAttributedString(attributedString: fullAttr.attributedSubstring(from: cr))

            // 3. 跨页续接残段取消首行缩进
            if firstLineIndent && cr.location > 0 && fullNS.character(at: cr.location - 1) != 10 {
                let subNS = sub.string as NSString
                let nl = subNS.range(of: "\n")
                let cLen = nl.location != NSNotFound ? nl.location + 1 : subNS.length
                if cLen > 0, let p = (sub.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle {
                    p.firstLineHeadIndent = 0
                    sub.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: cLen))
                }
            }
            slices.append(PageSlice(pageIndex: pageIdx, range: cr, attributedText: sub))
            pageIdx += 1
            glyphOffset = NSMaxRange(gr)
        }
        return slices
    }
}
