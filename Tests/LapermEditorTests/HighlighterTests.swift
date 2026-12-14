#if os(macOS)
import AppKit
import Testing
@testable import LapermEditor
@testable import LapermCore

/// ビューなしで TextKit2 スタックを組むテストヘルパー
@MainActor
private func makeTextKitStack(_ text: String) -> (NSTextContentStorage, NSTextLayoutManager) {
    let contentStorage = NSTextContentStorage()
    let layoutManager = NSTextLayoutManager()
    contentStorage.addTextLayoutManager(layoutManager)
    let container = NSTextContainer(size: CGSize(width: 400, height: 0))
    layoutManager.textContainer = container
    contentStorage.textStorage?.replaceCharacters(
        in: NSRange(location: 0, length: 0), with: text)
    return (contentStorage, layoutManager)
}

@MainActor
private func renderingColor(at offset: Int, _ layoutManager: NSTextLayoutManager) -> NSColor? {
    guard let contentManager = layoutManager.textContentManager,
          let location = contentManager.location(contentManager.documentRange.location, offsetBy: offset)
    else { return nil }
    var color: NSColor?
    layoutManager.enumerateRenderingAttributes(from: location, reverse: false) { _, attributes, _ in
        color = attributes[.foregroundColor] as? NSColor
        return false  // 最初の run だけ見る
    }
    return color
}

@MainActor @Test func rehighlightAllAppliesHeadingFont() {
    let (contentStorage, layoutManager) = makeTextKitStack("# Title")
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)

    let font = contentStorage.textStorage!.attribute(.font, at: 3, effectiveRange: nil) as? NSFont
    #expect(font == MarkdownTheme.default.style(for: .heading(level: 1))?.font)
    // 色は renderingAttributes 側のみ — textStorage には .foregroundColor を書かない(2 層分離の裏面)
    #expect(contentStorage.textStorage!.attribute(.foregroundColor, at: 3, effectiveRange: nil) == nil)
}

@MainActor @Test func rehighlightAllAppliesMarkerRenderingColor() {
    let (contentStorage, layoutManager) = makeTextKitStack("# Title")
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)

    // 位置 0 は "# " マーカー → syntaxMarker 色
    #expect(renderingColor(at: 0, layoutManager) == MarkdownTheme.default.renderingColor(for: .syntaxMarker))
}

@MainActor @Test func editUpdatesHighlightDifferentially() {
    let (contentStorage, layoutManager) = makeTextKitStack("plain text")
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)

    // 先頭に "# " を挿入して見出し化
    contentStorage.textStorage!.replaceCharacters(in: NSRange(location: 0, length: 0), with: "# ")
    highlighter.noteEdit(editedRange: NSRange(location: 0, length: 2), changeInLength: 2)
    highlighter.flushPendingHighlight(contentStorage: contentStorage, layoutManager: layoutManager)

    let font = contentStorage.textStorage!.attribute(.font, at: 4, effectiveRange: nil) as? NSFont
    #expect(font == MarkdownTheme.default.style(for: .heading(level: 1))?.font)
}

@MainActor @Test func batchedEditsBeforeSingleFlushHighlightCorrectly() {
    let (contentStorage, layoutManager) = makeTextKitStack("plain text here")
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)

    let storage = contentStorage.textStorage!
    // 編集 1: 末尾に "**bold**" を追加
    storage.replaceCharacters(in: NSRange(location: 15, length: 0), with: " **bold**")
    highlighter.noteEdit(editedRange: NSRange(location: 15, length: 9), changeInLength: 9)
    // 編集 2: 先頭 6 文字 "plain " を削除(前方の削除で後続レンジがシフト)
    storage.replaceCharacters(in: NSRange(location: 0, length: 6), with: "")
    highlighter.noteEdit(editedRange: NSRange(location: 0, length: 0), changeInLength: -6)

    highlighter.flushPendingHighlight(contentStorage: contentStorage, layoutManager: layoutManager)
    // "text here **bold**" → strong は {10,8}。太字フォントが付いていること
    let font = storage.attribute(.font, at: 12, effectiveRange: nil) as? NSFont
    #expect(font?.fontDescriptor.symbolicTraits.contains(.bold) == true)
    #expect(font?.pointSize == MarkdownTheme.default.bodyFont.pointSize)
}

