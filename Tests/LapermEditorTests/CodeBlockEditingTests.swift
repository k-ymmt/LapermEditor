#if os(macOS)
import AppKit
import Testing
@testable import LapermEditor

// コードブロックの中ではリストの編集支援(継続・ネスト・マーカーの削除・チェックボックス)を効かせない。
// EditingAssistant は行単位の走査なので、コードの `- ` や `[ ]` もリストに見える。

@MainActor
private func makeEditingTextView(_ markdown: String, caret: Int) -> MarkdownTextView {
    let textView = MarkdownTextView()
    textView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    textView.string = markdown
    textView.highlightAll()
    textView.setSelectedRange(NSRange(location: caret, length: 0))
    return textView
}

@MainActor @Test func newlineInsideCodeBlockDoesNotContinueList() {
    let textView = makeEditingTextView("```\n- item\n```", caret: 10)
    textView.insertNewline(nil)
    #expect(textView.string == "```\n- item\n\n```")
}

@MainActor @Test func newlineInsideCodeBlockKeepsIndentation() {
    let textView = makeEditingTextView("```\n    let a = 1\n```", caret: 17)
    textView.insertNewline(nil)
    #expect(textView.string == "```\n    let a = 1\n    \n```")
    #expect(textView.selectedRange() == NSRange(location: 22, length: 0))
}

@MainActor @Test func tabInsideCodeBlockInsertsTab() {
    let textView = makeEditingTextView("```\n- item\n```", caret: 10)
    textView.insertTab(nil)
    #expect(textView.string == "```\n- item\t\n```")
}

@MainActor @Test func backspaceAfterMarkerInsideCodeBlockDeletesOneCharacter() {
    let textView = makeEditingTextView("```\n- item\n```", caret: 6)
    textView.deleteBackward(nil)
    #expect(textView.string == "```\n-item\n```")
}

@MainActor @Test func checkboxInsideCodeBlockDoesNotToggle() {
    let textView = makeEditingTextView("```\n- [ ] task\n```", caret: 0)
    #expect(textView.engine.toggleCheckboxCommand(text: textView.string as NSString, at: 7) == nil)
    let outside = makeEditingTextView("- [ ] task", caret: 0)
    #expect(outside.engine.toggleCheckboxCommand(text: outside.string as NSString, at: 3) != nil)
}

@MainActor @Test func newlineOutsideCodeBlockStillContinuesList() {
    let textView = makeEditingTextView("```\ncode\n```\n- item", caret: 19)
    textView.insertNewline(nil)
    #expect(textView.string == "```\ncode\n```\n- item\n- ")
}

@MainActor @Test func backspaceAfterListMarkerRemovesIt() {
    let textView = makeEditingTextView("- item\n- ", caret: 9)
    textView.deleteBackward(nil)
    #expect(textView.string == "- item\n")
}
#endif
