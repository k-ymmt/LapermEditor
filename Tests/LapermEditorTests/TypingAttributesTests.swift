#if os(macOS)
import AppKit
import Testing
@testable import LapermEditor
@testable import LapermCore

// 入力属性(typingAttributes)は、キャレットに打つ文字が次のハイライトで受け取る装飾にそろう。
// IME の未確定文字は入力属性で描かれ、変換中はハイライトを見送るため、ずれていると確定まで誤った装飾で見える。

@MainActor
private func makeTypingTextView(_ markdown: String) -> MarkdownTextView {
    let textView = MarkdownTextView()
    textView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    textView.string = markdown
    textView.highlightAll()
    return textView
}

@MainActor
private func typingFont(_ textView: MarkdownTextView) -> NSFont? {
    textView.typingAttributes[.font] as? NSFont
}

private var bodyFont: NSFont { MarkdownTheme.default.bodyFont }
private var h2Font: NSFont? { MarkdownTheme.default.style(for: .heading(level: 2))?.font }

@MainActor @Test func typingAfterHeadingMarkerUsesHeadingFont() {
    let textView = makeTypingTextView("## ")
    textView.setSelectedRange(NSRange(location: 3, length: 0))
    #expect(typingFont(textView) == h2Font)
    // 未確定の文字も見出しの大きさで描かれる
    textView.setMarkedText(
        "みだし", selectedRange: NSRange(location: 3, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0))
    let marked = textView.textStorage!.attribute(.font, at: 3, effectiveRange: nil) as? NSFont
    #expect(marked == h2Font)
}

@MainActor @Test func newlineAfterHeadingTypesBodyFont() {
    let textView = makeTypingTextView("## Foo")
    textView.setSelectedRange(NSRange(location: 6, length: 0))
    #expect(typingFont(textView) == h2Font)
    textView.insertNewline(nil)
    textView.highlightNow()
    #expect(typingFont(textView) == bodyFont)
    textView.setMarkedText(
        "ほんぶん", selectedRange: NSRange(location: 4, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0))
    let marked = textView.textStorage!.attribute(.font, at: 7, effectiveRange: nil) as? NSFont
    #expect(marked == bodyFont)
}

@MainActor @Test func caretMovedToNextLineAfterHeadingTypesBodyFont() {
    let textView = makeTypingTextView("## Foo\nbody")
    textView.setSelectedRange(NSRange(location: 6, length: 0))
    textView.setSelectedRange(NSRange(location: 7, length: 0))
    #expect(typingFont(textView) == bodyFont)
}

@MainActor @Test func setextUnderlineEndTypesBodyFont() {
    let textView = makeTypingTextView("Title\n===")
    textView.setSelectedRange(NSRange(location: 5, length: 0))
    #expect(typingFont(textView) == MarkdownTheme.default.style(for: .heading(level: 1))?.font)
    textView.setSelectedRange(NSRange(location: 9, length: 0))
    #expect(typingFont(textView) == bodyFont)
}

@MainActor @Test func typingAfterClosingEmphasisIsPlain() {
    let textView = makeTypingTextView("a **bold** b")
    textView.setSelectedRange(NSRange(location: 10, length: 0))
    #expect(typingFont(textView) == bodyFont)
    // 強調の内側では太字
    textView.setSelectedRange(NSRange(location: 6, length: 0))
    #expect(typingFont(textView) == bodyFont.lapermAdding(.bold))
}

@MainActor @Test func typingAfterClosingStrikethroughHasNoStrikethrough() {
    let textView = makeTypingTextView("a ~~del~~")
    textView.setSelectedRange(NSRange(location: 9, length: 0))
    #expect(textView.typingAttributes[.strikethroughStyle] == nil)
    textView.setSelectedRange(NSRange(location: 5, length: 0))
    #expect(textView.typingAttributes[.strikethroughStyle] as? Int == NSUnderlineStyle.single.rawValue)
}

@MainActor @Test func typingInsideCodeBlockUsesCodeFont() {
    let codeFont = MarkdownTheme.default.style(for: .codeBlock)?.font
    let textView = makeTypingTextView("```\ncode\n```\n")
    textView.setSelectedRange(NSRange(location: 8, length: 0))
    #expect(typingFont(textView) == (codeFont ?? bodyFont))
    textView.setSelectedRange(NSRange(location: 13, length: 0))
    #expect(typingFont(textView) == bodyFont)
}

@MainActor @Test func typingAttributesAreLeftAloneDuringMarkedText() {
    let textView = makeTypingTextView("## ")
    textView.setSelectedRange(NSRange(location: 3, length: 0))
    textView.setMarkedText(
        "か", selectedRange: NSRange(location: 1, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0))
    textView.typingAttributes[.font] = NSFont.systemFont(ofSize: 5)
    textView.engine.refreshTypingAttributes()
    #expect(typingFont(textView) == NSFont.systemFont(ofSize: 5))
}
#endif
