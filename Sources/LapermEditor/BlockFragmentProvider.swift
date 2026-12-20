#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import LapermCore

enum BlockDecoration: Equatable {
    case codeBlock
    case blockquote
    case thematicBreak
    /// テーブル(Source / 展開中はコードブロックと同じ箱で `tableBackgroundColor`。折りたたみ中の格子は `TablePreviewController`)
    case table
    /// Front Matter(Source / 展開中はコードブロックと同じ箱。折りたたみ中の表は `FrontMatterController`)
    case frontMatter
}

struct Decoration: Hashable {
    var range: NSRange
    var kind: BlockDecoration
    /// 文書末まで続く装飾(閉じていないコードフェンス、CommonMark)。レンジは計画を作った時点の文書末で終わるが、
    /// その後ろに入力された文字(再パースまでの間の、複数行の貼り付けや連続した Return も)も、改行で終わる文書の
    /// 最後の空行(TextKit 2 の追加行)もブロックの中として扱う。レンジ自体は伸ばさない: 再パースで新しい計画の
    /// レンジ(新しい文書末まで)と食い違うことで、前の末尾段落のフラグメント(TextKit 2 は変わらない段落の
    /// フラグメントを使い回す)が無効化されて、末尾の角丸と余白が新しい末尾段落へ移る。
    var isOpenEnded = false

    init(range: NSRange, kind: BlockDecoration, isOpenEnded: Bool = false) {
        self.range = range
        self.kind = kind
        self.isOpenEnded = isOpenEnded
    }

    /// 段落の検索に使う終端。文書末まで続く装飾は、レンジの終端(= 計画時の文書末)より後ろの段落も全て含める。
    var lookupEnd: Int { isOpenEnded ? Int.max : NSMaxRange(range) }

    /// この装飾が段落に掛かるか。段落の先頭がレンジの中、またはレンジと交差する(装飾レンジはインデント後から始まる
    /// ことがある)。文書末まで続く装飾は、開始位置以降の段落全て。
    func covers(paragraph: NSRange) -> Bool {
        if isOpenEnded, paragraph.location >= range.location { return true }
        return NSLocationInRange(paragraph.location, range) || NSIntersectionRange(paragraph, range).length > 0
    }
}

/// HighlightPlan のブロック情報に基づき、装飾付き NSTextLayoutFragment を供給する。
@MainActor
final class BlockFragmentProvider: NSObject, NSTextLayoutManagerDelegate {
    var theme: MarkdownTheme
    /// NSTextView が内部で delegate を持っていた場合に備えて転送先を保持。
    /// nonisolated(unsafe): この delegate は AppKit のメインスレッド上のテキストレイアウト機構から
    /// responds(to:)/forwardingTarget(for:) 経由で同期的にのみ参照されるため安全。
    nonisolated(unsafe) weak var fallbackDelegate: NSTextLayoutManagerDelegate?
    private var decorations: [Decoration] = [] {
        didSet { rebuildIndex() }
    }
    /// Live Preview で Front Matter(ADR 0016)やテーブル(ADR 0019)が表に折りたたまれているとき、ブロックの
    /// 先頭の段落(開きの `---` / ヘッダー行)に予約する表の高さ。その段落だけ装飾せず、
    /// `ReservingTextLayoutFragment` に予約高さを載せる(表はオーバーレイが描く)。
    /// 引数は段落の文書内レンジ。該当しなければ nil。`MarkdownEditorEngine` が設定する。
    var collapsedBlockReservation: ((NSRange) -> CGFloat?)?
    /// 段落 → 装飾の検索用索引。`decorations` を開始位置(同位置なら計画順)で安定ソートしたものと、
    /// その各位置までの終端の最大値(単調増加)。1 万行の文書は段落ごとにこの検索を行う
    /// (フラグメント生成と表示用段落の生成)ので、線形探索だと 段落数 × 装飾数 になり
    /// 初回レイアウトが 0.5 秒単位で遅くなる。
    private var sortedDecorations: [Decoration] = []

