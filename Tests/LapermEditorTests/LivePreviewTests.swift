#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import LapermEditor
@testable import LapermCore

// MARK: - フォーカス判定

@MainActor @Test func focusedParagraphsFollowCaretAndSelection() {
    let text = "# A\nbb\ncc\n" as NSString
    // キャレット: その段落(改行込み)だけ
    #expect(LivePreviewConcealer.focusedParagraphs(for: [NSRange(location: 5, length: 0)], text: text) == [NSRange(location: 4, length: 3)])
    // 選択範囲: 触れる段落をまとめて 1 レンジ。行頭で終わる選択は次の行に触れない
    #expect(LivePreviewConcealer.focusedParagraphs(for: [NSRange(location: 1, length: 6)], text: text) == [NSRange(location: 0, length: 7)])
    #expect(LivePreviewConcealer.focusedParagraphs(for: [NSRange(location: 0, length: 4)], text: text) == [NSRange(location: 0, length: 4)])
    // 文書末尾の改行の後(空の追加行)のキャレットはどの段落にも触れない
    #expect(LivePreviewConcealer.focusedParagraphs(for: [NSRange(location: 10, length: 0)], text: text) == [NSRange(location: 10, length: 0)])
    // 複数選択は複数、文書外は無視
    #expect(LivePreviewConcealer.focusedParagraphs(for: [NSRange(location: 0, length: 0), NSRange(location: 8, length: 0), NSRange(location: 99, length: 0)], text: text)
            == [NSRange(location: 0, length: 4), NSRange(location: 7, length: 3)])
}

@MainActor @Test func concealerTracksFocusAndMarkersAndReportsDirtyParagraphs() {
    let concealer = LivePreviewConcealer()
    concealer.isEnabled = true
    let text = "**a**\nplain\n*b*\n" as NSString
    concealer.update(markers: [NSRange(location: 12, length: 1), NSRange(location: 0, length: 2), NSRange(location: 3, length: 2), NSRange(location: 14, length: 1)])
    #expect(concealer.markers == [NSRange(location: 0, length: 2), NSRange(location: 3, length: 2), NSRange(location: 12, length: 1), NSRange(location: 14, length: 1)])
    #expect(concealer.takePendingDirtyRanges() == concealer.markers)

    concealer.selectionDidChange([NSRange(location: 1, length: 0)], text: text)
    #expect(concealer.isFocused(paragraph: NSRange(location: 0, length: 6)))
    #expect(!concealer.isFocused(paragraph: NSRange(location: 12, length: 4)))
    #expect(concealer.takePendingDirtyRanges() == [NSRange(location: 0, length: 6)])

    // マーカーの無い行へ移動: 元の行だけが無効化対象(新しい行にはマーカーが無い)
    concealer.selectionDidChange([NSRange(location: 7, length: 0)], text: text)
    #expect(concealer.takePendingDirtyRanges() == [NSRange(location: 0, length: 6)])
    // 同じ行の中の移動は何もしない
    concealer.selectionDidChange([NSRange(location: 9, length: 0)], text: text)
    #expect(concealer.takePendingDirtyRanges().isEmpty)
    // 3 行目へ
    concealer.selectionDidChange([NSRange(location: 13, length: 0)], text: text)
    #expect(concealer.takePendingDirtyRanges() == [NSRange(location: 12, length: 4)])
    #expect(concealer.markers(intersecting: NSRange(location: 12, length: 4)).elementsEqual([NSRange(location: 12, length: 1), NSRange(location: 14, length: 1)]))
    #expect(concealer.markers(intersecting: NSRange(location: 6, length: 6)).isEmpty)

    // 無効なら無効化対象を溜めない(状態は追従する)
    concealer.isEnabled = false
    concealer.selectionDidChange([NSRange(location: 0, length: 0)], text: text)
    concealer.update(markers: [])
    #expect(concealer.takePendingDirtyRanges().isEmpty)
    #expect(concealer.markers.isEmpty)
}

@MainActor @Test func selectionGrowthOnlyDirtiesTheChangedLines() {
    let concealer = LivePreviewConcealer()
    concealer.isEnabled = true
    let text = "*a*\n*b*\n*c*\n*d*\n" as NSString
    concealer.update(markers: [0, 2, 4, 6, 8, 10, 12, 14].map { NSRange(location: $0, length: 1) })
    _ = concealer.takePendingDirtyRanges()
    concealer.selectionDidChange([NSRange(location: 0, length: 8)], text: text)      // 1〜2 行目
    #expect(concealer.takePendingDirtyRanges() == [NSRange(location: 0, length: 8)])
    concealer.selectionDidChange([NSRange(location: 0, length: 12)], text: text)     // 3 行目まで伸ばす
    #expect(concealer.takePendingDirtyRanges() == [NSRange(location: 8, length: 4)])
    concealer.selectionDidChange([NSRange(location: 4, length: 8)], text: text)      // 先頭を 1 行縮める
    #expect(concealer.takePendingDirtyRanges() == [NSRange(location: 0, length: 4)])
    #expect(LivePreviewConcealer.subtracting([NSRange(location: 2, length: 2)], from: [NSRange(location: 0, length: 6)])
            == [NSRange(location: 0, length: 2), NSRange(location: 4, length: 2)])
    #expect(concealer.containsMarker(in: NSRange(location: 1, length: 1)) == false)
    #expect(concealer.containsMarker(in: NSRange(location: 1, length: 2)))
}