/// k-ymmt/LapermEditor#13: 強調と太字は、見出しのフォントを本文の大きさで上書きしない。
@MainActor @Test func emphasisAddsItsTraitToTheFontAlreadyThere() {
    let text = "## **太字** と *斜体*\n本文 **x *y* z**"
    let (contentStorage, layoutManager) = makeTextKitStack(text)
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    let storage = contentStorage.textStorage!
    let string = storage.string as NSString
    func font(_ needle: String) -> NSFont {
        storage.attribute(.font, at: string.range(of: needle).location, effectiveRange: nil) as! NSFont
    }
    let heading = MarkdownTheme.default.style(for: .heading(level: 2))!.font!
    #expect(font("太字").pointSize == heading.pointSize)
    #expect(font("太字").fontDescriptor.symbolicTraits.contains(.bold))
    #expect(font("太字").familyName == heading.familyName)
    #expect(font("斜体").pointSize == heading.pointSize)
    #expect(font("斜体").fontDescriptor.symbolicTraits.contains(.italic))
    #expect(font("斜体").fontDescriptor.symbolicTraits.contains(.bold), "見出しの太さは残る")

    let body = MarkdownTheme.default.bodyFont
    #expect(font("x").pointSize == body.pointSize)
    #expect(font("x").fontDescriptor.symbolicTraits.contains(.bold))
    #expect(!font("x").fontDescriptor.symbolicTraits.contains(.italic))
    #expect(font("y").fontDescriptor.symbolicTraits.contains([.bold, .italic]))
    #expect(font("本文").fontDescriptor.symbolicTraits.isDisjoint(with: [.bold, .italic]))

    // テーマを当て直しても(リセットしてから全スパン)同じになり、太字が重ねて付いていくことはない。
    let before = font("y")
    highlighter.reapplyTheme(contentStorage: contentStorage, layoutManager: layoutManager)
    #expect(font("y") == before)
}

@MainActor @Test func aStyleWithItsOwnFontStillReplacesTheFont() {
    var theme = MarkdownTheme.default
    let replacement = NSFont.systemFont(ofSize: 30)
    theme.styles[.strong] = MarkdownTheme.Style(font: replacement, fontTraits: .italic)
    let (contentStorage, layoutManager) = makeTextKitStack("# **x**")
    Highlighter(theme: theme).rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    #expect(contentStorage.textStorage!.attribute(.font, at: 4, effectiveRange: nil) as? NSFont == replacement)
}

@MainActor @Test func deletionAtDocumentEndDoesNotTrap() {
    let (contentStorage, layoutManager) = makeTextKitStack("abc **bold**")
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)

    let storage = contentStorage.textStorage!
    // 末尾 8 文字("**bold**")を削除 — 旧スパンのレンジが新文書長を超えないこと(assert 非発火)
    storage.replaceCharacters(in: NSRange(location: 4, length: 8), with: "")
    highlighter.noteEdit(editedRange: NSRange(location: 4, length: 0), changeInLength: -8)
    highlighter.flushPendingHighlight(contentStorage: contentStorage, layoutManager: layoutManager)
    #expect(storage.string == "abc ")
}

@MainActor @Test func flushWithoutEditsDoesNothing() {
    let (contentStorage, layoutManager) = makeTextKitStack("# Title")
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    let planBefore = highlighter.currentPlan
    highlighter.flushPendingHighlight(contentStorage: contentStorage, layoutManager: layoutManager)
    #expect(highlighter.currentPlan == planBefore)
}

