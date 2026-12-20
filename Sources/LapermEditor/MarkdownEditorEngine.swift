#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import LapermCore

/// エンジンがビュー(MarkdownTextView)から取り出す情報と、ビューへ返す再同期の要求。
/// AppKit / UIKit のテキストビューが共通で満たす最小のインターフェース。
@MainActor
protocol MarkdownEditorHost: AnyObject {
    var editorContentStorage: NSTextContentStorage? { get }
    var editorLayoutManager: NSTextLayoutManager? { get }
    /// 文書全体の文字列(NSTextView.string / UITextView.text)
    var editorText: String { get }
    /// IME 変換中(marked text 表示中)なら true
    var editorHasMarkedText: Bool { get }
    /// テキストコンテナ座標 → ビュー座標の平行移動量
    var editorTextContainerOrigin: CGPoint { get }
    /// 行の左右パディング(NSTextContainer.lineFragmentPadding)
    var editorLineFragmentPadding: CGFloat { get }
    /// 画像プレビューが使える幅(テキストコンテナの実効幅)
    var imageContainerWidth: CGFloat { get }
    /// ハイライト適用後の再同期(カーソル・ホバー等のオーバーレイ更新)を求める
    func editorDidResync()
    /// 文字が編集された直後(didProcessEditing)に呼ばれる。編集でレンジがずれる状態の破棄に使う
    func editorTextDidChange()
    /// 折畳・装飾の変化でビューポート再レイアウトとガター再描画を求める
    func editorNeedsViewportRelayout()
    /// 現在の選択範囲(キャレットは length 0)。複数選択は AppKit のみ
    var editorSelectedRanges: [NSRange] { get }
    /// 選択範囲を差し替える(折畳で隠れた領域からキャレットを退避させるために使う)
    func editorSelect(_ range: NSRange)
    /// 次に打つ文字の属性(NSTextView / UITextView の typingAttributes)
    var editorTypingAttributes: [NSAttributedString.Key: Any] { get set }
}

/// AppKit / UIKit の MarkdownTextView が共有する編集ロジック。
/// ハイライト・ブロック装飾・折畳・画像プレビューの各コントローラを束ね、
/// TextKit2 スタック(NSTextContentStorage / NSTextLayoutManager)に対して動作する。
/// ビュー固有の処理(描画・入力・座標系)は MarkdownEditorHost 経由で委譲する。
@MainActor
final class MarkdownEditorEngine: NSObject {
    let highlighter: Highlighter
    let imagePreviewController = ImagePreviewController()
    let foldingController = FoldingController()
    let fragmentProvider: BlockFragmentProvider
    let livePreview = LivePreviewConcealer()
    /// Live Preview で Front Matter を Property の表に折りたたむ(ADR 0016)。
    let frontMatter: FrontMatterController
    /// Live Preview でテーブルを格子の表に折りたたむ(ADR 0019)。
    let tables: TablePreviewController
    /// Live Preview でコードブロックを箱に折りたたむ(ADR 0020)。
    let codeBlocks: CodeBlockPreviewController
    /// Live Preview で裸の URL だけの段落を Link Preview のカードに折りたたむ(ADR 0046)。
    let linkPreviews: LinkPreviewController
    /// Link Preview の取得の状態(Provider への問い合わせとカードの画像)。
    let linkPreviewStore = LinkPreviewStore()
    /// NSTextContentStorage の delegate(折畳の列挙除外とコードブロック段落の表示用スタイル)。
    /// delegate は weak 参照なのでここで保持する。
    private var contentStorageDelegate: EditorContentStorageDelegate?
    weak var host: (any MarkdownEditorHost)?

    private var highlightScheduled = false
    private var lineIndex: LineIndex?

    /// 文書の文字列。テキストストレージの `mutableString` をそのまま使い、`String` へのブリッジ(`NSTextView.string` /
    /// `UITextView.text`、`NSTextStorage.string`)が毎回行う全文のコピーを避ける(大きな文書では打鍵・キャレット移動の
    /// たびに数 MB をコピーしていた)。ストレージの今の中身を指す生きた参照なので、その場で読むだけにして保持しないこと。
    private var documentString: NSString {
        if let storage = host?.editorContentStorage?.textStorage { return storage.mutableString }
        return (host?.editorText ?? "") as NSString
    }

    /// 文書の長さ(UTF-16)。
    private var documentLength: Int { documentString.length }

    /// アウトラインが実際に変化したときだけ呼ばれる(Equatable 比較)
    var onOutlineChange: (([OutlineItem]) -> Void)?
    /// 折りたたまれている見出しの集合が変わったときに、その見出し位置(昇順)で呼ばれる
    var onFoldingChange: (([Int]) -> Void)?
    /// パースの結果を実際に採用したときに、その計画とその時点の本文で呼ばれる(ホストが Link Index などを更新するため)。
    /// テーマ変更や保留の無い flush では呼ばれない。
    var onHighlightPlanChange: ((HighlightPlan, String) -> Void)?
    /// IME 変換中に来た Wiki Link の色の付け直し要求。変換が終わって次の flush が走ったときに消化する。
    private var pendingWikiLinkRefresh = false

    /// 折りたたまれている見出しの位置(昇順)
    var foldedHeadingLocations: [Int] { foldingController.foldedHeadingLocations }

    var theme: MarkdownTheme {
        get { highlighter.theme }
        set {
            highlighter.theme = newValue
            fragmentProvider.theme = newValue
            imagePreviewController.baseParagraphStyle = newValue.baseParagraphStyle
            frontMatter.themeDidChange(newValue)
            tables.themeDidChange(newValue)
            codeBlocks.themeDidChange(newValue)
            linkPreviews.themeDidChange(newValue)
        }
    }

    init(theme: MarkdownTheme) {
        highlighter = Highlighter(theme: theme)
        fragmentProvider = BlockFragmentProvider(theme: theme)
        frontMatter = FrontMatterController(theme: theme)
        tables = TablePreviewController(theme: theme)
        codeBlocks = CodeBlockPreviewController(theme: theme)
        linkPreviews = LinkPreviewController(theme: theme)
        super.init()
        fragmentProvider.collapsedBlockReservation = { [weak self] paragraph in
            guard let self else { return nil }
            return self.frontMatter.reservedHeight(forParagraph: paragraph)
                ?? self.tables.reservedHeight(forParagraph: paragraph)
                ?? self.codeBlocks.reservedHeight(forParagraph: paragraph)
                ?? self.linkPreviews.reservedHeight(forParagraph: paragraph)
        }
        // IME 変換中は表示を切り替えない(段落の作り直しが変換セッションを乱す)。確定後の flush で移す。
        frontMatter.canPresent = { [weak self] in self?.host?.editorHasMarkedText != true }
        tables.canPresent = { [weak self] in self?.host?.editorHasMarkedText != true }
        codeBlocks.canPresent = { [weak self] in self?.host?.editorHasMarkedText != true }
        linkPreviews.canPresent = { [weak self] in self?.host?.editorHasMarkedText != true }
        linkPreviews.exemptsExpandedBlocks = false
        imagePreviewController.baseParagraphStyle = theme.baseParagraphStyle
        linkPreviewStore.imageLoader = imagePreviewController.loader
        linkPreviewStore.onChange = { [weak self] destinations in self?.linkPreviewsDidLoad(destinations: destinations) }

        foldingController.onOutlineChanged = { [weak self] in
            guard let self else { return }
            self.onOutlineChange?(self.foldingController.outline)
        }
        foldingController.onFoldingChanged = { [weak self] locations in
            self?.onFoldingChange?(locations)
        }

        // バックグラウンドパース完了経路も IME 変換中の属性適用を避けるため、
        // highlightNow() と同じガードをここでも効かせる。
        highlighter.shouldDeferApply = { [weak self] in self?.host?.editorHasMarkedText ?? false }
        highlighter.applyDeferred = { [weak self] in self?.scheduleHighlight() }
        // バックグラウンドパースの applyFlush は非同期に完了するため、highlightNow が
        // その場で行う再同期(装飾・アウトライン・画像プレビュー)には間に合わない。
        // 巨大文書で「次の編集までアウトラインが更新されない」問題を防ぐため、
        // 完了通知を受けてここで同じ再同期を行う。
        highlighter.onBackgroundFlushApplied = { [weak self] in
            guard let self else { return }
            self.resyncAfterHighlight()
            self.notifyHighlightPlanChange()
            if self.pendingWikiLinkRefresh { self.refreshWikiLinkResolution() }
        }

        imagePreviewController.onStateChange = { [weak self] in
            guard let self else { return }
            if self.host?.editorHasMarkedText == true {
                // IME 変換中は spacing 変更を遅延(highlightNow と同じガードに乗せる)
                self.scheduleHighlight()
            } else {
                self.updateImagePreviews()
            }
        }
    }

    /// TextKit2 スタックへデリゲートを接続する。ビューの初期化時に一度だけ呼ぶ。
    func attach(contentStorage: NSTextContentStorage, layoutManager: NSTextLayoutManager) {
        // NSTextContentStorage は NSTextStorageObserving 経由で storage を監視するため
        // delegate スロットは空いている
        contentStorage.textStorage?.delegate = self
        // NSTextContentStorage の delegate は未使用なのでエディタ側で使う:
        // shouldEnumerate で折畳中の本体段落を列挙から除外し、textParagraphWith で
        // コードブロック先頭 / 末尾段落に上下余白の段落スタイルを付ける(いずれもストレージ無変更)。
        let delegate = EditorContentStorageDelegate(
            foldingController: foldingController, fragmentProvider: fragmentProvider, livePreview: livePreview,
            frontMatter: frontMatter, tables: tables, codeBlocks: codeBlocks, linkPreviews: linkPreviews)
        contentStorageDelegate = delegate
        contentStorage.delegate = delegate
        fragmentProvider.fallbackDelegate = layoutManager.delegate
        layoutManager.delegate = fragmentProvider
    }

