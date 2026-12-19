import Foundation
import Testing

@testable import LapermCore

private func newline(_ text: String, caret: Int) -> EditCommand? {
    EditingAssistant.newline(text: text as NSString, selection: NSRange(location: caret, length: 0))
}

// MARK: - リスト自動継続

@Test func continuesBulletList() {
    let command = newline("- item", caret: 6)
    #expect(command == EditCommand(
        replacementRange: NSRange(location: 6, length: 0),
        replacementString: "\n- ",
        selectedRange: NSRange(location: 9, length: 0)))
}

@Test func continuesEachBulletCharacter() {
    #expect(newline("* item", caret: 6)?.replacementString == "\n* ")
    #expect(newline("+ item", caret: 6)?.replacementString == "\n+ ")
}

@Test func continuesOrderedListWithIncrementedNumber() {
    #expect(newline("3. item", caret: 7)?.replacementString == "\n4. ")
    #expect(newline("9) item", caret: 7)?.replacementString == "\n10) ")
}

@Test func continuesTaskListUnchecked() {
    // チェック状態に関わらず未チェックで継続する
    #expect(newline("- [x] done", caret: 10)?.replacementString == "\n- [ ] ")
    #expect(newline("- [ ] todo", caret: 10)?.replacementString == "\n- [ ] ")
}

@Test func keepsIndentOnContinuation() {
    #expect(newline("  - child", caret: 9)?.replacementString == "\n  - ")
}

@Test func midLineEnterMovesTailToNewItem() {
    // カーソル以降のテキストは挿入されたマーカーの後ろに送られる
    let command = newline("- ab", caret: 3)
    #expect(command?.replacementRange == NSRange(location: 3, length: 0))
    #expect(command?.replacementString == "\n- ")
    #expect(command?.selectedRange == NSRange(location: 6, length: 0))
}

@Test func escapesListOnEmptyItem() {
    let command = newline("- item\n- ", caret: 9)
    #expect(command == EditCommand(
        replacementRange: NSRange(location: 7, length: 2),
        replacementString: "",
        selectedRange: NSRange(location: 7, length: 0)))
}

@Test func escapesIndentedEmptyItemEntirely() {
    // インデントを含む行内容全体を削除する(spec)
    let command = newline("- a\n  - ", caret: 8)
    #expect(command?.replacementRange == NSRange(location: 4, length: 4))
    #expect(command?.replacementString == "")
}

@Test func escapesEmptyTaskItem() {
    let command = newline("- [ ] ", caret: 6)
    #expect(command?.replacementRange == NSRange(location: 0, length: 6))
    #expect(command?.replacementString == "")
}

@Test func plainLineReturnsNil() {
    #expect(newline("plain", caret: 5) == nil)
}

@Test func caretBeforeMarkerContentReturnsNil() {
    // マーカーより前で Enter してもマーカーを分断しない
    #expect(newline("- item", caret: 1) == nil)
}

@Test func selectionReturnsNilForNewline() {
    #expect(EditingAssistant.newline(
        text: "- item", selection: NSRange(location: 0, length: 3)) == nil)
}

@Test func linkListItemIsNotTask() {
    // "[link](…)" の '[' をチェックボックス扱いしない → 通常のバレット継続
    #expect(newline("- [link](https://x)", caret: 19)?.replacementString == "\n- ")
}

private func indent(_ text: String, selection: NSRange) -> EditCommand? {
    EditingAssistant.indent(text: text as NSString, selection: selection)
}
private func outdent(_ text: String, selection: NSRange) -> EditCommand? {
    EditingAssistant.outdent(text: text as NSString, selection: selection)
}

private func insertion(_ text: String, selection: NSRange, typing: String) -> EditCommand? {
    EditingAssistant.insertion(text: text as NSString, selection: selection, typing: typing)
}

private func toggle(_ text: String, at offset: Int) -> EditCommand? {
    EditingAssistant.toggleCheckbox(text: text as NSString, at: offset)
}

// MARK: - チェックボックストグル

@Test func togglesUncheckedToChecked() {
    let command = toggle("- [ ] task", at: 3)
    #expect(command == EditCommand(
        replacementRange: NSRange(location: 3, length: 1),
        replacementString: "x",
        selectedRange: NSRange(location: 3, length: 1)))
}