@MainActor @Test func backgroundFlushAppliesHighlightAsynchronously() async {
    let (contentStorage, layoutManager) = makeTextKitStack("plain")
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    highlighter.backgroundParseThreshold = .zero  // 常にバックグラウンド経路

    let storage = contentStorage.textStorage!
    storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "# ")
    highlighter.noteEdit(editedRange: NSRange(location: 0, length: 2), changeInLength: 2)
    highlighter.flushPendingHighlight(contentStorage: contentStorage, layoutManager: layoutManager)

    // 同期経路では適用されない(タスクが進行中)
    #expect(highlighter.activeBackgroundParse != nil)
    await highlighter.activeBackgroundParse?.value

    let font = storage.attribute(.font, at: 4, effectiveRange: nil) as? NSFont
    #expect(font == MarkdownTheme.default.style(for: .heading(level: 1))?.font)
}

@MainActor @Test func editDuringBackgroundParseTriggersReflush() async {
    let (contentStorage, layoutManager) = makeTextKitStack("plain")
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    highlighter.backgroundParseThreshold = .zero

    let storage = contentStorage.textStorage!
    storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "# ")
    highlighter.noteEdit(editedRange: NSRange(location: 0, length: 2), changeInLength: 2)
    highlighter.flushPendingHighlight(contentStorage: contentStorage, layoutManager: layoutManager)

    // パース中に追加編集(世代が進む → 最初の結果は破棄され再フラッシュ)
    storage.replaceCharacters(in: NSRange(location: 7, length: 0), with: "!")
    highlighter.noteEdit(editedRange: NSRange(location: 7, length: 1), changeInLength: 1)

    while let task = highlighter.activeBackgroundParse {
        await task.value
    }
    #expect(highlighter.currentPlan == MarkdownParser().highlightPlan(for: storage.string))
}

@MainActor @Test func rehighlightAllInvalidatesInFlightBackgroundParse() async {
    let (contentStorage, layoutManager) = makeTextKitStack("plain")
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    highlighter.backgroundParseThreshold = .zero

    let storage = contentStorage.textStorage!
    storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "# ")
    highlighter.noteEdit(editedRange: NSRange(location: 0, length: 2), changeInLength: 2)
    highlighter.flushPendingHighlight(contentStorage: contentStorage, layoutManager: layoutManager)
    #expect(highlighter.activeBackgroundParse != nil)

    // パース進行中に全文置換 + rehighlightAll(テーマ変更相当)
    storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: "**changed**")
    // 全文置換も文字編集なので noteEdit 経路が世代を進めるが、このテストでは
    // rehighlightAll 単独でも無効化されることを検証したいので直接呼ぶ
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)

    while let task = highlighter.activeBackgroundParse { await task.value }
    // 古い "# plain" の計画が適用されていないこと: currentPlan は新テキストの計画のまま
    #expect(highlighter.currentPlan == MarkdownParser().highlightPlan(for: storage.string))
    let font = storage.attribute(.font, at: 2, effectiveRange: nil) as? NSFont
    #expect(font == MarkdownTheme.default.bodyFont.lapermAdding(.bold))
}

@MainActor @Test func backgroundApplyIsDeferredWhileGuardActive() async {
    let (contentStorage, layoutManager) = makeTextKitStack("plain")
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    highlighter.backgroundParseThreshold = .zero
    var deferApply = true
    var deferredCallbacks = 0
    highlighter.shouldDeferApply = { deferApply }
    highlighter.applyDeferred = { deferredCallbacks += 1 }

    let storage = contentStorage.textStorage!
    storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "# ")
    highlighter.noteEdit(editedRange: NSRange(location: 0, length: 2), changeInLength: 2)
    highlighter.flushPendingHighlight(contentStorage: contentStorage, layoutManager: layoutManager)
    while let task = highlighter.activeBackgroundParse { await task.value }

    // ガード中は適用されず、再スケジュールが要求される
    #expect(deferredCallbacks == 1)
    let fontDuringGuard = storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
    #expect(fontDuringGuard == MarkdownTheme.default.bodyFont)

    // ガード解除後のフラッシュで適用される
    deferApply = false
    highlighter.flushPendingHighlight(contentStorage: contentStorage, layoutManager: layoutManager)
    while let task = highlighter.activeBackgroundParse { await task.value }
    let font = storage.attribute(.font, at: 4, effectiveRange: nil) as? NSFont
    #expect(font == MarkdownTheme.default.style(for: .heading(level: 1))?.font)
}