@MainActor @Test func concealerTracksBulletsSeparatelyFromHiddenMarkers() {
    let concealer = LivePreviewConcealer()
    concealer.isEnabled = true
    // "- a\n**b**\n": 箇条書きの記号(位置 0)と隠すマーカー(4, 7)
    concealer.update(markers: [NSRange(location: 4, length: 2), NSRange(location: 7, length: 2)], bullets: [NSRange(location: 0, length: 1)])
    #expect(concealer.markers == [NSRange(location: 0, length: 1), NSRange(location: 4, length: 2), NSRange(location: 7, length: 2)])
    #expect(concealer.isBullet(NSRange(location: 0, length: 1)))
    #expect(!concealer.isBullet(NSRange(location: 4, length: 2)))
    _ = concealer.takePendingDirtyRanges()
    // 同じレンジが箇条書きでなくなった(隠すマーカーのまま)だけでも、その段落を作り直す
    concealer.update(markers: [NSRange(location: 0, length: 1), NSRange(location: 4, length: 2), NSRange(location: 7, length: 2)], bullets: [])
    #expect(concealer.takePendingDirtyRanges() == [NSRange(location: 0, length: 1)])
    #expect(!concealer.isBullet(NSRange(location: 0, length: 1)))
}

@MainActor @Test func togglingLivePreviewQueuesAFullRegeneration() {
    let concealer = LivePreviewConcealer()
    concealer.update(markers: [NSRange(location: 0, length: 1)])
    #expect(concealer.setEnabled(true, documentLength: 10))
    #expect(concealer.takePendingDirtyRanges() == [NSRange(location: 0, length: 10)])
    #expect(!concealer.setEnabled(true, documentLength: 10))
    #expect(concealer.setEnabled(false, documentLength: 0))
    #expect(concealer.takePendingDirtyRanges().isEmpty)
}

@MainActor @Test func losingEditorFocusHidesTheCaretLineAndRegainingItShowsItAgain() {
    let concealer = LivePreviewConcealer()
    concealer.isEnabled = true
    let text = "*a*\nplain\n*c*\n" as NSString
    concealer.update(markers: [0, 2, 10, 12].map { NSRange(location: $0, length: 1) })
    concealer.selectionDidChange([NSRange(location: 1, length: 0)], text: text)
    _ = concealer.takePendingDirtyRanges()
    #expect(concealer.isEditorFocused)
    #expect(concealer.isFocused(paragraph: NSRange(location: 0, length: 4)))

    // フォーカスを失う: キャレットの段落のマーカーだけ作り直し(再生成側が段落へ広げる)、以後はどの段落にもフォーカスが無い
    #expect(concealer.editorFocusDidChange(false))
    #expect(concealer.takePendingDirtyRanges() == [NSRange(location: 0, length: 1), NSRange(location: 2, length: 1)])
    #expect(!concealer.isFocused(paragraph: NSRange(location: 0, length: 4)))
    #expect(concealer.focusedParagraphs == [NSRange(location: 0, length: 4)], "the selection is still tracked")
    #expect(!concealer.editorFocusDidChange(false))

    // フォーカスの無い間の選択変更は追従するだけで、作り直す段落は無い(全行が隠れている)
    concealer.selectionDidChange([NSRange(location: 11, length: 0)], text: text)
    #expect(concealer.focusedParagraphs == [NSRange(location: 10, length: 4)])
    #expect(concealer.takePendingDirtyRanges().isEmpty)
    #expect(!concealer.isFocused(paragraph: NSRange(location: 10, length: 4)))

    // 戻る: そのときのキャレットの段落(のマーカー)だけ作り直す
    #expect(concealer.editorFocusDidChange(true))
    #expect(concealer.takePendingDirtyRanges() == [NSRange(location: 10, length: 1), NSRange(location: 12, length: 1)])
    #expect(concealer.isFocused(paragraph: NSRange(location: 10, length: 4)))

    // マーカーの無い行にキャレットがあれば、フォーカスの変化で作り直す段落は無い
    concealer.selectionDidChange([NSRange(location: 5, length: 0)], text: text)
    _ = concealer.takePendingDirtyRanges()
    concealer.editorFocusDidChange(false)
    #expect(concealer.takePendingDirtyRanges().isEmpty)

    // 全選択(3 行)でフォーカスを往復しても、無効化されるのはマーカーだけ(マーカーの無い 2 行目は作り直さない)
    concealer.selectionDidChange([NSRange(location: 0, length: text.length)], text: text)
    _ = concealer.takePendingDirtyRanges()
    concealer.editorFocusDidChange(true)
    #expect(concealer.takePendingDirtyRanges() == concealer.markers)
    concealer.editorFocusDidChange(false)
    #expect(concealer.takePendingDirtyRanges() == concealer.markers)

    // 無効なら状態だけ追従する
    concealer.isEnabled = false
    concealer.selectionDidChange([NSRange(location: 1, length: 0)], text: text)
    #expect(concealer.editorFocusDidChange(true))
    #expect(concealer.takePendingDirtyRanges().isEmpty)
}

@MainActor @Test func concealerNoteEditShiftsMarkersAndFocus() {
    let concealer = LivePreviewConcealer()
    concealer.isEnabled = true
    let text = "**a**\n*b*\n" as NSString
    concealer.update(markers: [NSRange(location: 0, length: 2), NSRange(location: 3, length: 2), NSRange(location: 6, length: 1), NSRange(location: 8, length: 1)])
    concealer.selectionDidChange([NSRange(location: 7, length: 0)], text: text)
    _ = concealer.takePendingDirtyRanges()
    // 位置 2 に 1 文字挿入: 交差する "**"(3,2) は残り、後ろは +1、編集と交差するものは落ちる
    concealer.noteEdit(editedRange: NSRange(location: 2, length: 1), changeInLength: 1)
    #expect(concealer.markers == [NSRange(location: 0, length: 2), NSRange(location: 4, length: 2), NSRange(location: 7, length: 1), NSRange(location: 9, length: 1)])
    #expect(concealer.focusedParagraphs == [NSRange(location: 7, length: 4)])
    concealer.noteEdit(editedRange: NSRange(location: 1, length: 0), changeInLength: -1)
    #expect(concealer.markers == [NSRange(location: 3, length: 2), NSRange(location: 6, length: 1), NSRange(location: 8, length: 1)])
}

// MARK: - 表示(ヘッドレスの TextKit 2 スタック)