@Test func togglesCheckedToUnchecked() {
    #expect(toggle("- [x] task", at: 2)?.replacementString == " ")
    #expect(toggle("- [X] task", at: 4)?.replacementString == " ")
}

@Test func togglesOnSecondLine() {
    let command = toggle("- [x] a\n- [ ] b", at: 11)
    #expect(command?.replacementRange == NSRange(location: 11, length: 1))
    #expect(command?.replacementString == "x")
}

@Test func offsetOutsideCheckboxReturnsNil() {
    #expect(toggle("- [ ] task", at: 0) == nil)  // バレット上
    #expect(toggle("- [ ] task", at: 7) == nil)  // 本文上
}

@Test func nonTaskLineReturnsNil() {
    #expect(toggle("- [link](https://x) a", at: 3) == nil)
    #expect(toggle("plain [ ] text", at: 7) == nil)
}

@Test func outOfBoundsOffsetReturnsNil() {
    #expect(toggle("- [ ]", at: 99) == nil)
}

// MARK: - Tab インデント

@Test func indentsListItemLineFromAnyCaretPosition() {
    let command = indent("- item", selection: NSRange(location: 4, length: 0))
    #expect(command == EditCommand(
        replacementRange: NSRange(location: 0, length: 6),
        replacementString: "    - item",
        selectedRange: NSRange(location: 8, length: 0)))
}

@Test func outdentRemovesUpToFourSpaces() {
    let command = outdent("    - item", selection: NSRange(location: 8, length: 0))
    #expect(command?.replacementString == "- item")
    #expect(command?.selectedRange == NSRange(location: 4, length: 0))
}

@Test func outdentRemovesFewerSpacesWhenShallow() {
    #expect(outdent("  - a", selection: NSRange(location: 4, length: 0))?.replacementString == "- a")
}

@Test func outdentAtColumnZeroReturnsNil() {
    #expect(outdent("- a", selection: NSRange(location: 2, length: 0)) == nil)
}

@Test func indentsAllSelectedListLines() {
    let command = indent("- a\n- b", selection: NSRange(location: 0, length: 7))
    #expect(command?.replacementString == "    - a\n    - b")
    #expect(command?.selectedRange == NSRange(location: 4, length: 11))
}

@Test func skipsNonListLinesInSelection() {
    let command = indent("- a\nplain\n- b", selection: NSRange(location: 0, length: 13))
    #expect(command?.replacementString == "    - a\nplain\n    - b")
}

@Test func indentOnPlainLineReturnsNil() {
    #expect(indent("plain", selection: NSRange(location: 3, length: 0)) == nil)
}

@Test func outdentOfFullySelectedIndentedLineClampsSelection() {
    // 選択が削除される空白の内側から始まっても、編集後テキスト長を超えない
    let command = outdent("    - a", selection: NSRange(location: 0, length: 7))
    #expect(command?.replacementString == "- a")
    #expect(command?.selectedRange == NSRange(location: 0, length: 3))
}

@Test func outdentSelectionStartingInsideRemovedWhitespaceStaysValid() {
    let command = outdent("    - a\n    - b\ntail", selection: NSRange(location: 1, length: 11))
    #expect(command?.replacementString == "- a\n- b\n")
    #expect(command?.selectedRange == NSRange(location: 0, length: 4))
}

// MARK: - ペア補完

@Test func wrapsSelectionWithAsterisk() {
    let command = insertion("bold text", selection: NSRange(location: 0, length: 4), typing: "*")
    #expect(command == EditCommand(
        replacementRange: NSRange(location: 0, length: 4),
        replacementString: "*bold*",
        selectedRange: NSRange(location: 1, length: 4)))
}

@Test func wrapsSelectionWithMatchingBracket() {
    #expect(insertion("text", selection: NSRange(location: 0, length: 4), typing: "[")?
        .replacementString == "[text]")
    #expect(insertion("text", selection: NSRange(location: 0, length: 4), typing: "(")?
        .replacementString == "(text)")
}

@Test func wrapsSelectionWithAllDelimiters() {
    for delimiter in ["*", "_", "`", "~"] {
        let command = insertion("x", selection: NSRange(location: 0, length: 1), typing: delimiter)
        #expect(command?.replacementString == "\(delimiter)x\(delimiter)")
    }
}