    /// テスト用: 計画を通さずに装飾を差し替える / 読む。
    func setDecorationsForTesting(_ decorations: [Decoration]) { self.decorations = decorations }
    var decorationsForTesting: [Decoration] { decorations }
    private var prefixMaxEnd: [Int] = []

    private func rebuildIndex() {
        sortedDecorations = decorations.enumerated()
            .sorted { ($0.element.range.location, $0.offset) < ($1.element.range.location, $1.offset) }
            .map(\.element)
        prefixMaxEnd.removeAll(keepingCapacity: true)
        var maxEnd = Int.min
        for decoration in sortedDecorations {
            maxEnd = max(maxEnd, decoration.lookupEnd)
            prefixMaxEnd.append(maxEnd)
        }
    }

    init(theme: MarkdownTheme) {
        self.theme = theme
    }

    /// didProcessEditing(.editedCharacters)からの座標追従。HighlightPlan.shifted と同じ規約で
    /// 装飾レンジを平行移動する。これを怠ると、装飾より前で長さの変わる編集(ほぼ全キーストローク)のたびに
    /// 旧装飾と新装飾がすべて不一致になり、update が全装飾を無効化してしまう
    /// (10k 行で 1 キーストローク 200ms 超)。
    ///
    /// 装飾の内側の編集(先頭より後ろから始まり、装飾の行の中で終わる)は装飾を `delta` だけ伸び縮みさせて残す。
    /// 解析は IME の確定まで待つので、落とすと変換中の段落だけ装飾なしのフラグメントで作り直され、
    /// その行が箱 / 縦バーの外に描かれる。先頭をまたぐ編集や装飾の後ろの段落へ届く編集はブロックの形が
    /// 変わり得るので落とす(次の update で再生成される)。改行で終わる装飾の直後への挿入は次の行なので
    /// 装飾は変わらない。`text` は編集後の文字列で、編集が装飾の終端に届いたときだけ読む。
    func noteEdit(editedRange: NSRange, changeInLength delta: Int, text: @autoclosure () -> NSString? = nil) {
        guard !decorations.isEmpty else { return }
        let preEditRange = NSRange(
            location: editedRange.location,
            length: max(0, editedRange.length - delta))
        decorations = decorations.compactMap { decoration in
            let end = NSMaxRange(decoration.range)
            if end < preEditRange.location { return decoration }
            if end == preEditRange.location,
               preEditRange.length > 0 || !Self.continuesLastLine(of: decoration.range, at: preEditRange.location, text: text) {
                return decoration
            }
            if decoration.range.location >= NSMaxRange(preEditRange) {
                var moved = decoration
                moved.range.location += delta
                return moved
            }
            if decoration.range.location < preEditRange.location,
               NSMaxRange(preEditRange) < end
                || Self.editEndsOnLastLine(
                    of: decoration.range, editedRange: editedRange, preEditRange: preEditRange, delta: delta, text: text) {
                var grown = decoration
                grown.range.length += delta
                return grown.range.length > 0 ? grown : nil
            }
            return nil
        }
    }

    /// 装飾の終端 `location` への挿入が、装飾の最後の行の続きか(装飾が改行以外の文字で終わる)。
    private static func continuesLastLine(of range: NSRange, at location: Int, text: () -> NSString?) -> Bool {
        guard range.length > 0, location > 0, let text = text(), location <= text.length else { return false }
        // 挿入位置の直前の文字は編集前後で同じ
        return !endsWithLineBreak(NSRange(location: 0, length: location), in: text)
    }