@MainActor
private func makeTextKitStack(_ text: String) -> (NSTextContentStorage, NSTextLayoutManager) {
    let contentStorage = NSTextContentStorage()
    let layoutManager = NSTextLayoutManager()
    contentStorage.addTextLayoutManager(layoutManager)
    let container = NSTextContainer(size: CGSize(width: 400, height: 0))
    layoutManager.textContainer = container
    contentStorage.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0), with: text)
    return (contentStorage, layoutManager)
}

/// 全段落の表示用段落を作り直させる(エンジンの regenerateParagraphs と同じ経路)。
@MainActor
private func regenerateAllParagraphs(in contentStorage: NSTextContentStorage) {
    let storage = contentStorage.textStorage!
    contentStorage.performEditingTransaction {
        storage.edited(.editedAttributes, range: NSRange(location: 0, length: storage.length), changeInLength: 0)
    }
}

/// range の表示矩形(折り返しがあれば合成)。
@MainActor
func segmentFrame(of range: NSRange, in layoutManager: NSTextLayoutManager) -> CGRect {
    let contentManager = layoutManager.textContentManager!
    layoutManager.ensureLayout(for: layoutManager.documentRange)
    let start = contentManager.location(contentManager.documentRange.location, offsetBy: range.location)!
    let end = contentManager.location(start, offsetBy: range.length)!
    var frame = CGRect.null
    layoutManager.enumerateTextSegments(in: NSTextRange(location: start, end: end)!, type: .standard, options: []) { _, segment, _, _ in
        frame = frame.union(segment)
        return true
    }
    // セグメントが無い(レイアウト欠落・レンジ対応の不具合)ときに「幅 0 = 隠れた」と誤認しないよう失敗にする
    if frame.isNull { Issue.record("no text segment for \(range)") }
    return frame
}

@MainActor @Test func concealedMarkersHaveZeroWidthAndFocusedLineShowsThem() {
    let markdown = "**bold** text\nplain\n"
    let (contentStorage, layoutManager) = makeTextKitStack(markdown)
    let engine = MarkdownEditorEngine(theme: .default)
    let highlighter = engine.highlighter
    highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    let concealer = engine.livePreview
    concealer.isEnabled = true
    concealer.update(markers: highlighter.currentPlan.concealableMarkers)
    concealer.selectionDidChange([NSRange(location: 15, length: 0)], text: markdown as NSString)
    _ = concealer.takePendingDirtyRanges()
    // NSTextContentStorage の delegate は weak なので、テスト中は強参照で保持する
    let delegate = EditorContentStorageDelegate(
        foldingController: engine.foldingController, fragmentProvider: engine.fragmentProvider, livePreview: concealer)
    contentStorage.delegate = delegate
    defer { withExtendedLifetime(delegate) {} }
    regenerateAllParagraphs(in: contentStorage)

    let markerWidth = segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width
    let bold = segmentFrame(of: NSRange(location: 2, length: 4), in: layoutManager)
    let plain = segmentFrame(of: NSRange(location: 14, length: 5), in: layoutManager)
    #expect(markerWidth < 0.1)
    // 隠れた "**" の直後の文字が行頭(lineFragmentPadding)から始まる
    #expect(abs(bold.minX - plain.minX) < 0.1)
    #expect(bold.height == plain.height)
    // ストレージは変換されていない
    #expect(contentStorage.textStorage!.string == markdown)
    #expect((contentStorage.textStorage!.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize == MarkdownTheme.default.bodyFont.pointSize)

    // キャレットを 1 行目へ: 段落を作り直すと "**" が見える
    concealer.selectionDidChange([NSRange(location: 3, length: 0)], text: markdown as NSString)
    #expect(concealer.takePendingDirtyRanges() == [NSRange(location: 0, length: 14)])
    regenerateAllParagraphs(in: contentStorage)
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width > 5)
}

@MainActor @Test func markerOnlyLineKeepsItsHeightWhenConcealed() {
    let markdown = "> a\n>\n> b\n"
    let (contentStorage, layoutManager) = makeTextKitStack(markdown)
    let engine = MarkdownEditorEngine(theme: .default)
    engine.highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    let concealer = engine.livePreview
    concealer.isEnabled = true
    concealer.update(markers: engine.highlighter.currentPlan.concealableMarkers)
    concealer.selectionDidChange([NSRange(location: 10, length: 0)], text: markdown as NSString)
    // NSTextContentStorage の delegate は weak なので、テスト中は強参照で保持する
    let delegate = EditorContentStorageDelegate(
        foldingController: engine.foldingController, fragmentProvider: engine.fragmentProvider, livePreview: concealer)
    contentStorage.delegate = delegate
    defer { withExtendedLifetime(delegate) {} }
    regenerateAllParagraphs(in: contentStorage)

    var heights: [CGFloat] = []
    layoutManager.ensureLayout(for: layoutManager.documentRange)
    layoutManager.enumerateTextLayoutFragments(from: nil, options: []) { fragment in
        heights.append(fragment.layoutFragmentFrame.height)
        return true
    }
    // "> a" / ">" / "> b" の 3 段落(+ 末尾の空行)。">" だけの行も他の行と同じ高さ
    #expect(heights.count >= 3)
    #expect(heights[1] > 10)
    #expect(abs(heights[1] - heights[0]) < 0.5)
    // ">" は幅ゼロ
    #expect(segmentFrame(of: NSRange(location: 4, length: 1), in: layoutManager).width < 0.1)
}