@Test func autoClosesBacktickBracketParen() {
    for (opening, closing) in [("`", "`"), ("[", "]"), ("(", ")")] {
        let command = insertion("", selection: NSRange(location: 0, length: 0), typing: opening)
        #expect(command?.replacementString == opening + closing)
        #expect(command?.selectedRange == NSRange(location: 1, length: 0))
    }
}

@Test func doesNotAutoCloseEmphasisCharacters() {
    // * _ ~ は日本語の文章中で誤発火しやすいため自動閉じ対象外(spec)
    for character in ["*", "_", "~"] {
        #expect(insertion("", selection: NSRange(location: 0, length: 0), typing: character) == nil)
    }
}

@Test func typesOverExistingClosingCharacter() {
    let command = insertion("()", selection: NSRange(location: 1, length: 0), typing: ")")
    #expect(command == EditCommand(
        replacementRange: NSRange(location: 1, length: 0),
        replacementString: "",
        selectedRange: NSRange(location: 2, length: 0)))
}

@Test func plainCharacterReturnsNil() {
    #expect(insertion("", selection: NSRange(location: 0, length: 0), typing: "a") == nil)
    #expect(insertion("", selection: NSRange(location: 0, length: 0), typing: "ab") == nil)
}

// MARK: - 空ペア削除

private func deleteBackward(_ text: String, selection: NSRange) -> EditCommand? {
    EditingAssistant.deleteBackward(text: text as NSString, selection: selection)
}

@Test func backspaceDeletesEmptyPair() {
    let command = deleteBackward("()", selection: NSRange(location: 1, length: 0))
    #expect(command == EditCommand(
        replacementRange: NSRange(location: 0, length: 2),
        replacementString: "",
        selectedRange: NSRange(location: 0, length: 0)))
}

@Test func backspaceDeletesEachAutoClosingPair() {
    #expect(deleteBackward("[]", selection: NSRange(location: 1, length: 0))?.replacementRange
        == NSRange(location: 0, length: 2))
    #expect(deleteBackward("``", selection: NSRange(location: 1, length: 0))?.replacementRange
        == NSRange(location: 0, length: 2))
}

@Test func backspaceDeletesEmptyPairMidText() {
    let command = deleteBackward("a()b", selection: NSRange(location: 2, length: 0))
    #expect(command?.replacementRange == NSRange(location: 1, length: 2))
    #expect(command?.selectedRange == NSRange(location: 1, length: 0))
}

@Test func backspaceKeepsNonEmptyPair() {
    // 中身のあるペアは通常の 1 文字削除に任せる
    #expect(deleteBackward("(x)", selection: NSRange(location: 1, length: 0)) == nil)
}

@Test func backspaceIgnoresWrapOnlyDelimiters() {
    // * などの囲い込み専用文字は自動閉じされないので対象外
    #expect(deleteBackward("**", selection: NSRange(location: 1, length: 0)) == nil)
    #expect(deleteBackward("~~", selection: NSRange(location: 1, length: 0)) == nil)
}

@Test func backspaceEdgeCasesReturnNil() {
    // 選択あり・行頭・末尾・不一致ペアはすべて通常動作
    #expect(deleteBackward("()", selection: NSRange(location: 0, length: 2)) == nil)
    #expect(deleteBackward("()", selection: NSRange(location: 0, length: 0)) == nil)
    #expect(deleteBackward("()", selection: NSRange(location: 2, length: 0)) == nil)
    #expect(deleteBackward("(]", selection: NSRange(location: 1, length: 0)) == nil)
}

// MARK: - linkifyPaste

@Test func linkifiesURLPasteOverSelection() {
    let command = EditingAssistant.linkifyPaste(
        text: "see docs here", selection: NSRange(location: 4, length: 4),
        pasted: "https://example.com")
    let replacement = "[docs](https://example.com)"
    #expect(command == EditCommand(
        replacementRange: NSRange(location: 4, length: 4),
        replacementString: replacement,
        selectedRange: NSRange(location: 4 + (replacement as NSString).length, length: 0)))
}

@Test func linkifyTrimsPastedWhitespace() {
    let command = EditingAssistant.linkifyPaste(
        text: "docs", selection: NSRange(location: 0, length: 4),
        pasted: "https://example.com\n")
    #expect(command?.replacementString == "[docs](https://example.com)")
}

@Test func linkifyRequiresSelection() {
    #expect(EditingAssistant.linkifyPaste(
        text: "docs", selection: NSRange(location: 0, length: 0),
        pasted: "https://example.com") == nil)
}