@MainActor @Test func typeThenBackspaceBeforeFlushKeepsRangesConsistent() {
    let (contentStorage, layoutManager) = makeTextKitStack("hello world")
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    let storage = contentStorage.textStorage!
    // "**" を挿入してから 1 文字バックスペース(交差分岐を通す)
    storage.replaceCharacters(in: NSRange(location: 5, length: 0), with: " **b**")
    highlighter.noteEdit(editedRange: NSRange(location: 5, length: 7), changeInLength: 7)
    storage.replaceCharacters(in: NSRange(location: 11, length: 1), with: "")
    highlighter.noteEdit(editedRange: NSRange(location: 11, length: 0), changeInLength: -1)
    highlighter.flushPendingHighlight(contentStorage: contentStorage, layoutManager: layoutManager)
    // クラッシュ・assert なく、最終テキストの正しい計画が適用されている
    #expect(highlighter.currentPlan == MarkdownParser().highlightPlan(for: storage.string))
}

@MainActor @Test func rehighlightAllAppliesStrikethroughStorageAttribute() {
    let (contentStorage, layoutManager) = makeTextKitStack("a ~~del~~ b")
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    // 位置 4 は "del" の内部。TextKit2 の renderingAttributes は .strikethroughStyle を
    // 描画しないため、textStorage 側に付いていること(実機検証で確認済みの制約)
    let style = contentStorage.textStorage!
        .attribute(.strikethroughStyle, at: 4, effectiveRange: nil) as? Int
    #expect(style == NSUnderlineStyle.single.rawValue)
}

@MainActor @Test func removingStrikethroughClearsStorageAttribute() {
    let (contentStorage, layoutManager) = makeTextKitStack("~~del~~")
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    // 開きチルダ 2 個を "xx" に置換して打ち消し線を解除
    contentStorage.textStorage!.replaceCharacters(in: NSRange(location: 0, length: 2), with: "xx")
    highlighter.noteEdit(editedRange: NSRange(location: 0, length: 2), changeInLength: 0)
    highlighter.flushPendingHighlight(contentStorage: contentStorage, layoutManager: layoutManager)
    // "xxdel~~" の 'e'(位置 3)に打ち消し線が残っていないこと
    #expect(contentStorage.textStorage!
        .attribute(.strikethroughStyle, at: 3, effectiveRange: nil) == nil)
}

@MainActor @Test func onBackgroundFlushAppliedFiresAfterAsyncApplyOnGenerationMatch() async {
    let (contentStorage, layoutManager) = makeTextKitStack("plain")
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    highlighter.backgroundParseThreshold = .zero  // 常にバックグラウンド経路

    var fired = 0
    highlighter.onBackgroundFlushApplied = { fired += 1 }

    let storage = contentStorage.textStorage!
    storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "# ")
    highlighter.noteEdit(editedRange: NSRange(location: 0, length: 2), changeInLength: 2)
    highlighter.flushPendingHighlight(contentStorage: contentStorage, layoutManager: layoutManager)

    // 非同期タスクが完了するまではまだ呼ばれない
    #expect(fired == 0)
    await highlighter.activeBackgroundParse?.value
    // 世代一致で applyFlush が走った直後に 1 回だけ呼ばれる
    #expect(fired == 1)
    let font = storage.attribute(.font, at: 4, effectiveRange: nil) as? NSFont
    #expect(font == MarkdownTheme.default.style(for: .heading(level: 1))?.font)
}