    // MARK: - ハイライト

    /// 全文を再ハイライトする。テキストをプログラムで差し替えた後に呼ぶ。
    /// 巨大文書ではパースがバックグラウンドへ回り、完了時に onBackgroundFlushApplied で再同期される。
    func highlightAll() {
        guard let contentStorage = host?.editorContentStorage,
              let layoutManager = host?.editorLayoutManager else { return }
        // バックグラウンドへ回った場合、currentPlan は「パース待ちの空」であって「見出しの無い文書」ではない。
        // ここで再同期すると折りたたみが全部消え、画像のロード状態も捨てられるので、完了通知まで待つ。
        guard highlighter.rehighlightAll(contentStorage: contentStorage, layoutManager: layoutManager) != .deferredToBackground else { return }
        resyncAfterHighlight()
        notifyHighlightPlanChange()
    }

    /// テーマ変更を反映する。再パースせず、現在の計画に新しい属性を適用し直す。
    func applyThemeChange() {
        guard let contentStorage = host?.editorContentStorage,
              let layoutManager = host?.editorLayoutManager else { return }
        highlighter.reapplyTheme(contentStorage: contentStorage, layoutManager: layoutManager)
        resyncAfterHighlight()
    }

    /// 保留中の編集を即時処理する(通常は didProcessEditing からの遅延実行で呼ばれる)。
    /// 戻り値は、終わったときの計画(`highlighter.currentPlan`)が今の本文を表しているか(同期で適用した、または保留が無く
    /// バックグラウンドのパースも走っていない)。IME の変換中とバックグラウンドへ回したときは false(計画は編集分をずらしただけ)。
    @discardableResult
    func highlightNow() -> Bool {
        highlightScheduled = false
        // 日本語変換中(IME マークテキスト表示中)はフラッシュを見送る。
        // 変換中の下線付きテキストはまだ確定しておらず、ここで textStorage に
        // 属性を適用すると変換セッションが乱れる恐れがあるため。
        // ここで再スケジュールしてはいけない: DispatchQueue.main.async の即時再登録は
        // 変換中ずっと highlightNow を回し続けるビジーループになる(メインキュー 100%)。
        // 確定・取消は文字編集(didProcessEditing)か unmarkText を必ず伴い、
        // そこで scheduleHighlight が呼ばれるので保留分は取りこぼさない。
        guard host?.editorHasMarkedText != true else { return false }
        guard let contentStorage = host?.editorContentStorage,
              let layoutManager = host?.editorLayoutManager else { return false }
        let outcome = highlighter.flushPendingHighlight(
            contentStorage: contentStorage, layoutManager: layoutManager)
        // バックグラウンドパースへ回した場合、currentPlan はまだ編集分をシフトしただけの
        // 旧計画なので、ここで再同期しても装飾・アウトラインは古いまま(見出しが一瞬欠ける等)
        // で、パース完了時の onBackgroundFlushApplied で改めて同期される。二重の作業を省く。
        guard outcome != .deferredToBackground else { return false }
        resyncAfterHighlight()
        if outcome == .applied { notifyHighlightPlanChange() }
        // 変換中に見送った色の付け直しがあれば、ここ(確定・取消の後の flush)で消化する。
        if pendingWikiLinkRefresh { refreshWikiLinkResolution() }
        return outcome == .applied || highlighter.activeBackgroundParse == nil
    }