    /// 装飾の内側から始まり、終端以降に届く編集が、装飾の最後の行の中で終わるか。
    /// 編集レンジが装飾の終端で止まるか、終端を越えた分が改行 1 つ(装飾が改行以外の文字で終わるとき。
    /// 改行で終わる装飾の後ろの改行は次の段落)であること。IME の変換(setMarkedText)が報告する編集レンジは、
    /// 挿入位置から段落末の改行まで広がることがある(表の最後の行や、末尾の改行まで含むインデント型コードブロックの
    /// 最後の行で変換すると、終端に届くか越える)。
    private static func editEndsOnLastLine(
        of range: NSRange, editedRange: NSRange, preEditRange: NSRange, delta: Int, text: () -> NSString?
    ) -> Bool {
        let newEnd = NSMaxRange(range) + delta
        let editEnd = NSMaxRange(editedRange)
        guard newEnd > range.location, newEnd >= editedRange.location, newEnd <= editEnd else { return false }
        if newEnd == editEnd { return true }
        guard let text = text(), editEnd <= text.length,
              !endsWithLineBreak(NSRange(location: range.location, length: newEnd - range.location), in: text)
        else { return false }
        let tail = text.substring(with: NSRange(location: newEnd, length: editEnd - newEnd))
        return ["\n", "\r", "\r\n", "\u{85}", "\u{2028}", "\u{2029}"].contains(tail)
    }

    /// 新しい計画から装飾リストを作り直し、変化したレンジのレイアウトを無効化する。
    /// 表示用の段落スタイル(引用のインデント、コードブロックの余白)もここで作り直される:
    /// 編集されていない段落(引用の継続行になった行など)でも、下記の `recordEditAction` で
    /// NSTextParagraph が再生成されて delegate が呼び直される(テスト
    /// `blockquoteIndentFollowsDecorationChangesInParagraphsThatWereNotEdited`)。
    func update(
        plan: HighlightPlan,
        contentManager: NSTextContentManager,
        layoutManager: NSTextLayoutManager
    ) {
        // 閉じていないフェンス(文書直下)は文書末まで続く: スパンと同じ位置から始まる MarkdownCodeBlock で見分ける
        let openEndedStarts = Set(plan.codeBlocks.lazy.filter { $0.isFenced && !$0.isClosed && !$0.isNested }.map(\.range.location))
        let new = plan.spans.compactMap { span -> Decoration? in
            switch span.kind {
            case .codeBlock:
                Decoration(range: span.range, kind: .codeBlock, isOpenEnded: openEndedStarts.contains(span.range.location))
            case .blockquote: Decoration(range: span.range, kind: .blockquote)
            case .thematicBreak: Decoration(range: span.range, kind: .thematicBreak)
            case .table: Decoration(range: span.range, kind: .table)
            case .frontMatter: Decoration(range: span.range, kind: .frontMatter)
            default: nil
            }
        }
        guard new != decorations else { return }
        // 消えた装飾・増えた装飾のレンジだけ無効化してフラグメントを再生成させる
        // (位置・種類が同じ装飾のフラグメントはそのまま使える)
        let oldSet = Set(decorations)
        let newSet = Set(new)
        let dirtyRanges = decorations.filter { !newSet.contains($0) }.map(\.range)
            + new.filter { !oldSet.contains($0) }.map(\.range)
        decorations = new
        let textRanges = dirtyRanges.compactMap { contentManager.textRange(for: $0) }
        // NSTextContentStorage は、実際に文字/属性が変化していないレンジについては
        // 既存の NSTextParagraph(と、それに紐づく NSTextLayoutFragment)を使い回してしまい、
        // invalidateLayout(for:) だけではデリゲートへの再問い合わせが起きない。
        // recordEditAction(in:newTextRange:) で「このレンジは編集された」と明示的に記録することで
        // 要素の再生成を強制し、その上で invalidateLayout してフラグメントを再取得させる。
        contentManager.performEditingTransaction {
            for textRange in textRanges {
                contentManager.recordEditAction(in: textRange, newTextRange: textRange)
            }
        }
        for textRange in textRanges {
            layoutManager.invalidateLayout(for: textRange)
        }
    }

    /// 画像プレビューの予約(spacing マーカー)が付いた段落かどうか。
    private func hasImageSpacing(_ textElement: NSTextElement) -> Bool {
        guard let paragraph = textElement as? NSTextParagraph else { return false }
        let attributed = paragraph.attributedString
        guard attributed.length > 0 else { return false }
        return attributed.attribute(
            ImagePreviewController.spacingAttribute, at: 0, effectiveRange: nil) != nil
    }