@MainActor @Test func onBackgroundFlushAppliedDoesNotFireOnStaleDiscard() async {
    let (contentStorage, layoutManager) = makeTextKitStack("plain")
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    highlighter.backgroundParseThreshold = .zero

    var fired = 0
    highlighter.onBackgroundFlushApplied = { fired += 1 }

    let storage = contentStorage.textStorage!
    storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "# ")
    highlighter.noteEdit(editedRange: NSRange(location: 0, length: 2), changeInLength: 2)
    highlighter.flushPendingHighlight(contentStorage: contentStorage, layoutManager: layoutManager)

    // パース中に追加編集(世代が進む → 最初の結果は破棄され再フラッシュされる)
    storage.replaceCharacters(in: NSRange(location: 7, length: 0), with: "!")
    highlighter.noteEdit(editedRange: NSRange(location: 7, length: 1), changeInLength: 1)

    while let task = highlighter.activeBackgroundParse {
        await task.value
    }
    // 破棄経路では applyFlush 自体が呼ばれないので、フックも発火しない。
    // 再フラッシュされた 2 回目(世代一致)の完了で 1 回だけ発火する。
    #expect(fired == 1)
}

@MainActor @Test func onBackgroundFlushAppliedDoesNotFireOnSynchronousPath() {
    let (contentStorage, layoutManager) = makeTextKitStack("plain")
    let highlighter = Highlighter(theme: .default)  // 閾値はデフォルト 16ms → 同期経路
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)

    var fired = 0
    highlighter.onBackgroundFlushApplied = { fired += 1 }

    let storage = contentStorage.textStorage!
    storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "# ")
    highlighter.noteEdit(editedRange: NSRange(location: 0, length: 2), changeInLength: 2)
    highlighter.flushPendingHighlight(contentStorage: contentStorage, layoutManager: layoutManager)

    #expect(highlighter.activeBackgroundParse == nil)
    #expect(fired == 0)
}

@MainActor @Test func fastDocumentsStaySynchronous() {
    let (contentStorage, layoutManager) = makeTextKitStack("plain")
    let highlighter = Highlighter(theme: .default)  // 閾値はデフォルト 16ms
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)

    let storage = contentStorage.textStorage!
    storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "# ")
    highlighter.noteEdit(editedRange: NSRange(location: 0, length: 2), changeInLength: 2)
    highlighter.flushPendingHighlight(contentStorage: contentStorage, layoutManager: layoutManager)

    // 小さい文書は同期適用(バックグラウンドタスクなし)
    #expect(highlighter.activeBackgroundParse == nil)
    let font = storage.attribute(.font, at: 4, effectiveRange: nil) as? NSFont
    #expect(font == MarkdownTheme.default.style(for: .heading(level: 1))?.font)
}

// MARK: - 初回表示のバックグラウンドパース

@MainActor @Test func rehighlightAllOfLongTextParsesInBackgroundAndShowsBodyFirst() async {
    let (contentStorage, layoutManager) = makeTextKitStack("# Title\n\nbody text")
    let highlighter = Highlighter(theme: .default)
    highlighter.backgroundParseLengthThreshold = 4  // 文書は必ず「長い」扱い
    var fired = 0
    highlighter.onBackgroundFlushApplied = { fired += 1 }

    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)

    // すぐ返り、まだ本文属性だけ(見出しフォントは未適用)。
    let storage = contentStorage.textStorage!
    #expect(highlighter.currentPlan.spans.isEmpty)
    #expect(highlighter.activeBackgroundParse != nil)
    #expect(storage.attribute(.font, at: 3, effectiveRange: nil) as? NSFont == MarkdownTheme.default.bodyFont)
    #expect(fired == 0)

    await highlighter.activeBackgroundParse?.value
    #expect(fired == 1)
    #expect(highlighter.currentPlan == MarkdownParser().highlightPlan(for: storage.string))
    #expect(storage.attribute(.font, at: 3, effectiveRange: nil) as? NSFont == MarkdownTheme.default.style(for: .heading(level: 1))?.font)
    #expect(renderingColor(at: 0, layoutManager) == MarkdownTheme.default.renderingColor(for: .syntaxMarker))
}