    func scheduleHighlight() {
        guard !highlightScheduled else { return }
        highlightScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.highlightNow()
        }
    }

    private func resyncAfterHighlight() {
        updateBlockDecorations()
        updateLivePreview()
        updateFrontMatter()
        updateTables()
        updateCodeBlocks()
        updateLinkPreviews()
        syncFolding()
        updateImagePreviews()
        refreshTypingAttributes()
        host?.editorDidResync()
    }

    // MARK: - 編集支援(コードブロックの判定)

    /// `location` がコードブロック(フェンスの中・インデントのコード)の中か。今の計画で判定する。
    /// `EditingAssistant` は行単位の走査なので、コードの `- ` や `[ ]` もリスト・チェックボックスに見える。
    func isInCodeBlock(_ location: Int) -> Bool {
        highlighter.currentPlan.codeBlocks.contains { block in
            location > block.range.location && location <= NSMaxRange(block.range)
        }
    }

    /// Enter: コードブロックの中なら行頭の字下げを引き継ぎ、外ならリスト・引用を継続する。
    func newlineCommand(text: NSString, selection: NSRange) -> EditCommand? {
        isInCodeBlock(selection.location)
            ? EditingAssistant.newlineKeepingIndent(text: text, selection: selection)
            : EditingAssistant.newline(text: text, selection: selection)
    }

    /// Tab / Shift+Tab: リスト項目のネスト。コードブロックの中では nil(タブをそのまま入れる)。
    func indentCommand(text: NSString, selection: NSRange, outdent: Bool) -> EditCommand? {
        guard !isInCodeBlock(selection.location) else { return nil }
        return outdent
            ? EditingAssistant.outdent(text: text, selection: selection)
            : EditingAssistant.indent(text: text, selection: selection)
    }

    /// Backspace: リストのマーカー・引用の記号を消す。コードブロックの中では nil。
    func deleteMarkerCommand(text: NSString, selection: NSRange) -> EditCommand? {
        guard !isInCodeBlock(selection.location) else { return nil }
        return EditingAssistant.deleteMarker(text: text, selection: selection)
    }

    /// クリック / タップ: チェックボックスのトグル。コードブロックの中の `[ ]` はトグルしない。
    func toggleCheckboxCommand(text: NSString, at offset: Int) -> EditCommand? {
        guard !isInCodeBlock(offset) else { return nil }
        return EditingAssistant.toggleCheckbox(text: text, at: offset)
    }

    /// 入力属性を、キャレットに打つ文字が次のハイライトで受け取る装飾にそろえる(`Highlighter.typingAttributes`)。
    /// ビューの選択変更フック(テキストビュー自身が直前の文字から入力属性を取り直した後)とハイライトの適用後に呼ぶ。
    /// IME の変換中は触らない(未確定の文字の属性はセッションが持つ。確定後の flush で改めてそろえる)。
    func refreshTypingAttributes() {
        guard let host, !host.editorHasMarkedText, let selection = host.editorSelectedRanges.first else { return }
        host.editorTypingAttributes = highlighter.typingAttributes(
            at: selection.location, in: documentString, updating: host.editorTypingAttributes)
    }

    private func notifyHighlightPlanChange() {
        guard let onHighlightPlanChange, let host else { return }
        onHighlightPlanChange(highlighter.currentPlan, host.editorText)
    }

    /// Wiki Link の解決結果だけが変わった(Note の増減)ときに色を付け直す。再パースはしない。折りたたんだ表のセルは
    /// 解決結果を材料に持つので、表も作り直す。
    /// IME 変換中と、編集がまだパースされていない間(計画のスパンが編集で捨てられていて、レンジを本文に戻すと見出しの
    /// フォントなどが一時的に消える)は属性を触らず、次の flush(同期 / 背景完了)で消化する。
    func refreshWikiLinkResolution() {
        guard let contentStorage = host?.editorContentStorage,
              let layoutManager = host?.editorLayoutManager else { return }
        guard host?.editorHasMarkedText != true, !highlighter.hasPendingEdits else {
            pendingWikiLinkRefresh = true
            return
        }
        pendingWikiLinkRefresh = false
        highlighter.reapplyWikiLinkResolution(contentStorage: contentStorage, layoutManager: layoutManager)
        updateTables()
        // 埋め込み `![[image.png]]` の画像は解決結果(Attachment の URL)で決まる(ADR 0054): 増減に合わせて読み直す
        updateImagePreviews()
    }

    // MARK: - Live Preview

    /// Live Preview(フォーカスの無い行の Syntax Marker を隠す)の有効 / 無効。既定は Source(無効)。
    var isLivePreviewEnabled: Bool {
        get { livePreview.isEnabled }
        set {
            let length = host?.editorContentStorage?.textStorage?.length ?? 0
            guard livePreview.setEnabled(newValue, documentLength: length) else { return }
            // どの段落がマーカーを持つかに関わらず全段落の表示用段落を作り直す(テーマ変更と同程度の作業)。
            // 保留経路に載せるので、IME 変換中なら確定後の flush まで待つ。
            refreshLivePreviewFocus()
            applyLivePreviewChanges()
            refreshFrontMatterInputs()
            frontMatter.setEnabled(newValue)
            applyFrontMatterChanges()
            refreshTableInputs()
            tables.setEnabled(newValue)
            applyTableChanges()
            refreshCodeBlockInputs()
            codeBlocks.setEnabled(newValue)
            applyCodeBlockChanges()
            refreshLinkPreviewInputs()
            linkPreviews.setEnabled(newValue)
            applyLinkPreviewChanges()
        }
    }

    // MARK: - Front Matter(ADR 0016)

    /// パース確定後に Front Matter を最新プランへ同期し、折りたたみ / 表の高さが変われば作り直す。
    private func updateFrontMatter() {
        guard let host else { return }
        refreshFrontMatterInputs()
        frontMatter.update(frontMatter: highlighter.currentPlan.frontMatter, text: documentString)
        applyFrontMatterChanges()
    }

    /// 選択範囲とコンテナ幅を最新にする(折りたたみの判定と表の幅に使う)。
    private func refreshFrontMatterInputs() {
        guard let host else { return }
        frontMatter.selectionDidChange(host.editorSelectedRanges)
        frontMatter.containerWidthDidChange(frontMatterTableWidth(host))
    }

    /// 表の幅 = テキストコンテナの全幅(コードブロックの箱と同じ。`imageContainerWidth` は行のパディングを除いた幅)。
    private func frontMatterTableWidth(_ host: any MarkdownEditorHost) -> CGFloat {
        host.imageContainerWidth + host.editorLineFragmentPadding * 2
    }

    /// 溜まった作り直し範囲を要素の再生成(列挙の除外と表示用段落は `recordEditAction` で再問い合わせさせる)と
    /// レイアウト無効化に載せる。IME 変換中は見送り、確定後の flush(updateFrontMatter)で適用する。
    private func applyFrontMatterChanges() {
        // 変換中で移せなかった表示があれば、確定後の flush(updateFrontMatter → present)で改めて移す
        if frontMatter.hasPendingPresentation, host?.editorHasMarkedText == true { scheduleHighlight() }
        if frontMatter.takeNeedsRedraw() { requestViewportRelayout() }
        guard frontMatter.hasPendingDirtyRanges else { return }
        if host?.editorHasMarkedText == true {
            scheduleHighlight()
            return
        }
        let length = host?.editorContentStorage?.textStorage?.length ?? 0
        // 旧表示の範囲は編集で追従させているが、文書より長くは取らない(textRange(for:) の範囲外を避ける)
        let dirtyRanges = frontMatter.takePendingDirtyRanges().compactMap { range -> NSRange? in
            let clipped = NSIntersectionRange(range, NSRange(location: 0, length: length))
            return clipped.length > 0 ? clipped : nil
        }
        regenerateElements(in: dirtyRanges)
        // 開きの `---` の段落は表示用段落そのもの(文字を隠す / 予約高さ)が変わる。`recordEditAction` は
        // 既存の NSTextParagraph を使い回すので、Live Preview と同じ「属性が編集された」通知で作り直させる。
        if let storage = host?.editorContentStorage?.textStorage, storage.length > 0,
           dirtyRanges.contains(where: { $0.location == 0 }) {
            regenerateParagraphs(in: [NSRange(location: 0, length: 1)])
        }
    }

    /// 直近のビューポートレイアウトで表を置いた矩形(ビュー座標)。クリック判定に使う。
    private(set) var frontMatterTableFrame: CGRect?

    /// このフラグメント(1 テキスト段落)が折りたたまれた Front Matter の開きの段落なら、表の配置を返す。
    /// ビューポートレイアウトパスから呼ぶ。
    func frontMatterTableEntry(for fragment: NSTextLayoutFragment) -> FrontMatterTableEntry? {
        guard frontMatter.isCollapsed, let layout = frontMatter.layout,
              let host, let contentManager = host.editorLayoutManager?.textContentManager,
              let elementRange = fragment.textElement?.elementRange,
              contentManager.offset(from: contentManager.documentRange.location, to: elementRange.location) == 0
        else { return nil }
        let origin = host.editorTextContainerOrigin
        let frame = fragment.layoutFragmentFrame
        // 極小フォントの行はほぼ高さ 0 だが、行の下端から予約領域が始まる(画像プレビューと同じ)。
        // 横はコードブロックの箱と同じくテキストコンテナの全幅(コンテナ左端 = ビュー座標の origin.x)。
        let textLinesBottom = Self.reservationTop(of: fragment)
        let tableFrame = CGRect(
            x: origin.x,
            y: frame.minY + textLinesBottom + origin.y,
            width: layout.size.width, height: layout.size.height)
        frontMatterTableFrame = tableFrame
        return FrontMatterTableEntry(layout: layout, appearance: frontMatter.appearance, frame: tableFrame)
    }

    /// point(ビュー座標)が折りたたまれた Front Matter の表の上なら、その Property の行末にキャレットを置く
    /// レンジを返す(呼び出し側が選択して、ブロックが展開される)。表の外なら nil。
    func frontMatterCaretRange(atPoint point: CGPoint) -> NSRange? {
        guard frontMatter.isCollapsed, let tableFrame = frontMatterTableFrame,
              tableFrame.insetBy(dx: -2, dy: -2).contains(point),
              let host,
              let lineRange = frontMatter.lineRange(
                atTablePoint: CGPoint(x: point.x - tableFrame.minX, y: point.y - tableFrame.minY))
        else { return nil }
        let text = documentString
        guard lineRange.location < text.length else { return nil }
        return NSRange(location: TextMotions.lineEnd(text: text, at: lineRange.location), length: 0)
    }

    // MARK: - テーブル(ADR 0019)

    /// パース確定後にテーブルを最新プラン(とハイライト適用済みのストレージ)へ同期し、折りたたみ / 表の高さが
    /// 変われば作り直す。
    private func updateTables() {
        guard let host, let storage = host.editorContentStorage?.textStorage else { return }
        refreshTableInputs()
        let plan = highlighter.currentPlan
        tables.update(
            plan: plan, storage: storage, text: storage.mutableString,
            unresolvedWikiLinkRanges: highlighter.unresolvedWikiLinkRanges(within: plan.tables.map(\.range)))
        applyTableChanges()
    }

    /// 選択範囲と表の最大幅(本文の幅 = テキストコンテナの幅から行のパディングを除いたもの)を最新にする。
    private func refreshTableInputs() {
        guard let host else { return }
        tables.selectionDidChange(host.editorSelectedRanges)
        tables.containerWidthDidChange(host.imageContainerWidth)
    }

    /// 溜まった作り直し範囲を要素の再生成とレイアウト無効化に載せる(Front Matter と同じ)。範囲の段落は
    /// `edited(.editedAttributes)` でも作り直させる(ヘッダー行の隠しと予約高さ、展開中のブロックの Syntax Marker 隠しの
    /// 除外は表示用段落そのものが変わるので、`recordEditAction` の使い回しでは足りない)。
    private func applyTableChanges() {
        applyBlockPreviewChanges(tables)
    }

    /// テーブルとコードブロックで共通の、折りたたみの変化の適用。
    private func applyBlockPreviewChanges<S>(_ controller: BlockPreviewController<S>) {
        if controller.hasPendingPresentation, host?.editorHasMarkedText == true { scheduleHighlight() }
        if controller.takeNeedsRedraw() { requestViewportRelayout() }
        guard controller.hasPendingDirtyRanges else { return }
        if host?.editorHasMarkedText == true {
            scheduleHighlight()
            return
        }
        let length = host?.editorContentStorage?.textStorage?.length ?? 0
        let dirtyRanges = controller.takePendingDirtyRanges().compactMap { range -> NSRange? in
            let clipped = NSIntersectionRange(range, NSRange(location: 0, length: length))
            return clipped.length > 0 ? clipped : nil
        }
        regenerateElements(in: dirtyRanges)
        regenerateParagraphs(in: dirtyRanges)
    }

    /// 直近のビューポートレイアウトで表を置いた矩形(ビュー座標)。ブロックの先頭位置がキー。クリック判定に使う。
    private var tablePreviewFrames: [Int: CGRect] = [:]
    /// 直近のビューポートレイアウトでコードブロックの箱を置いた矩形(ビュー座標)。ブロックの先頭位置がキー。
    private var codeBlockPreviewFrames: [Int: CGRect] = [:]
    /// 直近のビューポートレイアウトで Link Preview のカードを置いた矩形(ビュー座標)。段落の先頭位置がキー。
    private var linkPreviewFrames: [Int: CGRect] = [:]

    /// ビューポートレイアウトの開始。前回置いた表 / 箱の矩形を捨てる(ビューポートの外へ出た表の古い矩形が
    /// 本文の上に残らないように)。
    func viewportLayoutWillBegin() {
        tablePreviewFrames.removeAll(keepingCapacity: true)
        codeBlockPreviewFrames.removeAll(keepingCapacity: true)
        linkPreviewFrames.removeAll(keepingCapacity: true)
    }

    /// このフラグメント(1 テキスト段落)が折りたたまれたテーブルのヘッダー行なら、表の配置を返す。
    /// ビューポートレイアウトパスから呼ぶ。表の左端は本文の左端(行のパディングの内側)。
    func tablePreviewEntry(for fragment: NSTextLayoutFragment) -> TablePreviewEntry? {
        guard !tables.presented.isEmpty,
              let host, let contentManager = host.editorLayoutManager?.textContentManager,
              let elementRange = fragment.textElement?.elementRange else { return nil }
        let location = contentManager.offset(from: contentManager.documentRange.location, to: elementRange.location)
        guard let table = tables.presentedTable(at: location) else { return nil }
        let origin = host.editorTextContainerOrigin
        let frame = fragment.layoutFragmentFrame
        let textLinesBottom = Self.reservationTop(of: fragment)
        let tableFrame = CGRect(
            x: origin.x + host.editorLineFragmentPadding,
            y: frame.minY + textLinesBottom + origin.y + TablePreviewLayout.topMargin,
            width: table.layout.size.width, height: table.layout.size.height)
        tablePreviewFrames[location] = tableFrame
        return TablePreviewEntry(location: location, layout: table.layout, appearance: tables.appearance, frame: tableFrame)
    }

    /// point(ビュー座標)が折りたたまれたテーブルの表の上なら、そのセルの内容の末尾にキャレットを置くレンジを返す
    /// (呼び出し側が選択して、ブロックが展開される)。表の外なら nil。
    func tableCaretRange(atPoint point: CGPoint) -> NSRange? {
        for (location, frame) in tablePreviewFrames where frame.insetBy(dx: -2, dy: -2).contains(point) {
            guard let caret = tables.caretLocation(
                inTableAt: location, tablePoint: CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)),
                  caret <= documentLength
            else { continue }
            return NSRange(location: caret, length: 0)
        }
        return nil
    }

    // MARK: - コードブロック(ADR 0020)

    /// パース確定後にコードブロックを最新プラン(とハイライト適用済みのストレージ)へ同期し、折りたたみ / 箱の高さが
    /// 変われば作り直す。
    private func updateCodeBlocks() {
        guard let host, let storage = host.editorContentStorage?.textStorage else { return }
        refreshCodeBlockInputs()
        codeBlocks.update(plan: highlighter.currentPlan, storage: storage, text: storage.mutableString)
        applyCodeBlockChanges()
    }

    /// 選択範囲と箱の幅(Source のコードブロックの箱と同じテキストコンテナの全幅)を最新にする。
    private func refreshCodeBlockInputs() {
        guard let host else { return }
        codeBlocks.selectionDidChange(host.editorSelectedRanges)
        codeBlocks.lineFragmentPaddingDidChange(host.editorLineFragmentPadding)
        codeBlocks.containerWidthDidChange(frontMatterTableWidth(host))
    }

    private func applyCodeBlockChanges() {
        applyBlockPreviewChanges(codeBlocks)
    }

    /// コピー直後のコードブロック(ボタンがチェックマークになる)。`copiedResetTask` が戻す。
    private(set) var copiedCodeBlockLocation: Int?
    private var copiedResetTask: Task<Void, Never>?
    /// チェックマークを見せる時間。
    static let copiedFeedbackDuration: Duration = .milliseconds(1500)

    /// このフラグメント(1 テキスト段落)が折りたたまれたコードブロックの先頭の行なら、箱の配置を返す。
    /// ビューポートレイアウトパスから呼ぶ。箱はテキストコンテナの全幅(コンテナ左端 = ビュー座標の origin.x)。
    func codeBlockPreviewEntry(for fragment: NSTextLayoutFragment) -> CodeBlockPreviewEntry? {
        guard !codeBlocks.presented.isEmpty,
              let host, let contentManager = host.editorLayoutManager?.textContentManager,
              let elementRange = fragment.textElement?.elementRange else { return nil }
        let paragraphStart = contentManager.offset(from: contentManager.documentRange.location, to: elementRange.location)
        guard let item = codeBlocks.presentedBlock(startingParagraphAt: paragraphStart) else { return nil }
        let location = item.block.range.location
        let origin = host.editorTextContainerOrigin
        let frame = fragment.layoutFragmentFrame
        let textLinesBottom = Self.reservationTop(of: fragment)
        let boxFrame = CGRect(
            x: origin.x,
            y: frame.minY + textLinesBottom + origin.y + CodeBlockPreviewLayout.topMargin,
            width: item.layout.size.width, height: item.layout.size.height)
        codeBlockPreviewFrames[location] = boxFrame
        return CodeBlockPreviewEntry(
            location: location, layout: item.layout, appearance: codeBlocks.appearance, frame: boxFrame,
            showsCopied: copiedCodeBlockLocation == location)
    }

    /// point(ビュー座標)が折りたたまれたコードブロックの箱の上(コピーボタンの上を除く)なら、その点の文字の間に
    /// キャレットを置くレンジを返す(呼び出し側が選択して、ブロックが展開される)。箱の外なら nil。
    func codeBlockCaretRange(atPoint point: CGPoint) -> NSRange? {
        for (location, frame) in codeBlockPreviewFrames where frame.insetBy(dx: -2, dy: -2).contains(point) {
            let local = CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)
            guard !codeBlocks.isOnCopyButton(inCodeBlockAt: location, point: local),
                  let caret = codeBlocks.caretLocation(inCodeBlockAt: location, point: local),
                  caret <= documentLength
            else { continue }
            return NSRange(location: caret, length: 0)
        }
        return nil
    }

    /// point(ビュー座標)が折りたたまれたコードブロックのコピーボタンの上なら、そのブロックの先頭とコピーする本文
    /// (フェンスとインデントを除く)。それ以外は nil。
    func codeBlockCopyTarget(atPoint point: CGPoint) -> (location: Int, text: String)? {
        for (location, frame) in codeBlockPreviewFrames where frame.contains(point) {
            let local = CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)
            guard codeBlocks.isOnCopyButton(inCodeBlockAt: location, point: local),
                  let text = codeBlocks.copyText(forCodeBlockAt: location) else { continue }
            return (location, text)
        }
        return nil
    }

    /// コピーボタンが押された: そのブロックのボタンをしばらくチェックマークにする(描き直しだけ。高さは変わらない)。
    func noteCodeBlockCopied(at location: Int) {
        copiedResetTask?.cancel()
        copiedCodeBlockLocation = location
        requestViewportRelayout()
        copiedResetTask = Task { [weak self] in
            try? await Task.sleep(for: Self.copiedFeedbackDuration)
            guard !Task.isCancelled, let self else { return }
            self.copiedCodeBlockLocation = nil
            self.requestViewportRelayout()
        }
    }

    // MARK: - Link Preview(ADR 0046)

    /// ページの情報の取得元。注入されなければ機能は無効(候補を持たず、要求も飛ばない)。差し替えると取り直す。
    var linkPreviewProvider: (any LinkPreviewProvider)? {
        get { linkPreviewStore.provider }
        set {
            guard linkPreviewStore.provider !== newValue else { return }
            linkPreviewStore.provider = newValue
            updateLinkPreviews()
        }
    }

    /// Link Preview の設定。無効なら候補を持たず、進行中の取得も取り消す(外への要求はゼロ)。
    var linkPreviewOptions = LinkPreviewOptions() {
        didSet {
            guard linkPreviewOptions != oldValue else { return }
            updateLinkPreviews()
        }
    }

    /// 候補が取得の対象になるか(設定で有効、かつ Provider あり)。
    private var isLinkPreviewActive: Bool { linkPreviewOptions.isEnabled && linkPreviewStore.provider != nil }

    /// パース確定後に候補を最新プラン(とハイライト適用済みのストレージ)へ同期し、折りたたみ / カードの高さが変われば作り直す。
    private func updateLinkPreviews() {
        guard let host, let storage = host.editorContentStorage?.textStorage else { return }
        refreshLinkPreviewInputs()
        linkPreviews.update(
            plan: highlighter.currentPlan, storage: storage, text: storage.mutableString, store: linkPreviewStore,
            isActive: isLinkPreviewActive)
        applyLinkPreviewChanges()
    }

    /// 選択範囲とカードの幅(本文の幅: 表と同じ)を最新にする。
    private func refreshLinkPreviewInputs() {
        guard let host else { return }
        linkPreviews.selectionDidChange(host.editorSelectedRanges)
        linkPreviews.containerWidthDidChange(host.imageContainerWidth)
    }

    private func applyLinkPreviewChanges() {
        applyBlockPreviewChanges(linkPreviews)
    }

    /// 取得(ページの情報、画像)が終わった: その URL の候補(空なら全部)のレイアウトを取り直して、折りたたみ / 高さ / 見た目の
    /// 変化を反映する。マウスの追跡中(ドラッグ選択)は作り直しを保留し、追跡の終わりでまとめて反映する(選択・フォーカスの
    /// 変化と同じ: 途中で本文が動くと選択位置が変わる)。
    private func linkPreviewsDidLoad(destinations: Set<String>) {
        if destinations.isEmpty {
            linkPreviews.invalidateLayouts()
        } else {
            linkPreviews.invalidateLayouts { destinations.contains($0.block.destination) }
        }
        if canRegenerateNow { applyLinkPreviewChanges() }
    }

    /// このフラグメント(1 テキスト段落)が折りたたまれた候補の段落なら、カードの配置を返す。ビューポートレイアウトパスから
    /// 呼ぶ。カードの左端は本文の左端(行のパディングの内側。表と同じ)。
    func linkPreviewEntry(for fragment: NSTextLayoutFragment) -> LinkPreviewEntry? {
        guard !linkPreviews.presented.isEmpty,
              let host, let contentManager = host.editorLayoutManager?.textContentManager,
              let elementRange = fragment.textElement?.elementRange else { return nil }
        let location = contentManager.offset(from: contentManager.documentRange.location, to: elementRange.location)
        guard let item = linkPreviews.presentedLinkPreview(at: location) else { return nil }
        let origin = host.editorTextContainerOrigin
        let frame = fragment.layoutFragmentFrame
        let textLinesBottom = Self.reservationTop(of: fragment)
        let cardFrame = CGRect(
            x: origin.x + host.editorLineFragmentPadding,
            y: frame.minY + textLinesBottom + origin.y + LinkPreviewLayout.topMargin,
            width: item.layout.size.width, height: item.layout.size.height)
        linkPreviewFrames[location] = cardFrame
        return LinkPreviewEntry(location: location, layout: item.layout, appearance: linkPreviews.appearance, frame: cardFrame)
    }

    /// point(ビュー座標)が折りたたまれた候補のカードの上なら、書かれた URL を開くリンク(「編集」は URL の末尾)。
    /// カードの外、またはその候補に触る編集の後(次のパース待ち)なら nil。
    func linkPreviewHit(atPoint point: CGPoint) -> LinkHit? {
        for (location, frame) in linkPreviewFrames where frame.contains(point) {
            guard let target = linkPreviews.linkTarget(forLinkPreviewAt: location),
                  target.editCaret <= documentLength else { continue }
            return LinkHit(target: .url(destination: target.destination), editCaret: NSRange(location: target.editCaret, length: 0), isRendered: true)
        }
        return nil
    }

    /// パース確定後に隠すマーカーを最新プランへ同期し、変わった段落を再生成させる。
    private func updateLivePreview() {
        refreshLivePreviewFocus()
        let plan = highlighter.currentPlan
        // 1 文字のリストマーカーは箇条書きの記号(`-` `*` `+`)。番号付き(`1.` `1)`)は 2 文字以上
        let bullets = plan.spans.lazy.filter { $0.kind == .listMarker && $0.range.length == 1 }.map(\.range)
        livePreview.update(
            markers: plan.concealableMarkers, bullets: Array(bullets),
            collapsing: Self.setextUnderlines(in: plan, text: documentString))
        applyLivePreviewChanges()
    }

    /// 隠せるマーカーのうち Setext 見出しの下線("=" / "-" の列。見出しのスパンの中にあり、ATX の "#" ではないもの)。
    static func setextUnderlines(in plan: HighlightPlan, text: NSString) -> [NSRange] {
        let headings = plan.spans.compactMap { span -> NSRange? in
            if case .heading = span.kind { return span.range }
            return nil
        }
        guard !headings.isEmpty else { return [] }
        return plan.concealableMarkers.filter { marker in
            guard marker.length > 0, NSMaxRange(marker) <= text.length else { return false }
            let first = text.character(at: marker.location)
            guard first == 0x3D || first == 0x2D else { return false }
            return headings.contains { NSIntersectionRange($0, marker) == marker }
        }
    }

    /// マウスのボタンが押されている間(macOS の `mouseDown` の追跡ループ)。この間は選択やフォーカスの変化で段落を
    /// 作り直さない: クリックで Syntax Marker が現れてレイアウトがずれると、押した点と離した点が別の文字に写像されて
    /// 意図しない範囲選択になる(見出しの行末より右をクリックすると行末までが選択される)。離したときに
    /// `mouseTrackingDidEnd()` でまとめて反映する。
    var isMouseTracking = false {
        didSet {
            if oldValue, !isMouseTracking { mouseTrackingDidEnd() }
        }
    }

    /// 追跡中に保留した再生成を反映する。
    private func mouseTrackingDidEnd() {
        guard !isRegeneratingParagraphs else { return }
        if frontMatter.isEnabled { applyFrontMatterChanges() }
        if tables.isEnabled { applyTableChanges() }
        if codeBlocks.isEnabled { applyCodeBlockChanges() }
        if linkPreviews.isEnabled { applyLinkPreviewChanges() }
        if livePreview.isEnabled { applyLivePreviewChanges() }
    }

    /// 再生成を今行ってよいか(再生成の最中でもマウスの追跡中でもない)。
    private var canRegenerateNow: Bool { !isRegeneratingParagraphs && !isMouseTracking }

    /// 選択範囲の変化(キャレット移動)。フォーカスのある段落が変わったら、その段落を再生成させる。
    /// ビューの選択変更フックから呼ぶ。
    func selectionDidChangeForLivePreview() {
        if frontMatter.isEnabled, let host {
            frontMatter.selectionDidChange(host.editorSelectedRanges)
            if canRegenerateNow { applyFrontMatterChanges() }
        }
        if tables.isEnabled, let host {
            tables.selectionDidChange(host.editorSelectedRanges)
            if canRegenerateNow { applyTableChanges() }
        }
        if codeBlocks.isEnabled, let host {
            codeBlocks.selectionDidChange(host.editorSelectedRanges)
            if canRegenerateNow { applyCodeBlockChanges() }
        }
        if linkPreviews.isEnabled, let host {
            linkPreviews.selectionDidChange(host.editorSelectedRanges)
            if canRegenerateNow { applyLinkPreviewChanges() }
        }
        guard livePreview.isEnabled else { return }
        // 再生成の最中に来た選択変更でもフォーカスは追従させ、再生成だけ次の機会(次の選択変更か flush、追跡の終わり)に回す。
        refreshLivePreviewFocus()
        guard canRegenerateNow else { return }
        applyLivePreviewChanges()
    }

    private func refreshLivePreviewFocus() {
        guard let host else { return }
        livePreview.selectionDidChange(host.editorSelectedRanges, text: documentString)
    }

    /// エディタ(テキストビュー)が first responder になった / でなくなった。ビューの become / resign
    /// フックから呼ぶ。Live Preview ではフォーカスを失うと全行のマーカーが隠れ(閲覧表示)、戻ると
    /// キャレットの行が見える。フォーカスのある段落だけ再生成させる。
    func editorFocusDidChange(_ focused: Bool) {
        if frontMatter.isEnabled, frontMatter.isEditorFocused != focused, let host {
            frontMatter.selectionDidChange(host.editorSelectedRanges)
            frontMatter.editorFocusDidChange(focused)
            if canRegenerateNow { applyFrontMatterChanges() }
        } else {
            frontMatter.editorFocusDidChange(focused)
        }
        if tables.isEnabled, tables.isEditorFocused != focused, let host {
            tables.selectionDidChange(host.editorSelectedRanges)
            tables.editorFocusDidChange(focused)
            if canRegenerateNow { applyTableChanges() }
        } else {
            tables.editorFocusDidChange(focused)
        }
        if codeBlocks.isEnabled, codeBlocks.isEditorFocused != focused, let host {
            codeBlocks.selectionDidChange(host.editorSelectedRanges)
            codeBlocks.editorFocusDidChange(focused)
            if canRegenerateNow { applyCodeBlockChanges() }
        } else {
            codeBlocks.editorFocusDidChange(focused)
        }
        if linkPreviews.isEnabled, linkPreviews.isEditorFocused != focused, let host {
            linkPreviews.selectionDidChange(host.editorSelectedRanges)
            linkPreviews.editorFocusDidChange(focused)
            if canRegenerateNow { applyLinkPreviewChanges() }
        } else {
            linkPreviews.editorFocusDidChange(focused)
        }
        guard livePreview.isEditorFocused != focused else { return }
        // 先に選択範囲を最新にしてから切り替える(フォーカスの無い間の選択変更は段落を無効化しないので、
        // 戻るときはそのときの段落、失うときは今見えている段落が無効化される)。
        if livePreview.isEnabled { refreshLivePreviewFocus() }
        livePreview.editorFocusDidChange(focused)
        guard livePreview.isEnabled, canRegenerateNow else { return }
        applyLivePreviewChanges()
    }

    /// 溜まった無効化レンジの段落を再生成・再レイアウトさせる。IME 変換中は変換セッションを乱さないよう
    /// 見送り(レンジは溜めたまま)、確定後の flush(updateLivePreview)で適用する。
    private func applyLivePreviewChanges() {
        guard livePreview.hasPendingDirtyRanges else { return }
        if host?.editorHasMarkedText == true {
            scheduleHighlight()
            return
        }
        let dirtyRanges = livePreview.takePendingDirtyRanges()
        regenerateParagraphs(in: dirtyRanges)
    }

    private(set) var isRegeneratingParagraphs = false

    /// `ranges` を含む段落の表示用段落(NSTextParagraph)を作り直させてレイアウトを無効化する。
    /// NSTextContentStorage は `recordEditAction` では既存の段落を使い回すので、textStorage に
    /// 「属性が編集された」通知(`edited(.editedAttributes)`、属性自体は変えない)を出して
    /// 段落の再生成を強制する。ハイライトの属性適用と同じ経路なので、undo・delegate の
    /// テキスト変更通知(textDidChange)・IME には影響しない(文字編集ではないため
    /// `didProcessEditing` のガードで無視される)。
    func regenerateParagraphs(in ranges: [NSRange]) {
        guard !ranges.isEmpty,
              let contentStorage = host?.editorContentStorage,
              let storage = contentStorage.textStorage else { return }
        let text: NSString = storage.mutableString
        // 位置順に走査し、直前に求めた段落に収まるレンジは段落の算出を省く(段落ごとに 1 回)。
        // マーカーごとに paragraphRange を求めると、1 行に何万ものマーカーがある文書で
        // 行長 × マーカー数の二乗コストになる。
        var paragraphs: [NSRange] = []
        for range in ranges.sorted(by: { $0.location < $1.location }) {
            guard NSMaxRange(range) <= text.length else { continue }
            if let last = paragraphs.last, NSMaxRange(range) <= NSMaxRange(last) { continue }
            let start = paragraphs.last.map { max(NSMaxRange($0), range.location) } ?? range.location
            let paragraph = text.paragraphRange(for: NSRange(location: start, length: NSMaxRange(range) - start))
            guard paragraph.length > 0 else { continue }
            paragraphs.append(paragraph)
        }
        guard !paragraphs.isEmpty else { return }
        isRegeneratingParagraphs = true
        contentStorage.performEditingTransaction {
            for paragraph in paragraphs {
                storage.edited(.editedAttributes, range: paragraph, changeInLength: 0)
            }
        }
        isRegeneratingParagraphs = false
        requestViewportRelayout()
        // 再生成の最中(processEditing の通知の中)に届いた選択変更・フォーカス変更は無効化レンジを溜めるだけで
        // 適用を見送っている。次の操作を待たずにここで拾う(1 回だけ: 再帰しても溜まった分を使い切れば止まる)。
        applyLivePreviewChanges()
        applyFrontMatterChanges()
        applyTableChanges()
        applyCodeBlockChanges()
        applyLinkPreviewChanges()
    }

    private func updateBlockDecorations() {
        guard let contentStorage = host?.editorContentStorage,
              let layoutManager = host?.editorLayoutManager else { return }
        fragmentProvider.update(
            plan: highlighter.currentPlan,
            contentManager: contentStorage,
            layoutManager: layoutManager
        )
    }

    // MARK: - 折畳 / アウトライン

    var outline: [OutlineItem] { foldingController.outline }

    var isFoldingEnabled: Bool {
        get { foldingController.isEnabled }
        set {
            guard foldingController.isEnabled != newValue else { return }
            if !newValue { foldingController.unfoldAll() }
            foldingController.isEnabled = newValue
            applyFoldingChanges()
            // 折畳の有無に関わらずビューポート再レイアウトを無条件で要求する。
            // 折畳が 1 件もない(dirty レンジが空)場合 applyFoldingChanges は早期リターンし
            // 再レイアウトが起きないため、ガターは古い collectedLines(旧有効状態の
            // foldMarker)を描き続けてしまう(シェブロンが消えない/現れないバグ)。
            requestViewportRelayout()
        }
    }

    func fold(at headingLocation: Int) {
        if foldingController.fold(at: headingLocation) {
            applyFoldingChanges()
            moveSelectionOutOfFold(at: headingLocation)
        }
    }

    func unfold(at headingLocation: Int) {
        if foldingController.unfold(at: headingLocation) { applyFoldingChanges() }
    }

    func toggleFold(at headingLocation: Int) {
        if foldingController.toggleFold(at: headingLocation) {
            applyFoldingChanges()
            moveSelectionOutOfFold(at: headingLocation)
        }
    }

    /// 折畳の本体にキャレット(または選択)が含まれていたら見出し行末へ退避させる。
    /// 隠れた位置に選択が残ると、レイアウトフラグメントのない場所にキャレットが描かれ、
    /// 次のキー入力が見えないテキストへ挿入される(UIKit ではキーボードも出たまま)。
    private func moveSelectionOutOfFold(at headingLocation: Int) {
        guard let host,
              let fold = foldingController.state.folds.first(where: { $0.headingLocation == headingLocation }),
              fold.bodyRange.length > 0,
              host.editorSelectedRanges.contains(where: { range in
                  range.length == 0
                      ? NSLocationInRange(range.location, fold.bodyRange)
                      : NSIntersectionRange(range, fold.bodyRange).length > 0
              })
        else { return }
        // bodyRange の直前は見出し(最終)行の改行。その行の contentsEnd = 見出し行末。
        // アウトラインは次の flush まで旧座標のことがある(IME 中の flush 遅延など)ので、
        // 文書外を指していたら何もしない(getLineStart の NSRangeException 防止)。
        let text = documentString
        let terminatorLocation = fold.bodyRange.location - 1
        guard terminatorLocation >= 0, terminatorLocation < text.length else { return }
        host.editorSelect(NSRange(location: TextMotions.lineEnd(text: text, at: terminatorLocation), length: 0))
    }

    func unfoldAll() {
        if foldingController.unfoldAll() { applyFoldingChanges() }
    }

    func isFolded(at headingLocation: Int) -> Bool {
        foldingController.isFolded(headingLocation: headingLocation)
    }

    /// range と交差する折畳をすべて解除する。解除したら true。
    /// (見出しへのスクロール前・キャレットが隠し領域に入ったときの自動展開に使う)
    @discardableResult
    func unfoldAll(intersecting range: NSRange) -> Bool {
        guard foldingController.unfoldAll(intersecting: range) else { return false }
        applyFoldingChanges()
        return true
    }

    /// キャレット(選択)が折畳の隠し領域に入ったら自動展開する。
    /// IME 変換中は変換セッションを乱さないよう見送る(確定後の選択変更で再評価される)。
    func autoExpandFolds(atSelectedRanges ranges: [NSRange]) {
        guard isFoldingEnabled, !foldingController.state.isEmpty,
              host?.editorHasMarkedText != true
        else { return }
        var changed = false
        for range in ranges where foldingController.unfoldAll(intersecting: range) {
            changed = true
        }
        if changed { applyFoldingChanges() }
    }

    /// パース確定後にアウトライン・折畳状態を最新プランへ同期する。
    /// バックグラウンドパース経路ではパース完了(onBackgroundFlushApplied)後に呼ばれる。
    private func syncFolding() {
        foldingController.sync(plan: highlighter.currentPlan, text: host?.editorText ?? "")
        applyFoldingChanges()
    }

    /// 折畳状態の変化をレイアウトへ反映する。BlockFragmentProvider.update と同じく
    /// recordEditAction で要素再生成を強制し、ビューポートへ再レイアウトを要求する。
    private func applyFoldingChanges() {
        regenerateElements(in: foldingController.takePendingDirtyRanges())
    }

    /// `ranges` の要素(段落)を作り直させてレイアウトを無効化する。折りたたみ(列挙の除外)と Front Matter の
    /// 表(列挙の除外 + 開きの段落の表示用段落)が使う。
    private func regenerateElements(in dirtyRanges: [NSRange]) {
        guard !dirtyRanges.isEmpty,
              let contentStorage = host?.editorContentStorage,
              let layoutManager = host?.editorLayoutManager else { return }
        let textRanges = dirtyRanges.compactMap { contentStorage.textRange(for: $0) }
        contentStorage.performEditingTransaction {
            for textRange in textRanges {
                contentStorage.recordEditAction(in: textRange, newTextRange: textRange)
            }
        }
        for textRange in textRanges {
            layoutManager.invalidateLayout(for: textRange)
        }
        requestViewportRelayout()
    }

    private func requestViewportRelayout() {
        if let layoutManager = host?.editorLayoutManager {
            let controller = layoutManager.textViewportLayoutController
            controller.delegate?.textViewportLayoutControllerReceivedSetNeedsLayout?(controller)
        }
        host?.editorNeedsViewportRelayout()
    }

    /// [start, end) の段落にアウトラインの見出しがあればシェブロン情報を返す。
    /// 本体のない見出し(折畳不可)にはシェブロンを出さない。
    func foldMarker(inParagraphFrom start: Int, to end: Int) -> GutterFoldMarker? {
        guard isFoldingEnabled else { return nil }
        // アウトラインは見出し位置の昇順: 段落の先頭以降の最初の見出しから二分探索で始める(ガターの行ごとに
        // 全見出しを走査しない)
        let outline = foldingController.outline
        var low = 0
        var high = outline.count
        while low < high {
            let mid = (low + high) / 2
            if outline[mid].headingLocation < start { low = mid + 1 } else { high = mid }
        }
        guard let item = outline[low...].prefix(while: { $0.headingLocation < end }).first(where: { $0.bodyRange.length > 0 })
        else { return nil }
        return GutterFoldMarker(
            headingLocation: item.headingLocation,
            isFolded: foldingController.isFolded(headingLocation: item.headingLocation))
    }

    // MARK: - 行番号

    /// UTF-16 オフセットの 1-based 行番号。行インデックスは編集で破棄され、次回必要時に作り直す。
    func lineNumber(atOffset offset: Int) -> Int {
        let index = lineIndex ?? LineIndex(text: documentString)
        lineIndex = index
        return index.lineNumber(at: offset)
    }

    /// このフラグメント(1 テキスト段落)のガター行情報を返す。ビューポートレイアウトパスから呼ぶ。
    /// フラグメント frame はテキストコンテナ座標なので、コンテナ原点(textContainerInset 等)
    /// ぶんずらしてテキストビュー座標にする(AppKit / UIKit 共通)。
    func gutterLine(for fragment: NSTextLayoutFragment) -> GutterLine? {
        guard let host, let contentManager = host.editorLayoutManager?.textContentManager else { return nil }
        let offset = contentManager.offset(
            from: contentManager.documentRange.location,
            to: fragment.rangeInElement.location)
        let endOffset = contentManager.offset(
            from: contentManager.documentRange.location,
            to: fragment.rangeInElement.endLocation)
        // 段落スタイルの paragraphSpacingBefore(コードブロック先頭の上余白)ぶん、
        // 最初のテキスト行はフラグメント上端より下から始まる。行番号は行に揃える。
        let frame = fragment.layoutFragmentFrame
        // 潰れた行(Live Preview で隠した Setext 見出しの下線)には番号を出さない(前の行の番号に重なる)
        guard frame.height >= 1 else { return nil }
        let firstLineTop = Self.firstTextLineTop(
            of: fragment, appliedLineSpacing: Self.appliedLineSpacing(at: offset, in: contentManager),
            isDocumentStart: fragment.rangeInElement.location.compare(contentManager.documentRange.location) == .orderedSame)
        return GutterLine(
            number: lineNumber(atOffset: offset),
            yInTextView: frame.minY + firstLineTop + host.editorTextContainerOrigin.y,
            heightInTextView: max(0, frame.height - firstLineTop),
            foldMarker: foldMarker(inParagraphFrom: offset, to: endOffset))
    }

    /// フラグメント内で最初のテキスト行の文字が始まる高さ(フラグメント原点基準)。
    /// TextKit 2 は行間(段落スタイルの `lineSpacing`)を「文書の最初の行を除く各行の上」に置き、
    /// 文字のある行では `typographicBounds.minY` がそのぶん下がる。ところが空段落では行間が minY
    /// ではなく行の高さに畳み込まれる(minY 0・高さ = 本来の行高 + 行間)ので、そのまま使うと空行の
    /// 行番号だけ行間ぶん上にずれる。判定にはテーマ値ではなく、その段落に実際に付いている段落
    /// スタイルの行間(`appliedLineSpacing`)を使う: ハイライト前でまだスタイルの無い段落
    /// (行間 0 でレイアウトされている)を空段落と誤認して行番号を下げないため。
    static func firstTextLineTop(of fragment: NSTextLayoutFragment, appliedLineSpacing: CGFloat, isDocumentStart: Bool) -> CGFloat {
        guard let line = fragment.textLineFragments.first else { return 0 }
        let minY = line.typographicBounds.minY
        guard appliedLineSpacing > 0, !isDocumentStart, minY < appliedLineSpacing,
              line.typographicBounds.width == 0 else { return minY }
        return minY + appliedLineSpacing
    }

    /// `offset` の段落に実際に付いている段落スタイルの行間(無ければ 0)。
    static func appliedLineSpacing(at offset: Int, in contentManager: NSTextContentManager) -> CGFloat {
        guard let storage = (contentManager as? NSTextContentStorage)?.textStorage,
              offset >= 0, offset < storage.length,
              let style = storage.attribute(.paragraphStyle, at: offset, effectiveRange: nil) as? NSParagraphStyle
        else { return 0 }
        return style.lineSpacing
    }

    // MARK: - 画像プレビュー

    var imagePreviewOptions: ImagePreviewOptions {
        get { imagePreviewController.options }
        set {
            guard imagePreviewController.options != newValue else { return }
            imagePreviewController.options = newValue
            imagePreviewController.resetLoads()
            updateImagePreviews()
            // カードの画像(`og:image`)も同じ「リモート画像を読む」設定に従う(ADR 0046)
            linkPreviewStore.allowsRemoteImages = newValue.allowsRemoteImages
        }
    }

    var imageLoader: any ImageLoader {
        get { imagePreviewController.loader }
        set {
            guard imagePreviewController.loader !== newValue else { return }
            imagePreviewController.loader = newValue
            imagePreviewController.resetLoads()
            updateImagePreviews()
            linkPreviewStore.imageLoader = newValue
        }
    }

    /// 読み込みに失敗した画像(本文のプレビューと Link Preview のカードの画像)を読み直す(issue #7)。
    func retryFailedImages() {
        if imagePreviewController.retryFailedLoads() { imagePreviewController.onStateChange?() }
        linkPreviewStore.retryFailedImages()
    }

    /// 画像プレビューの状態を最新プランに同期し、スペーシングを適用する。
    /// バックグラウンドパース経路ではパース完了(onBackgroundFlushApplied)後に呼ばれる。
    func updateImagePreviews() {
        guard let host, let contentStorage = host.editorContentStorage else { return }
        imagePreviewController.update(references: resolvedImageReferences(in: highlighter.currentPlan))
        let containerWidth = host.imageContainerWidth
        imagePreviewController.applySpacings(
            contentStorage: contentStorage, containerWidth: containerWidth,
            availableWidth: { [fragmentProvider] in
                containerWidth - fragmentProvider.paragraphIndent(forParagraph: $0.paragraphRange)
            })
    }

    /// 計画の画像の参照のうち、埋め込み `![[image.png]]`(Laperm ADR 0054)はホストの Wiki Link の解決で Attachment の URL に
    /// 置き換える(`.attachment(URL)` 以外に解決される / 解決関数が無いものは落とす: 無い画像は Unresolved の色の文字のまま)。
    /// `![alt](url)` はそのまま。
    func resolvedImageReferences(in plan: HighlightPlan) -> [ImageReference] {
        plan.images.compactMap { image in
            guard let target = image.wikiTarget else { return image }
            guard let resolver = highlighter.wikiLinkResolver,
                  case .attachment(let url) = resolver(WikiLinkReference(target: target, range: image.range, isEmbed: true))
            else { return nil }
            var resolved = image
            resolved.destination = url.absoluteString
            return resolved
        }
    }

    /// コンテナ幅が変わったときに呼ぶ。loaded 画像のフィット高さが変わるため spacing を再計算する。
    /// ただし IME 変換中に直接 storage を触ると変換セッションを乱すため、
    /// onStateChange と同じガードに乗せて確定後に回す。
    func imageContainerWidthDidChange() {
        if host?.editorHasMarkedText == true {
            scheduleHighlight()
        } else {
            updateImagePreviews()
            if frontMatter.isEnabled, let host {
                frontMatter.containerWidthDidChange(frontMatterTableWidth(host))
                applyFrontMatterChanges()
            }
            if tables.isEnabled, let host {
                tables.containerWidthDidChange(host.imageContainerWidth)
                applyTableChanges()
            }
            if codeBlocks.isEnabled, let host {
                codeBlocks.lineFragmentPaddingDidChange(host.editorLineFragmentPadding)
        codeBlocks.containerWidthDidChange(frontMatterTableWidth(host))
                applyCodeBlockChanges()
            }
            if linkPreviews.isEnabled, let host {
                linkPreviews.containerWidthDidChange(host.imageContainerWidth)
                applyLinkPreviewChanges()
            }
        }
    }

    /// 段落の予約領域(paragraphSpacing)が始まる高さ = テキスト行群の下端(フラグメント原点基準)。画像のプレビューと、折りたたみの
    /// 表・箱・カードはここから下に置く。改行で終わる文書の最後の段落に付く追加行(最後の空行)は予約の下にあるので数えない
    /// (数えると予約 1 つぶん下にずれる。issue #3)。行が無い(レイアウト未確定)ときは 0。
    static func reservationTop(of fragment: NSTextLayoutFragment) -> CGFloat {
        if let fragment = fragment as? ReservingTextLayoutFragment { return fragment.textLinesBottom }
        return fragment.textLineFragments.reduce(0) { max($0, $1.typographicBounds.maxY) }
    }

    /// このフラグメント(1 テキスト段落)に属する画像のオーバーレイ配置(ビュー座標)を返す。
    func imagePreviewEntries(for fragment: NSTextLayoutFragment) -> [ImagePreviewOverlayEntry] {
        let references = imagePreviewController.references
        guard !references.isEmpty,
              let host,
              let contentManager = host.editorLayoutManager?.textContentManager,
              let elementRange = fragment.textElement?.elementRange
        else { return [] }
        let start = contentManager.offset(
            from: contentManager.documentRange.location, to: elementRange.location)
        let end = contentManager.offset(
            from: contentManager.documentRange.location, to: elementRange.endLocation)
        let paragraphReferences = references
            .filter { $0.paragraphRange.location >= start && $0.paragraphRange.location < end }
            .sorted { $0.range.location < $1.range.location }
        guard !paragraphReferences.isEmpty else { return [] }
        // 引用の段落は本文がインデントぶん右から始まるので、画像もその幅に収める(予約高さと同じ幅)
        let indent = fragmentProvider.paragraphIndent(forParagraph: NSRange(location: start, length: max(0, end - start)))
        let width = host.imageContainerWidth - indent
        let sizes = paragraphReferences.map {
            imagePreviewController.displaySize(for: $0, containerWidth: width)
        }
        let origin = host.editorTextContainerOrigin
        // テキスト行群の下端(フラグメント原点からの相対値)。予約領域はここから下に伸びる。
        let textLinesBottom = Self.reservationTop(of: fragment)
        // 引用のインデントはふつうフラグメントの x に入るが、インデントの無い追加行(最後の空行)が付くとフラグメントはコンテナの
        // 左端から始まるので足す
        let hasExtraLine = (fragment as? ReservingTextLayoutFragment)?.trailingExtraLineFragment != nil
        let textLeading = hasExtraLine ? indent : 0
        let items = ImagePreviewLayout.itemFrames(
            references: paragraphReferences,
            sizes: sizes,
            fragmentFrame: fragment.layoutFragmentFrame,
            textLinesBottom: textLinesBottom,
            leadingInset: host.editorLineFragmentPadding + textLeading,
            padding: ImagePreviewController.padding)
        return items.compactMap { item in
            guard let state = imagePreviewController.state(for: item.reference) else { return nil }
            return ImagePreviewOverlayEntry(
                reference: item.reference,
                frame: item.frame.offsetBy(dx: origin.x, dy: origin.y),
                state: state)
        }
    }

    // MARK: - リンク

    /// offset を含むリンク参照(パース確定済みの currentPlan から検索)
    func linkReference(at offset: Int) -> LinkReference? {
        highlighter.currentPlan.links.first { NSLocationInRange(offset, $0.range) }
    }

    /// offset を含む Wiki Link 参照(パース確定済みの currentPlan から検索)。埋め込み `![[image.png]]` は開く対象ではない
    /// (クリックはキャレットを置くだけ、ADR 0054)ので除く。
    func wikiLinkReference(at offset: Int) -> WikiLinkReference? {
        highlighter.currentPlan.wikiLinks.first { !$0.isEmbed && NSLocationInRange(offset, $0.range) }
    }

    /// point(ビュー座標)にオンスクリーンで実際に重なっている Wiki Link 参照を返す(`linkReference(atPoint:)` と同じ判定)。
    func wikiLinkReference(atPoint point: CGPoint, characterIndex: Int) -> WikiLinkReference? {
        guard let reference = wikiLinkReference(at: characterIndex),
              pointIsOn(range: reference.range, point: point)
        else { return nil }
        return reference
    }

    /// point に重なっている、開ける対象(Markdown Link か Wiki Link)のレンジ。Cmd+ホバーの下線に使う。
    func interactiveLinkRange(atPoint point: CGPoint, characterIndex: Int) -> NSRange? {
        if let wiki = wikiLinkReference(atPoint: point, characterIndex: characterIndex) { return wiki.range }
        return linkReference(atPoint: point, characterIndex: characterIndex)?.range
    }

    // MARK: - リンクのクリック / タップとメニュー(Laperm ADR 0031)

    /// point(ビュー座標)に重なっているリンク: 折りたたまれた Front Matter の表の値の URL、折りたたまれたテーブルの格子の
    /// セルの中のリンク、本文の Wiki Link / Markdown Link(裸の URL を含む)の順に見る。`characterIndex` は point に最も
    /// 近い文字(本文の判定に使う)。無ければ nil。
    func linkHit(atPoint point: CGPoint, characterIndex: Int) -> LinkHit? {
        // Link Preview のカード(ADR 0046): カード全体が書かれた URL のリンク
        if let hit = linkPreviewHit(atPoint: point) { return hit }
        if frontMatter.isCollapsed, let tableFrame = frontMatterTableFrame, tableFrame.contains(point) {
            guard let url = frontMatter.linkURL(atTablePoint: CGPoint(x: point.x - tableFrame.minX, y: point.y - tableFrame.minY)),
                  let caret = frontMatterCaretRange(atPoint: point)
            else { return nil }
            return LinkHit(target: .url(destination: url), editCaret: caret, isRendered: true)
        }
        for (location, frame) in tablePreviewFrames where frame.contains(point) {
            guard let layout = tables.presentedTable(at: location)?.layout,
                  let relative = layout.linkSourceOffset(at: CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)),
                  let caret = tableCaretRange(atPoint: point)
            else { return nil }
            let offset = location + relative
            if let wiki = wikiLinkReference(at: offset) {
                return LinkHit(target: .wiki(wiki), editCaret: caret, isRendered: true)
            }
            guard let link = linkReference(at: offset) else { return nil }
            return LinkHit(target: .url(destination: link.destination), editCaret: caret, isRendered: true)
        }
        let caret = NSRange(location: characterIndex, length: 0)
        if let wiki = wikiLinkReference(atPoint: point, characterIndex: characterIndex) {
            return LinkHit(target: .wiki(wiki), editCaret: caret, isRendered: isRenderedAsLink(at: characterIndex))
        }
        if let link = linkReference(atPoint: point, characterIndex: characterIndex) {
            return LinkHit(target: .url(destination: link.destination), editCaret: caret, isRendered: isRenderedAsLink(at: characterIndex))
        }
        return nil
    }

    /// 本文の `characterIndex` の文字がリンクとして描かれているか: Live Preview で、その文字の段落にフォーカスが無く
    /// (キャレットが無い、またはエディタがフォーカスを持たない)、展開中のテーブル / コードブロック(Source と同じ見た目)の
    /// 中でもない。段落は押した文字のもの(複数の段落にまたがるリンクは、段落ごとに描かれ方が違う)。
    func isRenderedAsLink(at characterIndex: Int) -> Bool {
        guard livePreview.isEnabled, let host else { return false }
        let text = documentString
        guard characterIndex <= text.length else { return false }
        let paragraph = text.paragraphRange(for: NSRange(location: characterIndex, length: 0))
        if livePreview.isFocused(paragraph: paragraph) { return false }
        if tables.isExempt(paragraph: paragraph) || codeBlocks.isExempt(paragraph: paragraph) { return false }
        return true
    }

    /// 「リンクをコピー」で渡す文字列: URL は解決したもの(できなければ書かれたまま)、Wiki Link は記法そのもの。
    func copyableText(for target: LinkHit.Target, baseURL: URL?) -> String? {
        switch target {
        case .url(let destination):
            return LinkURLResolver.resolve(destination: destination, baseURL: baseURL)?.absoluteString ?? destination
        case .wiki(let reference):
            guard let host else { return nil }
            let text = documentString
            guard NSMaxRange(reference.range) <= text.length else { return nil }
            return text.substring(with: reference.range)
        }
    }

    /// `range` のリンクの下線の色: Wiki Link なら解決結果に従った実効色(Unresolved は Unresolved の色)、それ以外はリンク色。
    func hoverUnderlineColor(for range: NSRange) -> PlatformColor {
        let theme = highlighter.theme
        if let wiki = highlighter.currentPlan.wikiLinks.first(where: { $0.range == range }) {
            if highlighter.wikiLinkResolver?(wiki) == .unresolved { return theme.effectiveUnresolvedLinkColor }
            return theme.style(for: .wikiLink)?.foregroundColor ?? theme.style(for: .link)?.foregroundColor ?? .lapermLink
        }
        return theme.style(for: .link)?.foregroundColor ?? .lapermLink
    }

    private func pointIsOn(range: NSRange, point: CGPoint) -> Bool {
        guard let rects = segmentFrames(for: range) else { return false }
        let tolerance: CGFloat = -2
        return rects.contains { $0.insetBy(dx: tolerance, dy: tolerance).contains(point) }
    }

    /// range(NSRange)をビュー座標の矩形群に変換する。折返しがあれば行ごとに 1 矩形。
    /// レイアウト未確定の場合はそのレンジだけレイアウトを保証する。
    func segmentFrames(for range: NSRange) -> [CGRect]? {
        guard let host,
              let layoutManager = host.editorLayoutManager,
              let contentManager = layoutManager.textContentManager,
              let textRange = contentManager.textRange(for: range)
        else { return nil }
        layoutManager.ensureLayout(for: textRange)
        var frames: [CGRect] = []
        let origin = host.editorTextContainerOrigin
        layoutManager.enumerateTextSegments(
            in: textRange, type: .standard, options: [.rangeNotRequired]
        ) { _, frame, _, _ in
            guard !frame.isNull else { return true }
            frames.append(frame.offsetBy(dx: origin.x, dy: origin.y))
            return true
        }
        return frames
    }

    /// point(ビュー座標)にオンスクリーンで実際に重なっているリンク参照を返す。
    /// 最寄り文字へのクランプでリンクにヒットしてしまうのを防ぐため、候補が見つかった後に
    /// 実際の描画矩形群を取得し、point がそのいずれかに含まれる場合のみ採用する
    /// (取りこぼし防止に小さな許容誤差を持たせる)。
    func linkReference(atPoint point: CGPoint, characterIndex: Int) -> LinkReference? {
        guard let reference = linkReference(at: characterIndex),
              let rects = segmentFrames(for: reference.range)
        else { return nil }
        let tolerance: CGFloat = -2
        return rects.contains { $0.insetBy(dx: tolerance, dy: tolerance).contains(point) }
            ? reference : nil
    }
}

