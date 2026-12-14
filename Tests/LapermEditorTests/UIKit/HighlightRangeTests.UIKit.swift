#if canImport(UIKit)
import Testing
import UIKit
@testable import LapermEditor
@testable import LapermCore

/// CJK 文字がマークアップより前にある行で、フォント(storage)と色(rendering)が
/// 正しい UTF-16 位置に適用されること(シミュレータ検証で色ズレが疑われたための回帰確認)。
@MainActor @Test func cjkBeforeMarkupKeepsAttributeRangesAligned() {
    // 本0 文1 sp2 *3 *4 強5 調6 *7 *8 sp9 `10 c11 o12 d13 e14 `15
    let textView = makeLaidOutTextView("本文 **強調** `code`")
    let storage = textView.textContentStorage!.textStorage!
    let strong = MarkdownTheme.default.bodyFont.lapermAdding(.bold)
    #expect(storage.attribute(.font, at: 5, effectiveRange: nil) as? UIFont == strong)
    #expect(storage.attribute(.font, at: 6, effectiveRange: nil) as? UIFont == strong)
    #expect(storage.attribute(.font, at: 11, effectiveRange: nil) as? UIFont == MarkdownTheme.default.bodyFont)
    let plan = textView.markdownHighlighter.currentPlan
    #expect(plan.spans.contains { $0.kind == .strong && $0.range == NSRange(location: 3, length: 6) }
            || plan.spans.contains { $0.kind == .strong && $0.range == NSRange(location: 5, length: 2) },
            "\(plan.spans)")
    #expect(plan.spans.contains { $0.kind == .inlineCode && $0.range.location == 10 }, "\(plan.spans)")

    // iOS では色も storage 側属性(UITextView の renderingAttributes 描画ズレ回避)
    func color(at offset: Int) -> UIColor? {
        storage.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? UIColor
    }
    #expect(color(at: 3) == MarkdownTheme.default.renderingColor(for: .syntaxMarker))
    #expect(color(at: 11) == MarkdownTheme.default.renderingColor(for: .inlineCode), "\(String(describing: color(at: 11)))")
    #expect(color(at: 5) == MarkdownTheme.default.bodyColor)
}

@MainActor @Test func linkWithCJKTextGetsLinkColorAcrossWholeRange() {
    let md = "[インラインリンク](https://example.com/inline)"
    let textView = makeLaidOutTextView(md)
    let plan = textView.markdownHighlighter.currentPlan
    #expect(plan.links.first?.range == NSRange(location: 0, length: (md as NSString).length), "\(plan.links)")
    let storage = textView.textContentStorage!.textStorage!
    func color(at offset: Int) -> UIColor? {
        storage.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? UIColor
    }
    // リンクテキスト(1...8)はすべてリンク色。"[" と "](url)" は Syntax Marker 色(ADR 0015 でリンクの括弧もマーカー)。
    for offset in 1...8 {
        #expect(color(at: offset) == MarkdownTheme.default.renderingColor(for: .link), "offset \(offset)")
    }
    #expect(color(at: 0) == MarkdownTheme.default.renderingColor(for: .syntaxMarker))
    #expect(color(at: 9) == MarkdownTheme.default.renderingColor(for: .syntaxMarker))
    #expect(color(at: storage.length - 1) == MarkdownTheme.default.renderingColor(for: .syntaxMarker))
}
#endif

#if canImport(UIKit)
/// 複数行 + CJK 文書で、3 行目以降の属性位置がずれないこと。
/// 3 行目はリスト項目直後の遅延継続行(桁補正の対象)にしてある。
@MainActor @Test func multiLineCJKDocumentKeepsAttributeRangesAligned() {
    let md = """
    # 見出し
    - [ ] タスク
    本文 **強調** `code`
    [インラインリンク](https://example.com/inline)
    > 引用

    ## 次の見出し
    末尾
    """
    let textView = makeLaidOutTextView(md)
    let ns = md as NSString
    let storage = textView.textContentStorage!.textStorage!
    #expect(storage.string == md)
    let strongRange = ns.range(of: "強調")
    let codeRange = ns.range(of: "code")
    let linkRange = ns.range(of: "インラインリンク")
    let strong = MarkdownTheme.default.bodyFont.lapermAdding(.bold)
    #expect(storage.attribute(.font, at: strongRange.location, effectiveRange: nil) as? UIFont == strong)
    #expect(storage.attribute(.font, at: strongRange.location + 1, effectiveRange: nil) as? UIFont == strong)
    #expect(storage.attribute(.font, at: codeRange.location, effectiveRange: nil) as? UIFont == MarkdownTheme.default.bodyFont)
    #expect(storage.attribute(.foregroundColor, at: codeRange.location, effectiveRange: nil) as? UIColor
            == MarkdownTheme.default.renderingColor(for: .inlineCode))
    #expect(storage.attribute(.foregroundColor, at: strongRange.location + 1, effectiveRange: nil) as? UIColor
            == MarkdownTheme.default.bodyColor)
    #expect(storage.attribute(.foregroundColor, at: linkRange.location + 2, effectiveRange: nil) as? UIColor
            == MarkdownTheme.default.renderingColor(for: .link))
    var runs: [String] = []
    storage.enumerateAttributes(in: ns.range(of: "本文 **強調** `code`")) { attributes, range, _ in
        let font = (attributes[.font] as? UIFont)?.fontName ?? "-"
        let color = (attributes[.foregroundColor] as? UIColor).map { "\($0)" } ?? "-"
        runs.append("\(ns.substring(with: range)) font=\(font) color=\(color)")
    }
    #expect(runs.count >= 5, Comment(rawValue: runs.joined(separator: "\n")))
}
#endif