@MainActor @Test func veryLongConcealedMarkerLeavesNoVisibleWidthAndDoesNotWrap() {
    // data URL のような 1 万文字超のリンク先も、隠れれば後続の文字は行頭のすぐ隣に来て、行も増えない
    let destination = "https://example.com/" + String(repeating: "a", count: 20_000)
    let markdown = "[t](\(destination)) end\nplain\n"
    let (contentStorage, layoutManager) = makeTextKitStack(markdown)
    let engine = MarkdownEditorEngine(theme: .default)
    engine.highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    let concealer = engine.livePreview
    concealer.isEnabled = true
    concealer.update(markers: engine.highlighter.currentPlan.concealableMarkers)
    let length = (markdown as NSString).length
    concealer.selectionDidChange([NSRange(location: length - 3, length: 0)], text: markdown as NSString)
    let delegate = EditorContentStorageDelegate(
        foldingController: engine.foldingController, fragmentProvider: engine.fragmentProvider, livePreview: concealer)
    contentStorage.delegate = delegate
    defer { withExtendedLifetime(delegate) {} }
    regenerateAllParagraphs(in: contentStorage)

    let t = segmentFrame(of: NSRange(location: 1, length: 1), in: layoutManager)
    let endWord = segmentFrame(of: NSRange(location: length - 10, length: 3), in: layoutManager)  // "end"
    #expect(abs(endWord.minX - t.maxX - t.width) < 0.5, "\(endWord) vs \(t)")  // "t" + 空白 1 文字ぶんだけ右
    #expect(endWord.minY == t.minY, "the hidden destination must not wrap the line")
    var lineCount = 0
    layoutManager.enumerateTextLayoutFragments(from: nil, options: []) { fragment in
        lineCount += fragment.textLineFragments.count
        return true
    }
    #expect(lineCount <= 3, "one line for the link, one for plain, at most one trailing empty line: \(lineCount)")
}

@MainActor @Test func tabInHeadingMarkerIsConcealedToo() {
    let markdown = "#\tTitle\nplain\n"
    let (contentStorage, layoutManager) = makeTextKitStack(markdown)
    let engine = MarkdownEditorEngine(theme: .default)
    engine.highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    let concealer = engine.livePreview
    concealer.isEnabled = true
    concealer.update(markers: engine.highlighter.currentPlan.concealableMarkers)
    #expect(concealer.markers == [NSRange(location: 0, length: 2)])
    concealer.selectionDidChange([NSRange(location: 10, length: 0)], text: markdown as NSString)
    let delegate = EditorContentStorageDelegate(
        foldingController: engine.foldingController, fragmentProvider: engine.fragmentProvider, livePreview: concealer)
    contentStorage.delegate = delegate
    defer { withExtendedLifetime(delegate) {} }
    regenerateAllParagraphs(in: contentStorage)
    let title = segmentFrame(of: NSRange(location: 2, length: 5), in: layoutManager)
    let plain = segmentFrame(of: NSRange(location: 8, length: 5), in: layoutManager)
    #expect(abs(title.minX - plain.minX) < 0.1, "the tab after # must not advance to a tab stop: \(title) vs \(plain)")
}

@MainActor @Test func markerOnlyLineHeightFollowsTheMarkerFontNotTheNewline() {
    // syntaxMarker のフォントが本文より小さいテーマ: ">" だけの行は Source でも隠しても同じ高さ
    var theme = MarkdownTheme.default
    theme.styles[.syntaxMarker] = MarkdownTheme.Style(font: .systemFont(ofSize: 8), foregroundColor: .gray)
    let markdown = ">\nplain\n"
    func lineHeights(concealed: Bool) -> [CGFloat] {
        let (contentStorage, layoutManager) = makeTextKitStack(markdown)
        let engine = MarkdownEditorEngine(theme: theme)
        engine.highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
        let concealer = engine.livePreview
        concealer.isEnabled = concealed
        concealer.update(markers: engine.highlighter.currentPlan.concealableMarkers)
        concealer.selectionDidChange([NSRange(location: 4, length: 0)], text: markdown as NSString)
        let delegate = EditorContentStorageDelegate(
            foldingController: engine.foldingController, fragmentProvider: engine.fragmentProvider, livePreview: concealer)
        contentStorage.delegate = delegate
        regenerateAllParagraphs(in: contentStorage)
        layoutManager.ensureLayout(for: layoutManager.documentRange)
        var heights: [CGFloat] = []
        layoutManager.enumerateTextLayoutFragments(from: nil, options: []) { heights.append($0.layoutFragmentFrame.height); return true }
        withExtendedLifetime(delegate) {}
        return heights
    }
    let source = lineHeights(concealed: false)
    let hidden = lineHeights(concealed: true)
    #expect(source.count >= 2 && hidden.count >= 2)
    #expect(abs(source[0] - hidden[0]) < 0.5, "source \(source) vs hidden \(hidden)")
}

@MainActor @Test func enablingLivePreviewOnAHugeSingleLineIsNotQuadratic() {
    // 1 行に 16,000 個の強調(マーカー 32,000 個)。段落の算出がマーカーごとだと数秒かかる。
    let markdown = String(repeating: "a*b*", count: 16_000) + "\n"
    let scrollView = MarkdownTextView.scrollableMarkdownEditor()
    let textView = scrollView.documentView as! MarkdownTextView
    scrollView.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
    textView.string = markdown
    textView.highlightAll()
    textView.setSelectedRange(NSRange(location: (markdown as NSString).length, length: 0))
    let clock = ContinuousClock()
    let elapsed = clock.measure { textView.isLivePreviewEnabled = true }
    #expect(elapsed < .seconds(1), "\(elapsed)")
}

@MainActor @Test func disabledConcealerLeavesDisplayParagraphsAlone() {
    let markdown = "**bold**\n"
    let (contentStorage, layoutManager) = makeTextKitStack(markdown)
    let engine = MarkdownEditorEngine(theme: .default)
    engine.highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager)
    let concealer = engine.livePreview
    concealer.update(markers: engine.highlighter.currentPlan.concealableMarkers)
    concealer.selectionDidChange([NSRange(location: 9, length: 0)], text: markdown as NSString)
    #expect(concealer.textParagraph(with: NSRange(location: 0, length: 9), base: nil, in: contentStorage) == nil)
    // NSTextContentStorage の delegate は weak なので、テスト中は強参照で保持する
    let delegate = EditorContentStorageDelegate(
        foldingController: engine.foldingController, fragmentProvider: engine.fragmentProvider, livePreview: concealer)
    contentStorage.delegate = delegate
    defer { withExtendedLifetime(delegate) {} }
    regenerateAllParagraphs(in: contentStorage)
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width > 5)
}