    /// 画像プレビューの予約が付いた段落について、`ReservingTextLayoutFragment` に
    /// 設定すべき追加の高さ(= その段落の paragraphSpacing)を返す。
    /// マーカーが無い場合(通常の段落・コードブロック・テーブルなど)は nil を返し、
    /// フラグメントは通常の `NSTextLayoutFragment` と同じ高さ計算のままになる。
    private func reservedBottomHeight(for textElement: NSTextElement) -> CGFloat? {
        guard hasImageSpacing(textElement),
              let paragraph = textElement as? NSTextParagraph,
              paragraph.attributedString.length > 0,
              let style = paragraph.attributedString.attribute(
                .paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        else { return nil }
        return style.paragraphSpacing
    }

    /// `range` の最後の文字が改行か(改行で終わる文書の最後の段落: この後ろに TextKit 2 の追加行が付く)。
    private static func endsWithLineBreak(_ range: NSRange, in text: NSString) -> Bool {
        guard range.length > 0, NSMaxRange(range) <= text.length else { return false }
        // LF / CR / NEL / LINE SEPARATOR / PARAGRAPH SEPARATOR(NSString の行末と同じ)
        return [0x000A, 0x000D, 0x0085, 0x2028, 0x2029].contains(text.character(at: NSMaxRange(range) - 1))
    }

    /// 段落(textElement)の文書内レンジ。
    private func paragraphRange(
        of textElement: NSTextElement, in contentManager: NSTextContentManager
    ) -> NSRange? {
        guard let elementRange = textElement.elementRange else { return nil }
        let start = contentManager.offset(from: contentManager.documentRange.location, to: elementRange.location)
        let end = contentManager.offset(from: contentManager.documentRange.location, to: elementRange.endLocation)
        return NSRange(location: start, length: max(0, end - start))
    }

    /// 段落レンジに適用する装飾。段落レンジと装飾レンジの交差で判定する。
    /// 段落の先頭オフセットだけで判定すると、インデントされたコードブロック(`\tcode`)や
    /// リスト項目内の引用(`- > quote`)のように装飾レンジがインデント後から始まる場合に
    /// 先頭行だけ装飾されない。複数の装飾が重なる段落(引用内のコードブロックなど)では
    /// 開始位置が最も早いもの(同位置なら計画順 = 外側のブロック)を返す。
    ///
    /// 候補は索引で絞る: 一致する装飾は終端が段落の先頭より後(prefixMaxEnd が単調増加
    /// なので二分探索できる下限)かつ開始位置が段落の終端より前(上限)にしかない。
    func decoration(forParagraph paragraph: NSRange) -> Decoration? {
        guard !sortedDecorations.isEmpty else { return nil }
        // 下限: prefixMaxEnd[i] > paragraph.location となる最初の i
        var low = 0
        var high = prefixMaxEnd.count
        while low < high {
            let mid = (low + high) / 2
            if prefixMaxEnd[mid] > paragraph.location { high = mid } else { low = mid + 1 }
        }
        let start = low
        // 上限: 開始位置が limit 以上になる最初の i(空段落は先頭を含む装飾だけが対象)
        let limit = paragraph.length > 0 ? NSMaxRange(paragraph) : paragraph.location + 1
        high = sortedDecorations.count
        while low < high {
            let mid = (low + high) / 2
            if sortedDecorations[mid].range.location >= limit { high = mid } else { low = mid + 1 }
        }
        guard start < low else { return nil }
        return sortedDecorations[start..<low].first { $0.covers(paragraph: paragraph) }
    }

    /// コードブロック内での段落の位置(先頭段落か / 末尾段落か)。
    /// コードブロックでない段落は nil。装飾レンジはインデント後から始まり、
    /// 末尾の改行を含まないことがあるので、段落が装飾の始点 / 終点を含むかで判定する。
    /// 文書末まで続く装飾(閉じていないフェンス)の末尾段落は文書の最後の段落(`documentLength` に届く段落)。
    /// その段落が改行で終わるときは、その後ろの追加行(次に入力する行のキャレット位置)もブロックの中
    /// (`includesTrailingExtraLine`)。
    struct CodeBlockEdges: Equatable {
        var isFirst: Bool
        var isLast: Bool
        var includesTrailingExtraLine = false
    }

    static func edges(of paragraph: NSRange, in decoration: Decoration, documentLength: Int) -> CodeBlockEdges {
        let isLast = decoration.isOpenEnded
            ? NSMaxRange(paragraph) >= documentLength : NSMaxRange(paragraph) >= NSMaxRange(decoration.range)
        return CodeBlockEdges(
            isFirst: paragraph.location <= decoration.range.location,
            isLast: isLast,
            includesTrailingExtraLine: decoration.isOpenEnded && isLast)
    }

    /// 段落の本文を行頭から下げる幅(表示用の段落スタイルの headIndent)。引用の段落は
    /// `MarkdownTheme.blockquoteIndent`、それ以外は 0。画像プレビューの幅もこのぶん狭くなる。
    func paragraphIndent(forParagraph paragraph: NSRange) -> CGFloat {
        guard decoration(forParagraph: paragraph)?.kind == .blockquote else { return 0 }
        return max(0, theme.blockquoteIndent)
    }

    /// 装飾ブロックの段落に、表示用の段落スタイルを付けた段落を返す
    /// (NSTextContentStorageDelegate.textContentStorage(_:textParagraphWith:) 用)。
    /// - コードブロック・Front Matter・テーブルの先頭 / 末尾段落: 上下余白(paragraphSpacingBefore / paragraphSpacing)。
    /// - 引用の段落: 本文を `blockquoteIndent` ぶん下げる(headIndent / firstLineHeadIndent)。
    ///   縦バーはこの余白の中に描く(`BlockquoteFragment`)。折り返した行も同じだけ下がる。
    /// それ以外の段落は nil(既定の段落をそのまま使う)。textStorage の属性は変更しない。
    func textParagraph(with range: NSRange, in contentStorage: NSTextContentStorage) -> NSTextParagraph? {
        guard range.length > 0,
              let decoration = decoration(forParagraph: range),
              let storage = contentStorage.textStorage,
              NSMaxRange(range) <= storage.length
        else { return nil }
        let apply: (NSMutableParagraphStyle) -> Void
        switch decoration.kind {
        case .codeBlock, .frontMatter, .table:
            let edges = Self.edges(of: range, in: decoration, documentLength: storage.length)
            // 末尾段落の下余白は paragraphSpacing で確保する。ただし改行で終わる文書の最後の段落で、その後ろの
            // 追加行(キャレット行)までブロックに入るときは、余白が本文と追加行の間に入ってしまうので付けず、
            // 追加行の下の予約(`CodeBlockFragment.reservedBottomHeight`)で確保する。
            let followedByExtraLine = edges.includesTrailingExtraLine
                && Self.endsWithLineBreak(range, in: storage.mutableString)
            let spacingAfter = edges.isLast && !followedByExtraLine
            guard edges.isFirst || spacingAfter else { return nil }
            let padding = theme.codeBlockVerticalPadding
            apply = { style in
                if edges.isFirst { style.paragraphSpacingBefore = padding }
                if spacingAfter { style.paragraphSpacing = padding }
            }
        case .blockquote:
            let indent = paragraphIndent(forParagraph: range)
            guard indent > 0 else { return nil }
            apply = { style in
                style.firstLineHeadIndent = indent
                style.headIndent = indent
            }
        case .thematicBreak:
            return nil
        }
        let text = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: range))
        let existing = text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        let style = (existing?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        apply(style)
        text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
        return NSTextParagraph(attributedString: text)
    }