@MainActor @Test func shortTextStillParsesSynchronouslyOnRehighlightAll() {
    let (contentStorage, layoutManager) = makeTextKitStack("# Title")
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    #expect(highlighter.activeBackgroundParse == nil)
    #expect(!highlighter.currentPlan.spans.isEmpty)
}

@MainActor @Test func editWhileInitialBackgroundParseIsRunningEndsWithCurrentPlan() async {
    let (contentStorage, layoutManager) = makeTextKitStack("# Title\n\nbody")
    let highlighter = Highlighter(theme: .default)
    highlighter.backgroundParseLengthThreshold = 4
    var fired = 0
    highlighter.onBackgroundFlushApplied = { fired += 1 }
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    #expect(highlighter.activeBackgroundParse != nil)

    let storage = contentStorage.textStorage!
    storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: " **b**")
    highlighter.noteEdit(editedRange: NSRange(location: storage.length - 6, length: 6), changeInLength: 6)
    highlighter.flushPendingHighlight(contentStorage: contentStorage, layoutManager: layoutManager)

    while let task = highlighter.activeBackgroundParse { await task.value }
    #expect(highlighter.currentPlan == MarkdownParser().highlightPlan(for: storage.string))
    let font = storage.attribute(.font, at: storage.length - 3, effectiveRange: nil) as? NSFont
    #expect(font == MarkdownTheme.default.bodyFont.lapermAdding(.bold))
    // 古い結果の破棄からの再試行でも、エンジンへの完了通知は必ず届く(再同期の取りこぼし防止)。
    #expect(fired >= 1)
}

@MainActor @Test func staleInitialParseRetriesInBackgroundAndNotifies() async {
    let (contentStorage, layoutManager) = makeTextKitStack("# Title\n\nbody")
    let highlighter = Highlighter(theme: .default)
    highlighter.backgroundParseLengthThreshold = 4
    var fired = 0
    highlighter.onBackgroundFlushApplied = { fired += 1 }
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    let storage = contentStorage.textStorage!
    // 進行中の初回パースを世代更新で無効化する(短い文書なのでパースは 16ms 未満で終わる)。
    storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "**b** ")
    highlighter.noteEdit(editedRange: NSRange(location: 0, length: 6), changeInLength: 6)
    await highlighter.activeBackgroundParse?.value
    // 破棄経路の再試行も長文判定に従ってバックグラウンドへ回る(メインスレッドで同期パースしない)。
    #expect(highlighter.activeBackgroundParse != nil)
    while let task = highlighter.activeBackgroundParse { await task.value }
    #expect(fired == 1)
    #expect(highlighter.currentPlan == MarkdownParser().highlightPlan(for: storage.string))
}

@MainActor @Test func rehighlightAllOfLongTextClearsStaleAttributesBeforeParse() async {
    let (contentStorage, layoutManager) = makeTextKitStack("~~gone~~ # Title")
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)  // 同期: 打ち消し線と色が付く
    let storage = contentStorage.textStorage!
    #expect(storage.attribute(.strikethroughStyle, at: 2, effectiveRange: nil) != nil)

    storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: "plain text only here")
    highlighter.backgroundParseLengthThreshold = 4
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    // バックグラウンドパース待ちの間、古い打ち消し線・色・フォントは残らない。
    #expect(storage.attribute(.strikethroughStyle, at: 2, effectiveRange: nil) == nil)
    #expect(storage.attribute(.font, at: 2, effectiveRange: nil) as? NSFont == MarkdownTheme.default.bodyFont)
    #expect(renderingColor(at: 2, layoutManager) == MarkdownTheme.default.bodyColor)
    while let task = highlighter.activeBackgroundParse { await task.value }
    #expect(highlighter.currentPlan.spans.isEmpty)
}