// MARK: - MarkdownTextView(AppKit)

/// ウィンドウに載せて first responder にした text view(フォーカスのある行のマーカーが見える前提)。
/// 呼び出し側はウィンドウを生かしておく(`withExtendedLifetime`)。
@MainActor
private func makeFocusedTextView(_ markdown: String) -> (NSWindow, MarkdownTextView) {
    let scrollView = MarkdownTextView.scrollableMarkdownEditor()
    let textView = scrollView.documentView as! MarkdownTextView
    scrollView.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
    let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = scrollView
    textView.string = markdown
    textView.highlightAll()
    #expect(window.makeFirstResponder(textView))
    return (window, textView)
}

@MainActor @Test func textViewLivePreviewFollowsCaretAndKeepsString() {
    let markdown = "# Title\n\nsome **bold** [link](https://x.y)\n"
    let (window, textView) = makeFocusedTextView(markdown)
    defer { withExtendedLifetime(window) {} }
    textView.isLivePreviewEnabled = true
    textView.setSelectedRange(NSRange(location: 0, length: 0))
    let layoutManager = textView.textLayoutManager!

    // キャレットは見出し行: 見出しのマーカーは見え、3 行目のマーカーは隠れる
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width > 5)
    #expect(segmentFrame(of: NSRange(location: 14, length: 2), in: layoutManager).width < 0.1)
    #expect(segmentFrame(of: NSRange(location: 23, length: 1), in: layoutManager).width < 0.1)   // "["
    #expect(segmentFrame(of: NSRange(location: 28, length: 14), in: layoutManager).width < 0.1)  // "](https://x.y)"
    #expect(segmentFrame(of: NSRange(location: 24, length: 4), in: layoutManager).width > 5)     // "link"

    // キャレットを 3 行目へ
    textView.setSelectedRange(NSRange(location: 12, length: 0))
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width < 0.1)
    #expect(segmentFrame(of: NSRange(location: 14, length: 2), in: layoutManager).width > 5)
    #expect(segmentFrame(of: NSRange(location: 28, length: 14), in: layoutManager).width > 5)

    // 選択範囲が 1 行目と 3 行目に触れる: 両方見える
    textView.setSelectedRange(NSRange(location: 2, length: 12))
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width > 5)
    #expect(segmentFrame(of: NSRange(location: 14, length: 2), in: layoutManager).width > 5)

    // 切ると全部見える。文字列は終始そのまま
    textView.setSelectedRange(NSRange(location: 0, length: 0))
    textView.isLivePreviewEnabled = false
    #expect(segmentFrame(of: NSRange(location: 14, length: 2), in: layoutManager).width > 5)
    #expect(textView.string == markdown)
}

/// 表示用段落の文字列(ストレージではなく、レイアウトに使われている段落)。
@MainActor
private func displayedParagraph(at location: Int, in textView: MarkdownTextView) -> String? {
    let layoutManager = textView.textLayoutManager!
    let contentManager = layoutManager.textContentManager!
    guard let textLocation = contentManager.location(contentManager.documentRange.location, offsetBy: location) else { return nil }
    layoutManager.ensureLayout(for: NSTextRange(location: textLocation))
    let paragraph = layoutManager.textLayoutFragment(for: textLocation)?.textElement as? NSTextParagraph
    return paragraph?.attributedString.string
}

/// Live Preview の箇条書き(Laperm issue #5): フォーカスの無い行の `-` `*` `+` は表示だけ「•」になる
/// (同じ長さの文字に差し替えるので位置はずれない)。番号付きリストとキャレットのある行はそのまま、Source では何もしない、
/// ストレージは変えない。
@MainActor @Test func textViewLivePreviewShowsBulletsForUnorderedListMarkers() {
    let markdown = "intro\n\n- one\n* two\n+ three\n1. four\n  - nested\n- [ ] task\n"
    let (window, textView) = makeFocusedTextView(markdown)
    defer { withExtendedLifetime(window) {} }
    textView.isLivePreviewEnabled = true
    textView.setSelectedRange(NSRange(location: 0, length: 0))
    let text = markdown as NSString
    func line(_ prefix: String) -> Int { text.range(of: prefix).location }
    #expect(displayedParagraph(at: line("- one"), in: textView) == "• one\n")
    #expect(displayedParagraph(at: line("* two"), in: textView) == "• two\n")
    #expect(displayedParagraph(at: line("+ three"), in: textView) == "• three\n")
    #expect(displayedParagraph(at: line("1. four"), in: textView) == "1. four\n")
    #expect(displayedParagraph(at: line("  - nested"), in: textView) == "  • nested\n")
    #expect(displayedParagraph(at: line("- [ ] task"), in: textView)?.hasPrefix("• ") == true)

    // キャレットのある行は元の記号のまま
    textView.setSelectedRange(NSRange(location: line("- one") + 3, length: 0))
    #expect(displayedParagraph(at: line("- one"), in: textView) == "- one\n")
    #expect(displayedParagraph(at: line("* two"), in: textView) == "• two\n")

    // Source では差し替えない。文字列は終始そのまま
    textView.isLivePreviewEnabled = false
    #expect(displayedParagraph(at: line("* two"), in: textView) == "* two\n")
    #expect(textView.string == markdown)
}