    func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager,
        textLayoutFragmentFor location: NSTextLocation,
        in textElement: NSTextElement
    ) -> NSTextLayoutFragment {
        // 画像段落(spacing マーカー付き)は装飾の有無によらず、末尾でも予約領域を
        // 確保できるよう `reservedBottomHeight` を設定する(下記いずれの分岐でも共通)。
        let reservation = reservedBottomHeight(for: textElement)
        guard let contentManager = textLayoutManager.textContentManager,
              let paragraph = paragraphRange(of: textElement, in: contentManager) else {
            let fragment = ReservingTextLayoutFragment(textElement: textElement, range: textElement.elementRange)
            fragment.reservedBottomHeight = reservation
            return fragment
        }
        // 折りたたまれた Front Matter の開きの段落 / テーブルのヘッダー行: 装飾なし、表の高さを予約(表はオーバーレイが描く)
        if let tableHeight = collapsedBlockReservation?(paragraph) {
            let fragment = ReservingTextLayoutFragment(textElement: textElement, range: textElement.elementRange)
            fragment.reservedBottomHeight = tableHeight
            return fragment
        }
        guard let decoration = decoration(forParagraph: paragraph) else {
            let fragment = ReservingTextLayoutFragment(textElement: textElement, range: textElement.elementRange)
            fragment.reservedBottomHeight = reservation
            return fragment
        }
        let isBlockStart = paragraph.location <= decoration.range.location
        switch decoration.kind {
        case .codeBlock, .frontMatter, .table:
            // テーブルも文字の後ろだけでなくコンテナ全幅の 1 つの箱にする(コードブロックと同じ見た目、Laperm issue #3)
            let fragment = CodeBlockFragment(textElement: textElement, range: textElement.elementRange)
            fragment.fillColor = switch decoration.kind {
            case .frontMatter: theme.frontMatterBackgroundColor
            case .table: theme.tableBackgroundColor
            default: theme.codeBlockBackgroundColor
            }
            fragment.lineSpacing = theme.lineSpacing
            fragment.isBlockStart = isBlockStart
            let documentLength = contentManager.offset(
                from: contentManager.documentRange.location, to: contentManager.documentRange.endLocation)
            let edges = Self.edges(of: paragraph, in: decoration, documentLength: documentLength)
            fragment.roundsTop = edges.isFirst
            fragment.roundsBottom = edges.isLast
            // 閉じていないフェンスの末尾段落: 改行の後の追加行(キャレット行)もブロックの中に入れて塗る
            fragment.includesTrailingExtraLine = edges.includesTrailingExtraLine
            // 末尾段落の下余白は paragraphSpacing で確保するが、文書末尾では
            // layoutFragmentFrame に算入されない(基底クラスのコメント参照)ので予約で補う。
            // 追加行までブロックに入るときは paragraphSpacing を付けていないので、予約が余白そのもの。
            fragment.reservedBottomHeight = reservation
                ?? (edges.isLast ? theme.codeBlockVerticalPadding : nil)
            return fragment
        case .blockquote:
            let fragment = BlockquoteFragment(textElement: textElement, range: textElement.elementRange)
            fragment.barColor = theme.blockquoteBarColor
            fragment.indent = theme.blockquoteIndent
            fragment.lineSpacing = theme.lineSpacing
            fragment.isBlockStart = isBlockStart
            fragment.reservedBottomHeight = reservation
            return fragment
        case .thematicBreak:
            let fragment = ThematicBreakFragment(textElement: textElement, range: textElement.elementRange)
            fragment.lineColor = theme.thematicBreakLineColor
            fragment.reservedBottomHeight = reservation
            return fragment
        }
    }

    // 未実装のデリゲートメソッドは既存デリゲートへ転送する。
    // これらの NSObject メソッドはオーバーライド元が nonisolated 扱いとなるため
    // MainActor 隔離プロパティへのアクセスは警告になるが、AppKit ランタイムからは
    // 常にメインスレッドで同期的に呼ばれるため実害はない(このクラスは @MainActor)。
    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (fallbackDelegate?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if super.responds(to: aSelector) { return nil }
        return fallbackDelegate
    }
}