@Test func linkifyRejectsMultilineSelection() {
    #expect(EditingAssistant.linkifyPaste(
        text: "a\nb", selection: NSRange(location: 0, length: 3),
        pasted: "https://example.com") == nil)
}

@Test func linkifyRejectsNonURLPaste() {
    #expect(EditingAssistant.linkifyPaste(
        text: "docs", selection: NSRange(location: 0, length: 4),
        pasted: "hello world") == nil)
}

@Test func linkifyRejectsURLShapedSelection() {
    // URL を URL で潰す事故防止
    #expect(EditingAssistant.linkifyPaste(
        text: "https://old.example", selection: NSRange(location: 0, length: 19),
        pasted: "https://new.example") == nil)
}

@Test func linkifyRejectsSchemeOnlyPaste() {
    #expect(EditingAssistant.linkifyPaste(
        text: "docs", selection: NSRange(location: 0, length: 4),
        pasted: "https://") == nil)
}

// MARK: - レビューで見つかった回帰

@Test func hugeDigitRunAtLineStartIsNotAListItem() {
    // 19 桁以上の数字列で Int オーバーフロー(トラップ)していた
    let text = "12345678901234567890 foo" as NSString
    #expect(EditingAssistant.newline(text: text, selection: NSRange(location: text.length, length: 0)) == nil)
    #expect(EditingAssistant.indent(text: text, selection: NSRange(location: 0, length: 0)) == nil)
    #expect(EditingAssistant.toggleCheckbox(text: text, at: 3) == nil)
}

@Test func linkifyRejectsCRLFSelection() {
    let text = "ab\r\ncd" as NSString
    #expect(EditingAssistant.linkifyPaste(
        text: text, selection: NSRange(location: 0, length: 6), pasted: "https://x.y") == nil)
}

// MARK: - タブで区切ったリスト項目(CommonMark はマーカーの後ろのタブも認める)

@Test func continuesBulletListWhoseMarkerIsFollowedByATab() {
    #expect(newline("-\titem", caret: 6)?.replacementString == "\n- ")
    #expect(newline("1.\titem", caret: 7)?.replacementString == "\n2. ")
}

@Test func emptyTabSeparatedItemExitsTheList() {
    let command = newline("-\t", caret: 2)
    #expect(command == EditCommand(
        replacementRange: NSRange(location: 0, length: 2),
        replacementString: "",
        selectedRange: NSRange(location: 0, length: 0)))
}

@Test func tabSeparatedTaskItemContinuesAndToggles() {
    #expect(newline("-\t[x]\tdone", caret: 10)?.replacementString == "\n- [ ] ")
    #expect(EditingAssistant.toggleCheckbox(text: "-\t[ ]\ttodo" as NSString, at: 3)?.replacementString == "x")
}

@Test func outdentRemovesOneLeadingTab() {
    let command = outdent("\t\t- item", selection: NSRange(location: 6, length: 0))
    #expect(command?.replacementString == "\t- item")
    #expect(command?.selectedRange == NSRange(location: 5, length: 0))
}

// MARK: - 引用の継続

private func applied(_ text: String, _ command: EditCommand?) -> String? {
    guard let command else { return nil }
    return (text as NSString).replacingCharacters(in: command.replacementRange, with: command.replacementString)
}

@Test func continuesBlockquote() {
    #expect(newline("> quote", caret: 7)?.replacementString == "\n> ")
    #expect(newline("> > nested", caret: 10)?.replacementString == "\n> > ")
    // 記号の後ろの空白は書かれたまま引き継ぐ
    #expect(newline(">quote", caret: 6)?.replacementString == "\n>")
}

@Test func emptyBlockquoteLineLeavesOneLevel() {
    let single = newline("> a\n> ", caret: 6)
    #expect(applied("> a\n> ", single) == "> a\n")
    #expect(single?.selectedRange == NSRange(location: 4, length: 0))
    #expect(applied("> > a\n> > ", newline("> > a\n> > ", caret: 10)) == "> > a\n> ")
}

@Test func caretInsideQuoteMarkerKeepsDefaultNewline() {
    #expect(newline("> quote", caret: 1) == nil)
}

