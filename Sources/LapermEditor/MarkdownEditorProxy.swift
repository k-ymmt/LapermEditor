#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import LapermCore

/// SwiftUI(MarkdownEditorView)から MarkdownTextView の命令的 API
/// (scrollToHeading / fold 等)を呼ぶための橋。`.editorProxy(_:)` で接続する。
/// 利用側(@State 等)が所有権を持ち、ビューは weak 参照のみ保持する。
@MainActor
public final class MarkdownEditorProxy {
    /// 通常は `.editorProxy(_:)` が接続する。テストや独自ホストは直接設定してよい。
    public weak var textView: MarkdownTextView?

    public init() {}

    public func scrollToHeading(at headingLocation: Int) {
        textView?.scrollToHeading(at: headingLocation)
    }
    /// `[[#見出し]]` の見出しの名前が指す見出し(`outline.first(named:)`)へ移る。今の見出しの一覧に無ければ何もせず false。
    /// 別の文書に替えた直後は、一覧はまだ前の文書のもの: `onOutlineChange` が届いてから呼ぶ。
    @discardableResult
    public func scrollToHeading(named name: String) -> Bool {
        guard let textView, let item = textView.outline.first(named: name) else { return false }
        textView.scrollToHeading(at: item.headingLocation)
        return true
    }
    public func fold(at headingLocation: Int) { textView?.fold(at: headingLocation) }
    public func unfold(at headingLocation: Int) { textView?.unfold(at: headingLocation) }
    public func toggleFold(at headingLocation: Int) { textView?.toggleFold(at: headingLocation) }
    public func unfoldAll() { textView?.unfoldAll() }

    /// 任意の範囲(UTF-16)を選択して見えるところまでスクロールする。折畳中なら展開する。ビュー未接続なら何もしない。
    public func select(_ range: NSRange) { textView?.select(range) }

    /// Wiki Link の解決結果だけが変わった(Note の増減)ときに色を付け直す。再パースはしない。
    public func refreshWikiLinkResolution() { textView?.refreshWikiLinkResolution() }

    /// 読み込みに失敗した画像だけを読み直す(画像が同期で後から届いた、接続が戻った)。読めている画像には触れない。
    /// 解決できなかった埋め込み `![[image.png]]` は失敗ではなく Unresolved なので、`refreshWikiLinkResolution()` で解決し直す。
    /// ビュー未接続なら何もしない。
    public func retryFailedImages() { textView?.retryFailedImages() }

    /// Find(Laperm ADR 0052): macOS はシステムの Find バー、iOS は Find ナビゲータを出す。`replace` なら置換欄も。
    /// ビュー未接続なら何もしない。
    public func showFind(replace: Bool) { textView?.showFind(replace: replace) }

    /// 画像を Embed する(Laperm ADR 0045: ホストの Command「Insert Image…」、写真ピッカー、カメラ): `attachmentStore` に保存させ、
    /// 返った相対パスの `![](…)` をキャレットに挿入する。保存先が無い・ビュー未接続なら nil。
    @discardableResult
    public func embedImages(_ sources: [ImageAttachmentSource]) -> Task<Bool, Never>? {
        textView?.embedImages(sources)
    }

    /// 選択範囲(なければカーソル位置の単語)のボールド / イタリックを切り替える。適用できたら true。
    @discardableResult
    public func toggleEmphasis(_ style: EmphasisStyle) -> Bool {
        textView?.toggleEmphasis(style) ?? false
    }

    /// テキストビューの undo マネージャ(ビュー未接続なら nil)。
    /// 実行可否の監視には `NSUndoManager` の通知(checkpoint / didUndo / didRedo / didCloseUndoGroup)を使う。
    public var undoManager: UndoManager? { textView?.undoManager }

    public var canUndo: Bool { undoManager?.canUndo ?? false }
    public var canRedo: Bool { undoManager?.canRedo ?? false }

    public func undo() { undoManager?.undo() }
    public func redo() { undoManager?.redo() }

    #if os(macOS)
    /// 本文にキーボードフォーカスを移す。ビューがまだウィンドウに載っていなければ、載ったときに移す。ビュー未接続なら何もしない。
    public func focus() { textView?.focus() }
    #endif

    #if canImport(UIKit)
    /// キーボードを閉じる(ファーストレスポンダを外す)。
    public func dismissKeyboard() {
        _ = textView?.resignFirstResponder()
    }
    #endif
}