/// 箇条書きの「•」は表示だけ: 選択のコピー・アクセシビリティ・クリック位置はストレージの `-` のまま(レビュー 6957a68)。
@MainActor @Test func bulletDisplayKeepsCopySelectionAndAccessibilityOnTheStorage() throws {
    let markdown = "intro\n\n- one\n- two\n"
    let (window, textView) = makeFocusedTextView(markdown)
    defer { withExtendedLifetime(window) {} }
    textView.isLivePreviewEnabled = true
    textView.setSelectedRange(NSRange(location: 0, length: 0))
    #expect(displayedParagraph(at: 7, in: textView) == "• one\n")
    // 箇条書きの行の文字を読む経路(コピー・サービス・入力メソッドが使う NSTextInputClient)は元の記号を返す
    // (テストの NSTextView はペーストボードへの書き出しを持たないので、同じストレージを読むこの経路で確かめる)
    textView.setSelectedRange(NSRange(location: 7, length: 11))
    #expect(textView.attributedSubstring(forProposedRange: NSRange(location: 7, length: 11), actualRange: nil)?.string == "- one\n- two")
    #expect((textView.string as NSString).substring(with: textView.selectedRange()) == "- one\n- two")
    // アクセシビリティはストレージの文字列
    textView.setSelectedRange(NSRange(location: 0, length: 0))
    #expect(textView.accessibilityValue() as? String == markdown)
    // 「•」の上のクリックは記号の位置(7)に写る(同じ長さの差し替えなので位置はずれない)
    let bullet = segmentFrame(of: NSRange(location: 7, length: 1), in: textView.textLayoutManager!)
    let origin = textView.textContainerOrigin
    let point = CGPoint(x: bullet.minX + origin.x + 1, y: bullet.midY + origin.y)
    #expect(textView.characterIndexForInsertion(at: point) == 7)
}

/// 箇条書きは編集で位置が動いても「•」のまま(再パース前の `noteEdit` の追従も)、リストでなくなれば元の文字、
/// Undo・Source との往復でも正しく戻る。リストの記号でない `-` / `*`(水平線・Setext の下線・強調・コードの中)は差し替えない。
@MainActor @Test func bulletsFollowEditsUndoAndModeChangesAndSkipNonListMarkers() throws {
    let markdown = "intro\n\n- item\n\n---\n\n*em*\n\nSetext\n---\n\n```\n- code\n```\n\n- [ ] task\n"
    let (window, textView) = makeFocusedTextView(markdown)
    defer { withExtendedLifetime(window) {} }
    // 再パースを必ず同期にする(負荷でパースが閾値を超えるとバックグラウンドへ回り、highlightNow が同期を待たない)
    textView.markdownHighlighter.backgroundParseThreshold = .seconds(60)
    textView.isLivePreviewEnabled = true
    textView.setSelectedRange(NSRange(location: 0, length: 0))
    func line(_ prefix: String) -> Int { (textView.string as NSString).range(of: prefix).location }
    #expect(displayedParagraph(at: line("- item"), in: textView) == "• item\n")
    #expect(displayedParagraph(at: line("---\n\n*em*"), in: textView)?.hasPrefix("•") == false)
    #expect(displayedParagraph(at: line("*em*"), in: textView)?.contains("•") == false)
    #expect(displayedParagraph(at: line("Setext\n---") + 7, in: textView)?.hasPrefix("•") == false)
    // コードブロックは Live Preview で箱に折りたたまれるので、表示ではなく差し替えの対象かどうかを見る
    #expect(!textView.engine.livePreview.isBullet(NSRange(location: line("- code"), length: 1)))
    #expect(!textView.engine.livePreview.isBullet(NSRange(location: line("---\n\n*em*"), length: 1)))
    #expect(!textView.engine.livePreview.isBullet(NSRange(location: line("*em*"), length: 1)))
    #expect(displayedParagraph(at: line("- [ ] task"), in: textView) == "• [ ] task\n", "the task box stays as typed")

    // 前に文字を足す: 再パースの前(`noteEdit` で追従)も後も「•」のまま
    textView.insertText("XX", replacementRange: NSRange(location: 0, length: 0))
    textView.setSelectedRange(NSRange(location: 0, length: 0))
    #expect(displayedParagraph(at: line("- item"), in: textView) == "• item\n")
    textView.highlightNow()
    #expect(displayedParagraph(at: line("- item"), in: textView) == "• item\n")

    // リストでなくする("- " を消す): キャレットは別の行のまま、差し替えが消える
    let item = line("- item")
    textView.insertText("", replacementRange: NSRange(location: item, length: 2))
    textView.highlightNow()
    textView.setSelectedRange(NSRange(location: 0, length: 0))
    #expect(displayedParagraph(at: item, in: textView) == "item\n")
    // Undo で戻ると「•」も戻る
    textView.undoManager?.undo()
    textView.highlightNow()
    textView.setSelectedRange(NSRange(location: 0, length: 0))
    #expect(textView.string.contains("\n- item\n"))
    #expect(displayedParagraph(at: line("- item"), in: textView) == "• item\n")

    // Source ↔ Live Preview の往復
    textView.isLivePreviewEnabled = false
    #expect(displayedParagraph(at: line("- item"), in: textView) == "- item\n")
    textView.isLivePreviewEnabled = true
    #expect(displayedParagraph(at: line("- item"), in: textView) == "• item\n")
    // フォーカスを失う / 戻る(キャレットの行は元の文字、他の行は「•」)
    textView.setSelectedRange(NSRange(location: line("- item") + 3, length: 0))
    #expect(displayedParagraph(at: line("- item"), in: textView) == "- item\n")
    #expect(window.makeFirstResponder(nil))
    #expect(displayedParagraph(at: line("- item"), in: textView) == "• item\n")
    #expect(window.makeFirstResponder(textView))
    #expect(displayedParagraph(at: line("- item"), in: textView) == "- item\n")
}

