#if canImport(UIKit)
import Testing
import UIKit
@testable import LapermEditor

// 入力属性(typingAttributes)は、キャレットに打つ文字が次のハイライトで受け取る装飾にそろう。
// UITextView は選択変更のときにしか入力属性を取り直さないので、ハイライトが前の文字の属性を変えても古いまま残り、
// IME の未確定文字(変換中はハイライトを見送る)が確定まで見出しの大きさや記号の色で描かれていた。

@MainActor
private func type(_ input: String, into textView: MarkdownTextView) {
    for character in input {
        textView.insertText(String(character))
        textView.highlightNow()
    }
}

@MainActor
private func markedFont(_ textView: MarkdownTextView, at location: Int) -> UIFont? {
    textView.textStorage.attribute(.font, at: location, effectiveRange: nil) as? UIFont
}

private var bodyFont: UIFont { MarkdownTheme.default.bodyFont }
private var h2Font: UIFont? { MarkdownTheme.default.style(for: .heading(level: 2))?.font }

@MainActor @Test func newlineAfterHeadingTypedThroughIMEUsesBodyFont() {
    let textView = MarkdownTextView()
    let window = hostInWindow(textView)
    defer { window.isHidden = true }
    type("## ", into: textView)
    // 見出しの本文を IME で入力して確定する
    textView.setMarkedText("みだし", selectedRange: NSRange(location: 3, length: 0))
    #expect(markedFont(textView, at: 3) == h2Font)
    textView.insertText("見出し")
    textView.highlightNow()
    type("\n", into: textView)
    #expect(textView.typingAttributes[.font] as? UIFont == bodyFont)
    textView.setMarkedText("ほんぶん", selectedRange: NSRange(location: 4, length: 0))
    #expect(markedFont(textView, at: 7) == bodyFont)
    #expect(textView.textStorage.attribute(.foregroundColor, at: 7, effectiveRange: nil) as? UIColor
        == MarkdownTheme.default.bodyColor)
}

@MainActor @Test func newlineAfterCaretMovedToHeadingEndUsesBodyFont() {
    let textView = MarkdownTextView()
    let window = hostInWindow(textView)
    defer { window.isHidden = true }
    type("## Foo\nbody", into: textView)
    // 見出しの行末へキャレットを戻してから改行する
    textView.selectedRange = NSRange(location: 6, length: 0)
    type("\n", into: textView)
    textView.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0))
    #expect(markedFont(textView, at: 7) == bodyFont)
}

@MainActor @Test func typingAfterClosingMarkerUsesBodyColor() {
    let textView = MarkdownTextView()
    let window = hostInWindow(textView)
    defer { window.isHidden = true }
    type("a **bold**", into: textView)
    textView.selectedRange = NSRange(location: 0, length: 0)
    textView.selectedRange = NSRange(location: 10, length: 0)
    textView.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0))
    #expect(textView.textStorage.attribute(.foregroundColor, at: 10, effectiveRange: nil) as? UIColor
        == MarkdownTheme.default.bodyColor)
    #expect(markedFont(textView, at: 10) == bodyFont)
}
#endif