@MainActor @Test func rehighlightAllOfLongTextWhileParseInFlightDiscardsStaleResult() async {
    let (contentStorage, layoutManager) = makeTextKitStack("# Title\n\nbody")
    let highlighter = Highlighter(theme: .default)
    highlighter.backgroundParseLengthThreshold = 4
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)

    let storage = contentStorage.textStorage!
    storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: "**changed** text")
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)

    while let task = highlighter.activeBackgroundParse { await task.value }
    #expect(highlighter.currentPlan == MarkdownParser().highlightPlan(for: storage.string))
    #expect(storage.attribute(.font, at: 2, effectiveRange: nil) as? NSFont == MarkdownTheme.default.bodyFont.lapermAdding(.bold))
}

@MainActor @Test func reapplyThemeUsesCurrentPlanWithoutReparsing() {
    let (contentStorage, layoutManager) = makeTextKitStack("# Title")
    let highlighter = Highlighter(theme: .default)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    let plan = highlighter.currentPlan

    var theme = MarkdownTheme.default
    theme.styles[.heading(level: 1)] = .init(font: .systemFont(ofSize: 40, weight: .black))
    highlighter.theme = theme
    highlighter.reapplyTheme(contentStorage: contentStorage, layoutManager: layoutManager)

    #expect(highlighter.currentPlan == plan)
    #expect(highlighter.activeBackgroundParse == nil)
    let font = contentStorage.textStorage!.attribute(.font, at: 3, effectiveRange: nil) as? NSFont
    #expect(font?.pointSize == 40)
}

@MainActor @Test func rehighlightAllOf10kLinesReturnsQuicklyOnMainThread() async {
    let text = (1...10_000).map { "# Heading \($0)\n\nparagraph \($0) with **bold** and `code` and a [link](https://example.com)\n" }.joined()
    let (contentStorage, layoutManager) = makeTextKitStack(text)
    let highlighter = Highlighter(theme: .default)
    let clock = ContinuousClock()
    let elapsed = clock.measure {
        highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    }
    // 同期パースは 1 万行で 90ms 以上(release)。ここでは属性のリセットだけなので余裕を持って 200ms。
    #expect(elapsed < .milliseconds(200), "rehighlightAll took \(elapsed)")
    #expect(highlighter.activeBackgroundParse != nil)
    await highlighter.activeBackgroundParse?.value
    #expect(highlighter.currentPlan.spans.count > 10_000)
}

@MainActor @Test func rehighlightAllAppliesThemeLineSpacingToEveryParagraph() {
    let (contentStorage, layoutManager) = makeTextKitStack("first\n# Heading\nthird")
    var theme = MarkdownTheme.default
    theme.lineSpacing = 6
    let highlighter = Highlighter(theme: theme)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)

    let storage = contentStorage.textStorage!
    for offset in [0, 8, 17] {
        let style = storage.attribute(.paragraphStyle, at: offset, effectiveRange: nil) as? NSParagraphStyle
        #expect(style?.lineSpacing == 6, "offset \(offset)")
    }
}

@MainActor @Test func rehighlightAllKeepsImageSpacingOnTopOfLineSpacing() {
    let (contentStorage, layoutManager) = makeTextKitStack("![a](a.png)\nnext")
    let storage = contentStorage.textStorage!
    // 画像プレビューが予約した段落(paragraphSpacing 88 + マーカー)
    let reserved = NSRange(location: 0, length: 12)
    let reservedStyle = NSMutableParagraphStyle()
    reservedStyle.paragraphSpacing = 88
    storage.addAttribute(.paragraphStyle, value: reservedStyle, range: reserved)
    storage.addAttribute(ImagePreviewController.spacingAttribute, value: CGFloat(88), range: reserved)

    var theme = MarkdownTheme.default
    theme.lineSpacing = 6
    let highlighter = Highlighter(theme: theme)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)

    let imageStyle = storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
    #expect(imageStyle?.lineSpacing == 6)
    #expect(imageStyle?.paragraphSpacing == 88)
    let nextStyle = storage.attribute(.paragraphStyle, at: 13, effectiveRange: nil) as? NSParagraphStyle
    #expect(nextStyle?.lineSpacing == 6)
    #expect(nextStyle?.paragraphSpacing == 0)
}