@MainActor @Test func textViewLivePreviewSurvivesEditsAndRehighlight() {
    let (window, textView) = makeFocusedTextView("*a*\n\nplain\n")
    defer { withExtendedLifetime(window) {} }
    textView.isLivePreviewEnabled = true
    textView.setSelectedRange(NSRange(location: 5, length: 0))
    let layoutManager = textView.textLayoutManager!
    #expect(segmentFrame(of: NSRange(location: 0, length: 1), in: layoutManager).width < 0.1)

    // 3 行目を強調にする(キャレットのある行なのでマーカーは見える)。1 行目のマーカーは隠れたまま
    textView.insertText("**", replacementRange: NSRange(location: 5, length: 0))
    textView.insertText("**", replacementRange: NSRange(location: 12, length: 0))
    textView.highlightNow()
    #expect(textView.string == "*a*\n\n**plain**\n")
    #expect(segmentFrame(of: NSRange(location: 5, length: 2), in: layoutManager).width > 5)
    #expect(segmentFrame(of: NSRange(location: 0, length: 1), in: layoutManager).width < 0.1)

    // 別の行へ移すと 3 行目のマーカーも隠れる
    textView.setSelectedRange(NSRange(location: 4, length: 0))
    #expect(segmentFrame(of: NSRange(location: 5, length: 2), in: layoutManager).width < 0.1)
    #expect(abs(segmentFrame(of: NSRange(location: 7, length: 5), in: layoutManager).minX - segmentFrame(of: NSRange(location: 1, length: 1), in: layoutManager).minX) < 0.1)

    // テーマ変更後も隠れたまま
    var theme = MarkdownTheme.default
    theme.lineSpacing = 4
    textView.theme = theme
    #expect(segmentFrame(of: NSRange(location: 5, length: 2), in: layoutManager).width < 0.1)
}

@MainActor @Test func textViewLivePreviewHidesEveryLineWhileTheEditorIsNotFirstResponder() {
    let markdown = "# Title\n\nsome **bold**\n"
    let (window, textView) = makeFocusedTextView(markdown)
    defer { withExtendedLifetime(window) {} }
    textView.isLivePreviewEnabled = true
    textView.setSelectedRange(NSRange(location: 0, length: 0))
    let layoutManager = textView.textLayoutManager!
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width > 5)

    // サイドバーのクリックなどで first responder を失う: キャレットの行も隠れる(閲覧表示)
    #expect(window.makeFirstResponder(nil))
    #expect(window.firstResponder !== textView)
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width < 0.1)
    #expect(segmentFrame(of: NSRange(location: 14, length: 2), in: layoutManager).width < 0.1)

    // フォーカスの無い間にキャレットを動かしても全行隠れたまま。戻ると新しいキャレットの行だけ見える
    textView.setSelectedRange(NSRange(location: 14, length: 0))
    #expect(segmentFrame(of: NSRange(location: 14, length: 2), in: layoutManager).width < 0.1)
    #expect(window.makeFirstResponder(textView))
    #expect(segmentFrame(of: NSRange(location: 14, length: 2), in: layoutManager).width > 5)
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width < 0.1)

    // Source ではフォーカスに関わらず全部見える。文字列はそのまま
    #expect(window.makeFirstResponder(nil))
    textView.isLivePreviewEnabled = false
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width > 5)
    #expect(textView.string == markdown)

    // ウィンドウから外れた(first responder でない)まま Live Preview を入れると全行隠れる
    let loose = MarkdownTextView.scrollableMarkdownEditor().documentView as! MarkdownTextView
    loose.string = markdown
    loose.highlightAll()
    loose.isLivePreviewEnabled = true
    loose.setSelectedRange(NSRange(location: 0, length: 0))
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: loose.textLayoutManager!).width < 0.1)
}

@MainActor @Test func textViewLivePreviewFollowsWindowMovesAndIgnoresKeyStatus() {
    let markdown = "# Title\n\nsome **bold**\n"
    let (window, textView) = makeFocusedTextView(markdown)
    defer { withExtendedLifetime(window) {} }
    let scrollView = textView.enclosingScrollView!
    textView.isLivePreviewEnabled = true
    textView.setSelectedRange(NSRange(location: 0, length: 0))
    let layoutManager = textView.textLayoutManager!
    #expect(window.firstResponder === textView)
    #expect(textView.engine.livePreview.isEditorFocused)
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width > 5)

    // ウィンドウが key でなくなるだけでは変えない(first responder のまま)
    window.resignKey()
    #expect(window.firstResponder === textView)
    #expect(textView.engine.livePreview.isEditorFocused)
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width > 5)

    // フォーカス中のビューをウィンドウから外す: first responder でなくなり全行隠れる
    window.contentView = NSView(frame: scrollView.frame)
    #expect(textView.window == nil)
    #expect(window.firstResponder !== textView)
    #expect(!textView.engine.livePreview.isEditorFocused)
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width < 0.1)

    // 別のウィンドウへ載せ直して first responder にする: キャレットの行だけ見える
    let other = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
    defer { withExtendedLifetime(other) {} }
    other.contentView = scrollView
    #expect(textView.window === other)
    #expect(!textView.engine.livePreview.isEditorFocused, "moving into a window does not focus by itself")
    #expect(other.makeFirstResponder(textView))
    #expect(other.firstResponder === textView)
    #expect(textView.engine.livePreview.isEditorFocused)
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width > 5)
    #expect(segmentFrame(of: NSRange(location: 14, length: 2), in: layoutManager).width < 0.1)
}

/// 再生成(processEditing)の通知の中で一度だけエディタへフォーカスを戻す(MainActor 隔離なので Sendable)。
@MainActor
private final class RegenerationRefocuser {
    weak var textView: MarkdownTextView?
    weak var window: NSWindow?
    private(set) var fired = false
    init(textView: MarkdownTextView, window: NSWindow) {
        self.textView = textView
        self.window = window
    }
    func fire() {
        guard let textView, let window, !fired, textView.engine.isRegeneratingParagraphs else { return }
        fired = true
        _ = window.makeFirstResponder(textView)
    }
}