@Test func continuesListInsideBlockquote() {
    #expect(newline("> - item", caret: 8)?.replacementString == "\n> - ")
    #expect(newline("> 1. one", caret: 8)?.replacementString == "\n> 2. ")
    // 空項目の脱出では引用の記号を残す
    #expect(applied("> - a\n> - ", newline("> - a\n> - ", caret: 10)) == "> - a\n> ")
}

// MARK: - コードブロックの字下げ

@Test func newlineKeepingIndentCopiesLeadingWhitespace() {
    let command = EditingAssistant.newlineKeepingIndent(
        text: "    let a = 1", selection: NSRange(location: 13, length: 0))
    #expect(command?.replacementString == "\n    ")
    #expect(command?.selectedRange == NSRange(location: 18, length: 0))
    #expect(EditingAssistant.newlineKeepingIndent(
        text: "\tx", selection: NSRange(location: 2, length: 0))?.replacementString == "\n\t")
    // 字下げの途中ならカーソルより前の分だけ
    #expect(EditingAssistant.newlineKeepingIndent(
        text: "    x", selection: NSRange(location: 2, length: 0))?.replacementString == "\n  ")
    #expect(EditingAssistant.newlineKeepingIndent(
        text: "x", selection: NSRange(location: 1, length: 0)) == nil)
}

// MARK: - 番号付きリストのネストの振り直し

@Test func indentingOrderedItemRestartsNumbering() {
    let text = "1. one\n2. two\n3. sub"
    #expect(applied(text, indent(text, selection: NSRange(location: 19, length: 0))) == "1. one\n2. two\n    1. sub")
}

@Test func indentingOrderedItemContinuesSiblingNumbering() {
    let text = "1. one\n    1. a\n2. b"
    let result = applied(text, indent(text, selection: NSRange(location: 19, length: 0)))
    // 深くした先の直前の項目 "    1. a" の続きの番号になる
    #expect(result == "1. one\n    1. a\n    2. b")
}

@Test func indentingSeveralOrderedItemsNumbersThemInOrder() {
    let text = "1. one\n2. a\n3. b"
    let command = indent(text, selection: NSRange(location: 8, length: 7))
    #expect(applied(text, command) == "1. one\n    1. a\n    2. b")
}

@Test func indentingOrderedItemKeepsCaretInContent() {
    let text = "1. one\n10. ten"
    let command = indent(text, selection: NSRange(location: 14, length: 0))
    #expect(applied(text, command) == "1. one\n    1. ten")
    // "10" → "1" で 1 文字減り、インデントで 4 文字増える
    #expect(command?.selectedRange == NSRange(location: 17, length: 0))
}

@Test func indentingListItemInsideQuoteIndentsAfterTheMarker() {
    let text = "> - a\n> - b"
    #expect(applied(text, indent(text, selection: NSRange(location: 11, length: 0))) == "> - a\n>     - b")
    #expect(applied("> - a\n>     - b", outdent("> - a\n>     - b", selection: NSRange(location: 15, length: 0)))
        == "> - a\n> - b")
}

// MARK: - マーカーの削除

private func deleteMarker(_ text: String, caret: Int) -> EditCommand? {
    EditingAssistant.deleteMarker(text: text as NSString, selection: NSRange(location: caret, length: 0))
}

@Test func backspaceAtItemContentStartRemovesMarker() {
    #expect(applied("- ", deleteMarker("- ", caret: 2)) == "")
    #expect(applied("- item", deleteMarker("- item", caret: 2)) == "item")
    #expect(applied("  - [ ] task", deleteMarker("  - [ ] task", caret: 8)) == "  task")
    #expect(applied("1. one", deleteMarker("1. one", caret: 3)) == "one")
    #expect(deleteMarker("- ", caret: 2)?.selectedRange == NSRange(location: 0, length: 0))
}

@Test func backspaceElsewhereIsDefault() {
    #expect(deleteMarker("- item", caret: 3) == nil)
    #expect(deleteMarker("- item", caret: 1) == nil)
    #expect(deleteMarker("plain", caret: 2) == nil)
    #expect(deleteMarker("", caret: 0) == nil)
}

@Test func backspaceAtQuoteContentStartRemovesOneLevel() {
    #expect(applied("> quote", deleteMarker("> quote", caret: 2)) == "quote")
    #expect(applied("> > a", deleteMarker("> > a", caret: 4)) == "> a")
    // 引用の中のリストはリストのマーカーが先
    #expect(applied("> - a", deleteMarker("> - a", caret: 4)) == "> a")
}