@MainActor @Test func incrementalEditKeepsImageSpacingOnTopOfLineSpacing() {
    let (contentStorage, layoutManager) = makeTextKitStack("![a](a.png)\nnext")
    let storage = contentStorage.textStorage!
    var theme = MarkdownTheme.default
    theme.lineSpacing = 6
    let highlighter = Highlighter(theme: theme)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    // 画像プレビューが予約を載せる(行間の上に paragraphSpacing 88)
    let reserved = NSRange(location: 0, length: 12)
    storage.addAttribute(.paragraphStyle, value: ImagePreviewController.spacingStyle(height: 88, base: theme.baseParagraphStyle), range: reserved)
    storage.addAttribute(ImagePreviewController.spacingAttribute, value: CGFloat(88), range: reserved)

    // 画像段落と次の段落にまたがる差分編集(同期経路)で本文属性がリセットされても、予約は残る
    storage.replaceCharacters(in: NSRange(location: 11, length: 0), with: " tail")
    highlighter.noteEdit(editedRange: NSRange(location: 11, length: 5), changeInLength: 5)
    #expect(highlighter.flushPendingHighlight(contentStorage: contentStorage, layoutManager: layoutManager) == .applied)

    let imageStyle = storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
    #expect(imageStyle?.lineSpacing == 6)
    #expect(imageStyle?.paragraphSpacing == 88)
    let nextStyle = storage.attribute(.paragraphStyle, at: storage.length - 1, effectiveRange: nil) as? NSParagraphStyle
    #expect(nextStyle?.lineSpacing == 6)
    #expect(nextStyle?.paragraphSpacing == 0)
}

@MainActor @Test func switchingToAThemeWithoutLineSpacingRemovesTheOldParagraphStyle() {
    let (contentStorage, layoutManager) = makeTextKitStack("![a](a.png)\nnext")
    let storage = contentStorage.textStorage!
    let reserved = NSRange(location: 0, length: 12)
    storage.addAttribute(ImagePreviewController.spacingAttribute, value: CGFloat(88), range: reserved)

    var spaced = MarkdownTheme.default
    spaced.lineSpacing = 6
    let highlighter = Highlighter(theme: spaced)
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    #expect((storage.attribute(.paragraphStyle, at: 13, effectiveRange: nil) as? NSParagraphStyle)?.lineSpacing == 6)

    highlighter.theme = .default  // lineSpacing 0
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    // 通常の段落からは段落スタイルが消え、画像段落は予約(paragraphSpacing)だけが残る
    #expect(storage.attribute(.paragraphStyle, at: 13, effectiveRange: nil) == nil)
    let imageStyle = storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
    #expect(imageStyle?.lineSpacing == 0)
    #expect(imageStyle?.paragraphSpacing == 88)
}

@MainActor @Test func lineSpacingMovesTheNextLineDownInTextKit2() {
    func secondLineY(lineSpacing: CGFloat) -> CGFloat {
        let (contentStorage, layoutManager) = makeTextKitStack("one\ntwo")
        var theme = MarkdownTheme.default
        theme.lineSpacing = lineSpacing
        Highlighter(theme: theme).rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
        layoutManager.ensureLayout(for: contentStorage.documentRange)
        // TextKit 2 は行間を「次の行の上」に置く: 2 段落目のフラグメントは同じ y から
        // 始まり、その中のテキスト行が行間ぶん下がる。
        var lineTops: [CGFloat] = []
        layoutManager.enumerateTextLayoutFragments(from: nil, options: []) { fragment in
            let frame = fragment.layoutFragmentFrame
            lineTops.append(frame.minY + (fragment.textLineFragments.first?.typographicBounds.minY ?? 0))
            return true
        }
        #expect(lineTops.count == 2)
        return lineTops.last ?? -1
    }
    let plain = secondLineY(lineSpacing: 0)
    let spaced = secondLineY(lineSpacing: 6)
    #expect(abs((spaced - plain) - 6) < 0.5, "plain \(plain) spaced \(spaced)")
}
#endif