@MainActor @Test func focusChangeDuringParagraphRegenerationIsAppliedWithoutAnotherEvent() {
    // 非フォーカスで 1 行目("# Title")の表示段落を作らせておき、3 行目の再生成(processEditing の通知の中)で
    // フォーカスを戻す。1 行目は保留に積まれるが再生成中なので適用が見送られる → 再生成の終わりで拾われるべき。
    let markdown = "# Title\n\nsome **bold**\n"
    let (window, textView) = makeFocusedTextView(markdown)
    defer { withExtendedLifetime(window) {} }
    textView.isLivePreviewEnabled = true
    textView.setSelectedRange(NSRange(location: 0, length: 0))
    let layoutManager = textView.textLayoutManager!
    #expect(window.makeFirstResponder(nil))
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width < 0.1)

    let storage = textView.textStorage!
    let refocuser = RegenerationRefocuser(textView: textView, window: window)
    let observer = NotificationCenter.default.addObserver(
        forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil
    ) { _ in
        MainActor.assumeIsolated { refocuser.fire() }
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    // 3 行目だけを作り直させる(選択を 3 行目に置いたまま Source ↔ Live Preview ではなく、マーカー更新の経路を使う)
    textView.engine.livePreview.update(markers: [])
    textView.engine.livePreview.update(markers: textView.engine.highlighter.currentPlan.concealableMarkers)
    _ = textView.engine.livePreview.takePendingDirtyRanges()
    textView.engine.regenerateParagraphs(in: [NSRange(location: 14, length: 2)])

    #expect(refocuser.fired, "the notification must have fired inside the regeneration")
    #expect(window.firstResponder === textView)
    #expect(textView.engine.livePreview.isEditorFocused)
    #expect(!textView.engine.livePreview.hasPendingDirtyRanges, "the caret line must not stay pending")
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width > 5, "the caret line shows its markers without another event")
}

@MainActor @Test func editorViewAppliesLivePreviewSetting() {
    let textView = MarkdownTextView()
    var text = "x"
    let binding = Binding(get: { text }, set: { text = $0 })
    MarkdownEditorView(text: binding).livePreviewEnabled(true).apply(to: textView)
    #expect(textView.isLivePreviewEnabled)
    MarkdownEditorView(text: binding).apply(to: textView)
    #expect(!textView.isLivePreviewEnabled)
}

/// クリックの追跡中(mouseDown からボタンを離すまで)は Syntax Marker を見せる再生成を保留し、離したときに反映する。
/// 見せた瞬間にレイアウトがずれると、NSTextView が離した点で選択を決め直すときに別の文字に写像され、見出しの行末より右を
/// クリックしただけで行末までが選択されていた(Laperm `testLongTitleWrapsAboveTheEditor`)。
@MainActor @Test func paragraphRegenerationWaitsUntilTheMouseIsReleased() {
    let textView = MarkdownTextView()
    textView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    textView.isLivePreviewEnabled = true
    textView.string = "# Long title\nbody"
    textView.highlightAll()
    let layoutManager = textView.textLayoutManager!
    // 閲覧表示(フォーカス無し): `# ` は幅 0
    textView.engine.editorFocusDidChange(false)
    layoutManager.ensureLayout(for: layoutManager.documentRange)
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width < 0.1)

    // クリック: 追跡中に first responder になりキャレットが行末に置かれても、`# ` はまだ隠れたまま
    textView.engine.isMouseTracking = true
    textView.engine.editorFocusDidChange(true)
    textView.setSelectedRange(NSRange(location: 12, length: 0))
    layoutManager.ensureLayout(for: layoutManager.documentRange)
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width < 0.1, "no relayout while the button is down")

    // 離すと、キャレットの行の `# ` が見える
    textView.engine.isMouseTracking = false
    layoutManager.ensureLayout(for: layoutManager.documentRange)
    #expect(segmentFrame(of: NSRange(location: 0, length: 2), in: layoutManager).width > 5, "the pending regeneration is applied on release")
}
#endif

// MARK: - Setext 見出しの下線

#if os(macOS)
@MainActor
private func fragmentHeights(in textView: MarkdownTextView) -> [CGFloat] {
    let layoutManager = textView.textLayoutManager!
    layoutManager.ensureLayout(for: layoutManager.documentRange)
    var heights: [CGFloat] = []
    layoutManager.enumerateTextLayoutFragments(from: nil, options: []) { heights.append($0.layoutFragmentFrame.height); return true }
    return heights
}

@MainActor @Test func hiddenSetextUnderlineCollapsesItsLine() {
    let markdown = "Title\n=====\nbody\n"
    let (window, textView) = makeFocusedTextView(markdown)
    defer { withExtendedLifetime(window) {} }
    textView.isLivePreviewEnabled = true
    textView.setSelectedRange(NSRange(location: 14, length: 0))   // "body" の行
    let hidden = fragmentHeights(in: textView)
    #expect(hidden.count >= 3)
    // 下線の行は潰れる(見出しの高さの空行を残さない)
    #expect(hidden[1] < 1, "\(hidden)")
    // 潰れた行には行番号を出さない(前の行の番号に重なる)
    let layoutManager = textView.textLayoutManager!
    var numbers: [Int] = []
    layoutManager.enumerateTextLayoutFragments(from: nil, options: []) { fragment in
        if let line = textView.engine.gutterLine(for: fragment) { numbers.append(line.number) }
        return true
    }
    #expect(!numbers.contains(2), "\(numbers)")
    #expect(numbers.prefix(2) == [1, 3])
    // キャレットを下線の行へ: 記号が見えて、見出しの高さに戻る
    textView.setSelectedRange(NSRange(location: 8, length: 0))
    let shown = fragmentHeights(in: textView)
    #expect(shown[1] > 10, "\(shown)")
}

@MainActor @Test func hiddenThematicBreakKeepsItsLine() {
    // 水平線の行は潰さない(罫線を描く場所)
    let markdown = "a\n\n---\n\nbody\n"
    let (window, textView) = makeFocusedTextView(markdown)
    defer { withExtendedLifetime(window) {} }
    textView.isLivePreviewEnabled = true
    textView.setSelectedRange(NSRange(location: 8, length: 0))
    #expect(fragmentHeights(in: textView)[2] > 10)
}

@MainActor @Test func setextUnderlinesAreTheConcealableMarkersInsideHeadings() {
    let text = "Title\n=====\n\n# A #\n\nx\n\n---\n" as NSString
    let plan = MarkdownParser().highlightPlan(for: text as String)
    #expect(MarkdownEditorEngine.setextUnderlines(in: plan, text: text) == [NSRange(location: 6, length: 5)])
}
#endif
