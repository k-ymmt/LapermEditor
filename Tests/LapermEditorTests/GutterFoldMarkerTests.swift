#if os(macOS)
import AppKit
import Foundation
import Testing
@testable import LapermEditor

@MainActor
private func makeGutterWithLines() -> (LineNumberGutterView, MarkdownTextView) {
    let scrollView = MarkdownTextView.scrollableMarkdownEditor()
    scrollView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    scrollView.layoutSubtreeIfNeeded()
    let textView = scrollView.documentView as! MarkdownTextView
    let gutter = scrollView.verticalRulerView as! LineNumberGutterView
    gutter.lines = [
        .init(number: 1, yInTextView: 0,
              foldMarker: .init(headingLocation: 0, isFolded: false)),
        .init(number: 2, yInTextView: 20, foldMarker: nil),
        .init(number: 3, yInTextView: 40,
              foldMarker: .init(headingLocation: 16, isFolded: true)),
    ]
    return (gutter, textView)
}

@MainActor @Test func hitTestFindsChevronOnMarkerLine() {
    let (gutter, textView) = makeGutterWithLines()
    let y0 = gutter.convert(NSPoint(x: 0, y: 0), from: textView).y
    let hit = gutter.foldMarkerHeadingLocation(atPoint: NSPoint(x: 8, y: y0 + 4))
    #expect(hit == 0)
}

@MainActor @Test func hitTestMissesLinesWithoutMarkerAndRightSide() {
    let (gutter, textView) = makeGutterWithLines()
    let y1 = gutter.convert(NSPoint(x: 0, y: 20), from: textView).y
    #expect(gutter.foldMarkerHeadingLocation(atPoint: NSPoint(x: 8, y: y1 + 4)) == nil)
    let y0 = gutter.convert(NSPoint(x: 0, y: 0), from: textView).y
    // シェブロン列(左端 16pt)より右は行番号領域なのでヒットしない
    #expect(gutter.foldMarkerHeadingLocation(atPoint: NSPoint(x: 30, y: y0 + 4)) == nil)
}

@MainActor @Test func mouseDownOnChevronInvokesCallback() {
    let (gutter, textView) = makeGutterWithLines()
    var toggled: [Int] = []
    gutter.onToggleFold = { toggled.append($0) }
    let y2 = gutter.convert(NSPoint(x: 0, y: 40), from: textView).y
    // mouseDown 相当の分岐をテストから直接呼ぶ(イベント合成不要の継ぎ目)
    if let headingLocation = gutter.foldMarkerHeadingLocation(
        atPoint: NSPoint(x: 8, y: y2 + 4)) {
        gutter.onToggleFold?(headingLocation)
    }
    #expect(toggled == [16])
}

// H1/H2 のように実フラグメント高がガター数字フォントの固定行高より大きい場合、
// 従来は行下半分がデッドゾーンになりシェブロンをクリックできなかった。
@MainActor @Test func hitTestCoversFullFragmentHeightForTallHeadings() {
    let (gutter, textView) = makeGutterWithLines()
    gutter.lines = [
        .init(number: 1, yInTextView: 0, heightInTextView: 34,
              foldMarker: .init(headingLocation: 0, isFolded: false)),
    ]
    let y0 = gutter.convert(NSPoint(x: 0, y: 0), from: textView).y
    // 従来の固定行高(~17pt)では届かなかった行下部でもヒットする
    #expect(gutter.foldMarkerHeadingLocation(atPoint: NSPoint(x: 8, y: y0 + 28)) == 0)
    // フラグメント高を超えた位置はヒットしない
    #expect(gutter.foldMarkerHeadingLocation(atPoint: NSPoint(x: 8, y: y0 + 40)) == nil)
}

// viewport 収集の統合確認: 見出し行に foldMarker が付く
@MainActor @Test func viewportPassCollectsFoldMarkersForHeadingLines() {
    let scrollView = MarkdownTextView.scrollableMarkdownEditor()
    scrollView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    scrollView.layoutSubtreeIfNeeded()
    let textView = scrollView.documentView as! MarkdownTextView
    textView.string = "# A\nbody1\nbody2\n# B\nafter"
    textView.highlightAll()
    textView.textLayoutManager!.textViewportLayoutController.layoutViewport()
    let gutter = scrollView.verticalRulerView as! LineNumberGutterView
    let markers = gutter.lines.compactMap(\.foldMarker)
    #expect(markers.map(\.headingLocation) == [0, 16])
    #expect(markers.allSatisfy { !$0.isFolded })
}