/// 見出し行に表示する折畳インジケータ(ガター描画用)
struct GutterFoldMarker: Equatable {
    var headingLocation: Int
    var isFolded: Bool
}

/// ガターに描く 1 行ぶんの情報(ビューポートレイアウトパスから供給)
struct GutterLine: Equatable {
    var number: Int
    /// テキストビュー座標系でのフラグメント上端 y
    var yInTextView: CGFloat
    /// フラグメントの高さ(ヒット判定の行窓に使う)
    var heightInTextView: CGFloat = 0
    var foldMarker: GutterFoldMarker? = nil
}

extension MarkdownEditorEngine: NSTextStorageDelegate {
    func textStorage(
        _ textStorage: NSTextStorage,
        didProcessEditing editedMask: TextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        // 属性のみの編集(自分自身のハイライト適用)には反応しない — 無限ループ防止
        guard editedMask.contains(.editedCharacters) else { return }
        lineIndex = nil
        highlighter.noteEdit(editedRange: editedRange, changeInLength: delta)
        foldingController.noteEdit(editedRange: editedRange, changeInLength: delta, documentLength: documentLength)
        fragmentProvider.noteEdit(editedRange: editedRange, changeInLength: delta, text: textStorage.string as NSString)
        livePreview.noteEdit(editedRange: editedRange, changeInLength: delta)
        frontMatter.noteEdit(editedRange: editedRange, changeInLength: delta)
        tables.noteEdit(editedRange: editedRange, changeInLength: delta)
        codeBlocks.noteEdit(editedRange: editedRange, changeInLength: delta)
        linkPreviews.noteEdit(editedRange: editedRange, changeInLength: delta)
        // 編集で表 / 箱が動くので、前回のビューポートレイアウトの矩形では当たり判定しない(次のレイアウトが置き直す)
        viewportLayoutWillBegin()
        scheduleHighlight()
        host?.editorTextDidChange()
    }
}