// 回帰確認: 折畳が 1 件もない状態で isFoldingEnabled をトグルしても
// (applyFoldingChanges の dirty レンジが空で早期リターンする状況でも)
// ガターの foldMarker 収集(collectedLines)が現在の有効状態に追従すること。
@MainActor @Test func togglingFoldingEnabledRefreshesGutterMarkersWithNoActiveFold() {
    let scrollView = MarkdownTextView.scrollableMarkdownEditor()
    scrollView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    scrollView.layoutSubtreeIfNeeded()
    let textView = scrollView.documentView as! MarkdownTextView
    textView.string = "# A\nbody1\nbody2\n# B\nafter"
    textView.highlightAll()
    let controller = textView.textLayoutManager!.textViewportLayoutController
    controller.layoutViewport()
    let gutter = scrollView.verticalRulerView as! LineNumberGutterView
    #expect(!gutter.lines.compactMap(\.foldMarker).isEmpty)

    // 折畳を無効化(アクティブな折畳なし → dirty レンジは空のまま)
    textView.isFoldingEnabled = false
    controller.layoutViewport()
    #expect(gutter.lines.compactMap(\.foldMarker).isEmpty)

    // 再度有効化するとシェブロンが戻る
    textView.isFoldingEnabled = true
    controller.layoutViewport()
    #expect(!gutter.lines.compactMap(\.foldMarker).isEmpty)
}

@MainActor @Test func gutterLinesAccountForTextContainerInset() {
    // フラグメント frame はコンテナ座標なので、textContainerInset ぶんずらしてビュー座標にする
    // (UIKit 版と同じ扱い。以前は AppKit 版だけ無視していた)
    let scrollView = MarkdownTextView.scrollableMarkdownEditor()
    scrollView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    scrollView.layoutSubtreeIfNeeded()
    let textView = scrollView.documentView as! MarkdownTextView
    textView.textContainerInset = NSSize(width: 0, height: 12)
    textView.string = "one\ntwo"
    textView.highlightAll()
    textView.textLayoutManager!.textViewportLayoutController.layoutViewport()
    let gutter = scrollView.verticalRulerView as! LineNumberGutterView
    #expect(gutter.lines.first?.yInTextView == 12)
}
// MARK: - 背景(Laperm issue #8)

/// ガターをオフスクリーン描画したビットマップと、ガター座標(pt、flipped でない)→ ピクセルの変換。
@MainActor
private func renderGutter(_ gutter: LineNumberGutterView) throws -> (NSBitmapImageRep, (CGPoint) -> (Int, Int)) {
    let rep = try #require(gutter.bitmapImageRepForCachingDisplay(in: gutter.bounds))
    gutter.cacheDisplay(in: gutter.bounds, to: rep)
    let scaleX = CGFloat(rep.pixelsWide) / gutter.bounds.width
    let scaleY = CGFloat(rep.pixelsHigh) / gutter.bounds.height
    let toPixel: (CGPoint) -> (Int, Int) = { point in
        // ビットマップの y は上から数える
        let y = gutter.isFlipped ? point.y : gutter.bounds.height - point.y
        return (min(rep.pixelsWide - 1, Int(point.x * scaleX)), min(rep.pixelsHigh - 1, Int(y * scaleY)))
    }
    return (rep, toPixel)
}

@MainActor
private func renderedGutterColor(_ gutter: LineNumberGutterView, at point: CGPoint) throws -> NSColor {
    let (rep, toPixel) = try renderGutter(gutter)
    let (x, y) = toPixel(point)
    return try #require(rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
}

/// 描画はビットマップの色空間を経由するので、Theme の色との比較は成分が数 % ずれる(青で green が 0.05)。
/// 検査に使う色は既定のガター(灰色)と大きく違うので、この許容誤差でも取り違えない。同じビットマップ内の比較は
/// `isSameColor` で厳しく見る。
private func isGutterColor(_ color: NSColor, close expected: NSColor) -> Bool {
    guard let expected = expected.usingColorSpace(.sRGB) else { return false }
    return abs(color.redComponent - expected.redComponent) <= 0.08
        && abs(color.greenComponent - expected.greenComponent) <= 0.08
        && abs(color.blueComponent - expected.blueComponent) <= 0.08
}

private func isSameColor(_ a: NSColor, _ b: NSColor) -> Bool {
    abs(a.redComponent - b.redComponent) <= 0.01 && abs(a.greenComponent - b.greenComponent) <= 0.01
        && abs(a.blueComponent - b.blueComponent) <= 0.01
}

/// 行番号ガターの背景はエディタ(Theme)の背景と同じ色で、右端に境界線も引かない(Xcode と同じ見た目)。
/// NSRulerView の既定の描画はコントロール背景色 + 境界線なので、ウィンドウ上部のタイトルがガターの所で切れて見えていた。
@MainActor @Test func gutterBackgroundMatchesTheEditorThemeWithoutABorder() throws {
    let (gutter, textView) = makeGutterWithLines()
    var theme = MarkdownTheme.default
    theme.backgroundColor = NSColor(srgbRed: 0.8, green: 0.1, blue: 0.1, alpha: 1)
    textView.theme = theme
    let midY = gutter.bounds.midY
    // 番号の無い高さ(下の方)の左寄りと、境界線の位置(右端の 1pt)
    let low = min(gutter.bounds.maxY, gutter.bounds.minY + 10)
    for point in [CGPoint(x: 2, y: midY), CGPoint(x: gutter.bounds.width - 0.5, y: midY), CGPoint(x: 2, y: low)] {
        let color = try renderedGutterColor(gutter, at: point)
        #expect(isGutterColor(color, close: theme.backgroundColor), "gutter pixel at \(point) is \(color)")
    }
    // 境界線が無い: 右端の数ピクセル列は、同じビットマップの内側の背景と同じ色(色空間の差が出ないので厳しく比べる)
    let (rep, toPixel) = try renderGutter(gutter)
    for y in [midY, low] {
        let (_, py) = toPixel(CGPoint(x: 2, y: y))
        let inside = try #require(rep.colorAt(x: toPixel(CGPoint(x: 2, y: y)).0, y: py))
        for px in (rep.pixelsWide - 3)..<rep.pixelsWide {
            let edge = try #require(rep.colorAt(x: px, y: py))
            #expect(isSameColor(edge, inside), "column \(px) at y \(y) is \(edge), inside is \(inside)")
        }
    }

    // Theme を変えるとガターも追従する
    theme.backgroundColor = NSColor(srgbRed: 0.1, green: 0.1, blue: 0.8, alpha: 1)
    textView.theme = theme
    let after = try renderedGutterColor(gutter, at: CGPoint(x: 2, y: midY))
    #expect(isGutterColor(after, close: theme.backgroundColor), "gutter after a theme change is \(after)")
}

/// 作った時点の Theme(ファクトリに渡したもの)がガターに届いている(Theme を付け直さなくても)。
@MainActor @Test func gutterStartsWithTheFactoryTheme() throws {
    var theme = MarkdownTheme.default
    theme.backgroundColor = NSColor(srgbRed: 0.1, green: 0.6, blue: 0.1, alpha: 1)
    let scrollView = MarkdownTextView.scrollableMarkdownEditor(theme: theme)
    scrollView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    scrollView.layoutSubtreeIfNeeded()
    let gutter = try #require(scrollView.verticalRulerView as? LineNumberGutterView)
    let color = try renderedGutterColor(gutter, at: CGPoint(x: 2, y: gutter.bounds.midY))
    #expect(isGutterColor(color, close: theme.backgroundColor), "gutter starts as \(color)")
}

/// 番号とシェブロンは Theme の本文色から作る: 外観と食い違う Theme(ライト外観で黒背景・白文字)でも背景に埋もれない。
@MainActor @Test func gutterNumbersFollowTheThemeBodyColor() throws {
    let (gutter, textView) = makeGutterWithLines()
    var theme = MarkdownTheme.default
    theme.backgroundColor = .black
    theme.bodyColor = .white
    textView.theme = theme
    let number = try #require(gutter.numberColor.usingColorSpace(.sRGB))
    let chevron = try #require(gutter.chevronColor.usingColorSpace(.sRGB))
    #expect(number.redComponent > 0.9 && number.alphaComponent == LineNumberGutterView.numberAlpha)
    #expect(chevron.redComponent > 0.9 && chevron.alphaComponent == LineNumberGutterView.chevronAlpha)
}
#endif

// MARK: - IME の変換中(パースが止まっている間)のシェブロン

#if os(macOS)
@MainActor
private func composingTextView(_ markdown: String, caret: Int) -> MarkdownTextView {
    let textView = MarkdownTextView()
    textView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    textView.string = markdown
    textView.highlightAll()
    textView.setSelectedRange(NSRange(location: caret, length: 0))
    textView.setMarkedText(
        "か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
    return textView
}

@MainActor @Test func chevronOfHeadingBelowFollowsCompositionAbove() {
    // "## Bar" の行は変換中の "か" の分だけ下がる
    let textView = composingTextView("## Foo\nbody\n\n## Bar\nx", caret: 12)
    #expect(textView.hasMarkedText())
    #expect(textView.engine.foldMarker(inParagraphFrom: 14, to: 21)?.headingLocation == 14)
    // 変換中の行(旧 "## Bar" の位置を含む行)には出ない
    #expect(textView.engine.foldMarker(inParagraphFrom: 12, to: 14) == nil)
    #expect(textView.engine.foldMarker(inParagraphFrom: 0, to: 7)?.headingLocation == 0)
}

@MainActor @Test func chevronAppearsWhileComposingTheFirstBodyLine() {
    // 本体の無い最後の見出しの次の行で変換を始めると、見出しに本体ができる
    let textView = composingTextView("## Foo\nbody\n## Bar\n", caret: 19)
    #expect(textView.engine.foldMarker(inParagraphFrom: 12, to: 19)?.headingLocation == 12)
}

@MainActor @Test func typingOnTheHeadingLineDoesNotGiveItABody() {
    let textView = composingTextView("## Foo\nbody\n## Bar", caret: 18)
    #expect(textView.engine.foldMarker(inParagraphFrom: 12, to: 19) == nil)
}
#endif
