#if os(macOS)
import AppKit
import LapermCore

/// TextKit2 ベースの Markdown エディタビュー(AppKit)。
/// 警告: このクラス(および利用側)は `layoutManager` プロパティに絶対にアクセスしないこと。
/// アクセスした瞬間に TextKit1 互換モードへフォールバックし、全機能が壊れる。
///
/// ハイライト・折畳・画像プレビューのロジックは UIKit 版と共有の
/// `MarkdownEditorEngine` にあり、このクラスは AppKit 固有の入力・描画・座標系を担う。
@MainActor
public final class MarkdownTextView: NSTextView {
    let engine: MarkdownEditorEngine
    weak var gutterView: LineNumberGutterView?
    private var collectedLines: [GutterLine] = []

    /// テスト用: 共有エンジンのコンポーネントへの近道
    var markdownHighlighter: Highlighter { engine.highlighter }
    var imagePreviewController: ImagePreviewController { engine.imagePreviewController }
    var foldingController: FoldingController { engine.foldingController }

    public var theme: MarkdownTheme {
        get { engine.theme }
        set {
            engine.theme = newValue
            backgroundColor = newValue.backgroundColor
            gutterView?.apply(theme: newValue)
            font = newValue.bodyFont
            engine.applyThemeChange()
            updateTextInsets()
        }
    }

    public var showsLineNumbers: Bool = true {
        didSet { enclosingScrollView?.rulersVisible = showsLineNumbers }
    }

    /// 本文の左右余白(デフォルトは余白なし)。行番号ガターはルーラー(このビューの外)なので、
    /// 余白は左右対称で、ガターの表示・非表示でビュー自体の幅が変わる。
    public var margins: EditorMargins = .none {
        didSet {
            guard margins != oldValue else { return }
            updateTextInsets()
        }
    }

    /// 本文の上に置くヘッダ(サブビュー)。スクロールの内容に含まれ、本文と一緒にスクロールする。本文は
    /// `headerHeight` だけ下から始まり(`textContainerInset.height`。NSTextView では上下同値なので同じ余白が
    /// 下にも付く)、ヘッダはテキストコンテナと同じ左右位置(余白 + lineFragmentPadding)に `layout()` で置かれる。
    public var headerView: NSView? {
        didSet {
            guard headerView !== oldValue else { return }
            oldValue?.removeFromSuperview()
            if let headerView { addSubview(headerView) }
            updateHeaderInset()
            needsLayout = true
        }
    }

    /// ヘッダの高さ(`headerView` が無ければ使われない)。中身の計測から(ヘッダ自身のレイアウトの中で)変わることも
    /// あるので、frame はその場で合わせ(レイアウト中に立てた `needsLayout` は落ちることがある)、本文のビューポート
    /// (ガターの行番号・画像・Front Matter の表は `textContainerOrigin` 基準で集めてある)は次のランループで
    /// 描き直す。
    public var headerHeight: CGFloat = 0 {
        didSet {
            guard headerHeight != oldValue else { return }
            updateHeaderInset()
            layoutHeader()
            needsLayout = true
            guard headerView != nil else { return }
            RunLoop.main.perform { [weak self] in
                guard let self else { return }
                self.textLayoutManager?.textViewportLayoutController.layoutViewport()
                self.gutterView?.needsDisplay = true
                self.needsDisplay = true
            }
        }
    }

    /// 編集支援機能の設定(デフォルト全 ON)
    public var editingOptions = EditingOptions()

    /// Embed(Laperm ADR 0045)の保存先。設定されていれば、画像のペースト / ドロップとホストの `embedImages` が画像を
    /// ここに保存し、返った相対パスの `![](…)` をキャレット(ドロップなら落とした位置)に挿入する。nil(既定)なら画像の
    /// ペースト / ドロップは NSTextView のまま(ファイルの URL はパスの文字列、画像データは無視)。weak 保持なので利用側が持つ。
    public weak var attachmentStore: (any AttachmentStore)? {
        didSet { updateDragTypeRegistration() }
    }

    /// ホスト独自のペーストボードの型のドロップを文字列にして挿入する(Laperm のサイドバーの行、ADR 0045)。
    public var droppedItemHandler: DroppedItemHandler? {
        didSet { updateDragTypeRegistration() }
    }

    /// 受け付けるペーストボードの型: NSTextView のものに、`attachmentStore` があれば画像(PNG、TIFF、ファイルの URL)、
    /// `droppedItemHandler` があればその型を足す(ドラッグの登録もこれで決まる)。
    public override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        var types = super.readablePasteboardTypes
        if attachmentStore != nil {
            for type in [NSPasteboard.PasteboardType.png, .tiff, .fileURL] where !types.contains(type) { types.append(type) }
        }
        if let handler = droppedItemHandler {
            for identifier in handler.typeIdentifiers {
                let type = NSPasteboard.PasteboardType(identifier)
                if !types.contains(type) { types.append(type) }
            }
        }
        return types
    }

    /// リンク操作の設定(デフォルト: Cmd+クリックで開く)
    public var linkOptions = LinkOptions()

    /// リンクを開く前のフック。true を返すと消費し、デフォルト動作
    /// (NSWorkspace.shared.open)を行わない。
    public var onOpenLink: ((URL) -> Bool)?

    /// Wiki Link(`[[Note]]`)を Cmd+クリックしたときのフック。エディタは解決先を知らないので、URL ではなく
    /// 記法の内容(タイトル / パス、見出し、Alias)を渡す。無ければ何もしない(デフォルト動作は無い)。
    public var onOpenWikiLink: ((WikiLinkReference) -> Bool)?

    /// Wiki Link の解決関数(ホストが差し込む)。`.unresolved` の Wiki Link は Theme の Unresolved の色で描く。
    /// 解決結果だけが変わったら `refreshWikiLinkResolution()` を呼ぶこと。
    public var wikiLinkResolver: ((WikiLinkReference) -> WikiLinkResolution)? {
        get { engine.highlighter.wikiLinkResolver }
        set { engine.highlighter.wikiLinkResolver = newValue }
    }

    /// Wiki Link の解決結果だけが変わった(Note の増減)ときに色を付け直す。再パースはしない。
    public func refreshWikiLinkResolution() { engine.refreshWikiLinkResolution() }

    /// パースが確定するたびに、確定した計画とその時点の本文で呼ばれる(Link Index の更新など)。
    public var onHighlightPlanChange: ((HighlightPlan, String) -> Void)? {
        get { engine.onHighlightPlanChange }
        set { engine.onHighlightPlanChange = newValue }
    }

    /// キー入力のインターセプタ(weak 保持)。Vim モード等のモーダル編集の実装点。
    /// IME 変換中(marked text)は変換セッションを優先し、呼ばれない。
    public weak var inputInterceptor: (any TextInputInterceptor)?

    /// カーソル形状。bar 以外ではシステムの挿入ポイントを消してオーバーレイで描く。
    /// 注意: 現状オーバーレイはフォーカス状態を見ない(非フォーカスでも表示される)
    /// bar 以外のスタイル中は `insertionPointColor` を外部から設定しないこと(システムキャレットの再表示と、bar 復帰時の保存色復元により設定が失われるため)。
    public var insertionPointStyle: InsertionPointStyle = .bar {
        didSet {
            guard insertionPointStyle != oldValue else { return }
            // システムのインジケータ(NSTextInsertionIndicator)はサブビュー構成に
            // 依存しないよう色で消し、bar に戻すとき元色を復元する
            if insertionPointStyle == .bar {
                if let color = barInsertionPointColor { insertionPointColor = color }
                barInsertionPointColor = nil
            } else if barInsertionPointColor == nil {
                barInsertionPointColor = insertionPointColor
                insertionPointColor = .clear
            }
            updateInsertionPointOverlay()
        }
    }

    /// 画像プレビューの設定。baseURL / allowsRemoteImages の変更は全ロードをやり直す。
    public var imagePreviewOptions: ImagePreviewOptions {
        get { engine.imagePreviewOptions }
        set { engine.imagePreviewOptions = newValue }
    }

    /// 画像ローダー。差し替えると全ロードをやり直す。
    public var imageLoader: any ImageLoader {
        get { engine.imageLoader }
        set { engine.imageLoader = newValue }
    }

    /// 読み込みに失敗した画像だけを読み直す。画像が後から届いた(同期、接続の回復)ときにホストが呼ぶ。読めている画像は
    /// そのまま残る。
    public func retryFailedImages() { engine.retryFailedImages() }

    /// Link Preview(Laperm ADR 0046)のページの情報の取得元。nil(既定)なら機能は無効。差し替えると全部取り直す。
    public var linkPreviewProvider: (any LinkPreviewProvider)? {
        get { engine.linkPreviewProvider }
        set { engine.linkPreviewProvider = newValue }
    }

    /// Link Preview の設定。無効にすると進行中の取得も取り消す。
    public var linkPreviewOptions: LinkPreviewOptions {
        get { engine.linkPreviewOptions }
        set { engine.linkPreviewOptions = newValue }
    }

    // MARK: - Completion(Laperm ADR 0047)

    /// Completion の状態(きっかけ、一覧、キー操作)。見せ方(パネル)はこのビューが持つ。
    let completion = CompletionController()
    /// Completion List のパネル(一覧が開いたときに作る)。
    private var completionPanel: CompletionPanel?
    /// パネルを出している間の監視(スクロール、ウィンドウの移動・リサイズ・非 key 化で閉じる)。
    private var completionObservers: [any NSObjectProtocol] = []
    /// 打鍵による編集(文字の挿入・削除、IME の未確定文字、ペア補完)の最中。この間のキャレットの移動と本文の変化は
    /// 一覧を閉じず、終わってから `noteTyping` で判定し直す。
    private var isTypingEdit = false

    /// Completion の候補の供給元。nil(既定)なら Completion は起きない。
    public var completionProvider: (any CompletionProvider)? {
        get { completion.provider }
        set { completion.provider = newValue }
    }

    /// Completion の設定。無効にすると開いている一覧も閉じる。
    public var completionOptions: CompletionOptions {
        get { completion.options }
        set { completion.options = newValue }
    }

    /// Completion List の状態の公開先(ホストが作る)。タップ / クリックでの確定(`choose`)もここから届く。
    public var completionList: CompletionListState? {
        get { completion.listState }
        set { completion.listState = newValue }
    }

    /// 一覧の打鍵以外の確定(パネルのクリック、iOS の段のタップ)。IME の変換中なら未確定の文字を確定させてから、候補で置き換える。
    @discardableResult
    func commitCompletion(_ item: CompletionItem? = nil) -> Bool {
        guard completion.session != nil else { return false }
        if hasMarkedText() {
            inputContext?.discardMarkedText()
            unmarkText()
        }
        guard let command = completion.commitCommand(for: item, in: string as NSString) else { return false }
        return perform(command)
    }

    /// 打鍵の後の判定(一覧を開く / 更新する / 閉じる)。先に保留のハイライトを流して計画を今の本文に合わせる(次のランループで
    /// どのみち走る仕事。変換中と大きな文書では合わず、検出が文字でも読む)。
    private func noteTypingForCompletion() {
        guard completion.options.isEnabled, completion.provider != nil else { return }
        let planIsCurrent = engine.highlightNow()
        let marked = hasMarkedText() ? markedRange() : nil
        completion.noteTyping(
            text: string as NSString, caret: selectedRange(), markedRange: marked.flatMap { $0.location == NSNotFound ? nil : $0 },
            plan: engine.highlighter.currentPlan, planIsCurrent: planIsCurrent)
    }

    /// 一覧の変化をパネルに映す: 開いていれば `[[` の直後(打ちかけの文字の左端)の下に出し、閉じていれば消す。
    private func updateCompletionPanel() {
        guard let session = completion.session, let window, window.isVisible else {
            completionPanel?.dismiss()
            stopObservingForCompletion()
            return
        }
        let panel = completionPanel ?? {
            let panel = CompletionPanel()
            panel.onSelect = { [weak self] row in
                guard let self, let item = self.completion.session?.items[row] else { return }
                self.commitCompletion(item)
            }
            completionPanel = panel
            return panel
        }()
        // 打ちかけの文字の左端(`[[` の直後)に揃える。折り返しでキャレットが別の行へ移ったら、キャレットの行に付いていく
        let start = NSRange(location: min(session.query.range.location, (string as NSString).length), length: 0)
        var anchorRect = firstRect(forCharacterRange: start, actualRange: nil)
        let caretRect = firstRect(forCharacterRange: NSRange(location: selectedRange().location, length: 0), actualRange: nil)
        if abs(caretRect.minY - anchorRect.minY) > 0.5 { anchorRect = caretRect }
        panel.present(items: session.items, selectedIndex: session.selectedIndex, anchorRect: anchorRect, parent: window)
        startObservingForCompletion()
    }

    /// 一覧が開いているときのキー: ↑↓ で選択、Return / Tab で確定、Esc で閉じる(消費する)。← → などキャレットを動かすキーと
    /// 修飾キー付きは閉じて流す。IME の変換中はキーを IME に任せる(変換を確定した後にもう 1 回)。
    func handlesCompletionKey(_ event: NSEvent) -> Bool {
        guard completion.session != nil, !hasMarkedText(), let input = KeyInput(event: event),
              let action = completion.keyAction(for: input)
        else { return false }
        switch action {
        case .moveUp: completion.moveSelection(by: -1)
        case .moveDown: completion.moveSelection(by: 1)
        case .commit: commitCompletion()
        case .dismiss: completion.dismiss()
        case .closeAndPassThrough:
            completion.close()
            return false
        }
        return true
    }

    private func startObservingForCompletion() {
        guard completionObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let close: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.completion.close() }
        }
        if let clipView = enclosingScrollView?.contentView {
            completionObservers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: clipView, queue: .main, using: close))
        }
        if let window {
            for name in [NSWindow.didResignKeyNotification, NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.willCloseNotification] {
                completionObservers.append(center.addObserver(forName: name, object: window, queue: .main, using: close))
            }
        }
    }

    private func stopObservingForCompletion() {
        for observer in completionObservers { NotificationCenter.default.removeObserver(observer) }
        completionObservers = []
    }

    /// テスト用: パネルが見えているか。
    var debugCompletionPanelIsVisible: Bool { completionPanel?.isVisible ?? false }
    var debugCompletionPanel: NSPanel? { completionPanel }

    // MARK: - アウトライン / 折りたたみ

    /// 現在のアウトライン(パース確定時に更新される)
    public var outline: [OutlineItem] { engine.outline }

    /// アウトラインが実際に変化したときだけ呼ばれる(Equatable 比較)
    public var onOutlineChange: (([OutlineItem]) -> Void)? {
        get { engine.onOutlineChange }
        set { engine.onOutlineChange = newValue }
    }

    /// 折りたたまれている見出しの集合が変わったときに、その見出し位置(昇順)で呼ばれる。
    /// API 呼び出し・ガターのクリック・編集による自動展開・見出しの消失のどれでも通知する
    public var onFoldingChange: (([Int]) -> Void)? {
        get { engine.onFoldingChange }
        set { engine.onFoldingChange = newValue }
    }

    /// 折りたたまれている見出しの位置(昇順)
    public var foldedHeadingLocations: [Int] { engine.foldedHeadingLocations }

    /// 折りたたみ機能の有効/無効。無効化すると全折畳を解除し、以後の折畳操作を無視する
    public var isFoldingEnabled: Bool {
        get { engine.isFoldingEnabled }
        set { engine.isFoldingEnabled = newValue }
    }

    /// Live Preview の有効/無効(既定は無効 = Source)。有効なら、キャレットのある行と選択範囲が触れる行を
    /// 除いて Syntax Marker(見出しの `#`、強調・打ち消し線・インラインコードの記号、リンク・画像の括弧、
    /// 引用の `>`)を幅ゼロで隠す。テキストストレージには触れない(コピーすれば Markdown がそのまま取れる)。
    public var isLivePreviewEnabled: Bool {
        get { engine.isLivePreviewEnabled }
        set { engine.isLivePreviewEnabled = newValue }
    }

    /// headingLocation(OutlineItem.headingLocation)のセクションを折りたたむ
    public func fold(at headingLocation: Int) { engine.fold(at: headingLocation) }
    public func unfold(at headingLocation: Int) { engine.unfold(at: headingLocation) }
    public func toggleFold(at headingLocation: Int) { engine.toggleFold(at: headingLocation) }
    public func unfoldAll() { engine.unfoldAll() }
    public func isFolded(at headingLocation: Int) -> Bool { engine.isFolded(at: headingLocation) }

    /// 見出しへスクロールする。祖先セクションが折畳中なら先に展開する
    public func scrollToHeading(at headingLocation: Int) {
        engine.unfoldAll(intersecting: NSRange(location: headingLocation, length: 0))
        scrollRangeToVisible(NSRange(location: headingLocation, length: 0))
    }

    /// 任意の範囲(UTF-16)を選択して見えるところまでスクロールする(Search の Match を開くときに使う)。
    /// 範囲は本文の長さに丸める。折畳中のセクションや Live Preview の箱に入るなら展開する(選択の変更で自動展開される)。
    public func select(_ range: NSRange) {
        let clamped = Self.clamp(range, toLength: (string as NSString).length)
        engine.unfoldAll(intersecting: clamped)
        setSelectedRange(clamped)
        scrollRangeToVisible(clamped)
    }

    static func clamp(_ range: NSRange, toLength length: Int) -> NSRange {
        let location = max(0, min(range.location, length))
        let end = max(location, min(NSMaxRange(range), length))
        return NSRange(location: location, length: end - location)
    }

    private var barInsertionPointColor: NSColor?
    private var hoveredLinkRange: NSRange?
    private var linkTrackingArea: NSTrackingArea?

    /// テスト用: 現在ホバー中のリンクレンジ。
    var debugHoveredLinkRange: NSRange? { hoveredLinkRange }

    /// テスト用: ホバー下線オーバーレイに設定されている矩形群。空ならオーバーレイ非表示相当。
    var debugLinkHoverUnderlineRects: [NSRect] { linkHoverOverlay.underlineRects }
    /// テスト用: ホバー下線の色。
    var debugLinkHoverColor: NSColor { linkHoverOverlay.color }

    private let insertionPointOverlay = InsertionPointOverlayView()
    private let linkHoverOverlay = LinkHoverOverlayView()
    private let imageOverlay = ImagePreviewOverlayView()
    private var collectedImageEntries: [ImagePreviewOverlayEntry] = []
    private var lastImageContainerWidth: CGFloat = 0
    private let frontMatterTableView = FrontMatterTableView()
    private var collectedFrontMatterEntry: FrontMatterTableEntry?
    private let tablePreviewOverlay = TablePreviewOverlayView()
    private var collectedTableEntries: [TablePreviewEntry] = []
    private let codeBlockPreviewOverlay = CodeBlockPreviewOverlayView()
    private var collectedCodeBlockEntries: [CodeBlockPreviewEntry] = []
    private let linkPreviewOverlay = LinkPreviewOverlayView()
    private var collectedLinkPreviewEntries: [LinkPreviewEntry] = []

    /// テスト用: 直近のビューポートレイアウトで収集したオーバーレイ配置。
    var debugImageEntries: [ImagePreviewOverlayEntry] { collectedImageEntries }
    /// テスト用: 直近のビューポートレイアウトで置いた Front Matter の表(折りたたまれていなければ nil)。
    var debugFrontMatterEntry: FrontMatterTableEntry? { collectedFrontMatterEntry }
    /// テスト用: Front Matter の折りたたみ状態。
    var frontMatterController: FrontMatterController { engine.frontMatter }
    /// テスト用: 直近のビューポートレイアウトで置いたテーブルの表(折りたたまれているものだけ)。
    var debugTableEntries: [TablePreviewEntry] { collectedTableEntries }
    /// テスト用: テーブルの折りたたみ状態。
    var tablePreviewController: TablePreviewController { engine.tables }
    /// テスト用: 直近のビューポートレイアウトで置いたコードブロックの箱(折りたたまれているものだけ)。
    var debugCodeBlockEntries: [CodeBlockPreviewEntry] { collectedCodeBlockEntries }
    /// テスト用: コードブロックの折りたたみ状態。
    var codeBlockPreviewController: CodeBlockPreviewController { engine.codeBlocks }
    /// テスト用: 直近のビューポートレイアウトで置いた Link Preview のカード(折りたたまれているものだけ)。
    var debugLinkPreviewEntries: [LinkPreviewEntry] { collectedLinkPreviewEntries }
    /// テスト用: Link Preview の折りたたみ状態。
    var linkPreviewController: LinkPreviewController { engine.linkPreviews }

    public convenience init(theme: MarkdownTheme = .default) {
        let contentStorage = NSTextContentStorage()
        let layoutManager = NSTextLayoutManager()
        contentStorage.addTextLayoutManager(layoutManager)
        // 高さは Apple の NSTextView(usingTextLayoutManager:) と同じ 1e7 にする。これより小さい高さ
        // (1,000,000 など)を与えると TextKit2 は
        // ビューポート単位の遅延レイアウトをやめて全段落をレイアウトしてしまい、
        // 初回表示・キーストロークごとの invalidateLayout が文書全体に比例するコストになる
        // (10k 行で 1 キーストローク数秒 → 数十 ms。ベンチで確認)。
        let container = NSTextContainer(size: CGSize(width: 0, height: 10_000_000))
        container.widthTracksTextView = true
        layoutManager.textContainer = container
        self.init(frame: .zero, textContainer: container, theme: theme)
    }

    init(frame frameRect: NSRect, textContainer container: NSTextContainer?, theme: MarkdownTheme) {
        self.engine = MarkdownEditorEngine(theme: theme)
        super.init(frame: frameRect, textContainer: container)
        configure()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("MarkdownTextView does not support NSCoder")
    }

    private func configure() {
        isRichText = false
        allowsUndo = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        font = engine.theme.bodyFont
        drawsBackground = true
        backgroundColor = engine.theme.backgroundColor
        // Find(Laperm ADR 0052): システムの Find バー(NSTextFinder)をスクロールビューの上端に出す。探す対象はストレージの
        // 生の Markdown。一致へ移る選択は `setSelectedRanges` を通るので、折畳中の本文の一致はそこで展開される。
        usesFindBar = true
        isIncrementalSearchingEnabled = true

        engine.host = self
        if let contentStorage = textContentStorage, let layoutManager = textLayoutManager {
            engine.attach(contentStorage: contentStorage, layoutManager: layoutManager)
        }

        imageOverlay.autoresizingMask = [.width, .height]
        addSubview(imageOverlay)
        frontMatterTableView.isHidden = true
        addSubview(frontMatterTableView)
        tablePreviewOverlay.autoresizingMask = [.width, .height]
        addSubview(tablePreviewOverlay)
        codeBlockPreviewOverlay.autoresizingMask = [.width, .height]
        addSubview(codeBlockPreviewOverlay)
        linkPreviewOverlay.autoresizingMask = [.width, .height]
        addSubview(linkPreviewOverlay)
        completion.onSessionChange = { [weak self] in self?.updateCompletionPanel() }
        completion.commit = { [weak self] item in self?.commitCompletion(item) }
        syncEditorFocus()
    }

    isolated deinit {
        stopObservingForCompletion()
        completionPanel?.dismiss()
    }

    // MARK: - フォーカス(Live Preview)

    /// first responder の変化をエンジンへ流す。Live Preview はフォーカスを失うと全行のマーカーを隠し
    ///(閲覧表示)、戻るとキャレットの行を見せる。ウィンドウが key でなくなるだけでは変えない。
    public override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        syncEditorFocus()
        return accepted
    }

    public override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            engine.editorFocusDidChange(false)
            completion.close()
        }
        return resigned
    }

    /// `focus()` がウィンドウに載る前に呼ばれた: 載ったときに first responder になる。
    private var focusesWhenInWindow = false

    /// 本文にキーボードフォーカスを移す。まだウィンドウに載っていなければ、載ったときに移す(SwiftUI はビューを作ってから
    /// ウィンドウに載せるので、作った直後のビューへの要求が黙って捨てられないように)。要求は 1 回きり。
    public func focus() {
        guard let window else {
            focusesWhenInWindow = true
            return
        }
        focusesWhenInWindow = false
        window.makeFirstResponder(self)
    }

    /// Find バーを出す(Laperm ADR 0052)。`replace` なら置換欄も。本文を first responder にしてから、システムの
    /// Edit > Find > Find… / Find and Replace… と同じ `performFindPanelAction` を送る(NSTextView は sender の `tag` を見る)。
    /// スクロールビューに入っていない(Find バーの置き場が無い)ときは何も起きない。
    public func showFind(replace: Bool) {
        focus()
        let item = NSMenuItem()
        item.tag = (replace ? NSTextFinder.Action.showReplaceInterface : .showFindInterface).rawValue
        performFindPanelAction(item)
    }

    /// ウィンドウの first responder と突き合わせる(become / resign を経ない付け外しにも追従する)。
    private func syncEditorFocus() {
        engine.editorFocusDidChange(window?.firstResponder === self)
    }

    /// 全文を再ハイライトする。`string` をプログラムで差し替えた後に呼ぶこと。
    public func highlightAll() { engine.highlightAll() }

    /// 保留中の編集を即時処理する(テストの継ぎ目)。
    func highlightNow() { engine.highlightNow() }
    func scheduleHighlight() { engine.scheduleHighlight() }

    /// プレビューが使える幅 = テキストコンテナの実効幅(lineFragmentPadding を除く)
    var imageContainerWidth: CGFloat {
        guard let container = textContainer else { return max(0, bounds.width) }
        return max(0, container.size.width - container.lineFragmentPadding * 2)
    }

    public override func textViewportLayoutControllerWillLayout(
        _ textViewportLayoutController: NSTextViewportLayoutController
    ) {
        super.textViewportLayoutControllerWillLayout(textViewportLayoutController)
        collectedLines.removeAll(keepingCapacity: true)
        collectedImageEntries.removeAll(keepingCapacity: true)
        collectedFrontMatterEntry = nil
        collectedTableEntries.removeAll(keepingCapacity: true)
        collectedCodeBlockEntries.removeAll(keepingCapacity: true)
        collectedLinkPreviewEntries.removeAll(keepingCapacity: true)
        engine.viewportLayoutWillBegin()
    }

    public override func textViewportLayoutController(
        _ textViewportLayoutController: NSTextViewportLayoutController,
        configureRenderingSurfaceFor textLayoutFragment: NSTextLayoutFragment
    ) {
        super.textViewportLayoutController(
            textViewportLayoutController,
            configureRenderingSurfaceFor: textLayoutFragment
        )
        collectedImageEntries.append(contentsOf: engine.imagePreviewEntries(for: textLayoutFragment))
        if let entry = engine.frontMatterTableEntry(for: textLayoutFragment) { collectedFrontMatterEntry = entry }
        if let entry = engine.tablePreviewEntry(for: textLayoutFragment) { collectedTableEntries.append(entry) }
        if let entry = engine.codeBlockPreviewEntry(for: textLayoutFragment) { collectedCodeBlockEntries.append(entry) }
        if let entry = engine.linkPreviewEntry(for: textLayoutFragment) { collectedLinkPreviewEntries.append(entry) }
        guard gutterView != nil, let line = engine.gutterLine(for: textLayoutFragment) else { return }
        collectedLines.append(line)
    }

    public override func textViewportLayoutControllerDidLayout(
        _ textViewportLayoutController: NSTextViewportLayoutController
    ) {
        super.textViewportLayoutControllerDidLayout(textViewportLayoutController)
        gutterView?.lines = collectedLines
        imageOverlay.update(entries: collectedImageEntries)
        frontMatterTableView.update(entry: collectedFrontMatterEntry)
        tablePreviewOverlay.update(entries: collectedTableEntries)
        codeBlockPreviewOverlay.update(entries: collectedCodeBlockEntries)
        linkPreviewOverlay.update(entries: collectedLinkPreviewEntries)
    }

    /// ガター付きの推奨構成。documentView は MarkdownTextView。
    public static func scrollableMarkdownEditor(theme: MarkdownTheme = .default) -> NSScrollView {
        let textView = MarkdownTextView(theme: theme)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        // maxSize を明示しないと frame 変更時に frame サイズへ追従してしまい、
        // 文書がクリップ領域より高くなっても伸びられずスクロール不能になる
        textView.minSize = .zero
        textView.maxSize = CGSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true

        let scrollView = NSScrollView()
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true

        let gutter = LineNumberGutterView(scrollView: scrollView)
        gutter.clientView = textView
        gutter.onToggleFold = { [weak textView] headingLocation in
            textView?.toggleFold(at: headingLocation)
        }
        gutter.apply(theme: textView.theme)
        scrollView.verticalRulerView = gutter
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = textView.showsLineNumbers
        textView.gutterView = gutter
        return scrollView
    }

    // MARK: - リンクホバー

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncEditorFocus()
        if window == nil { completion.close() }
        if focusesWhenInWindow, let window {
            focusesWhenInWindow = false
            // ビューの挿入(SwiftUI の更新)の最中には first responder を替えない: 次のターンで、まだそのウィンドウにあれば
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                window.makeFirstResponder(self)
            }
        }
        // NSTrackingArea に .mouseMoved を指定していても、ウィンドウ側が
        // mouseMoved イベントを受け取る設定になっていないと配送されないことがある
        // (特に SwiftUI がホストするウィンドウ)。Cmd+ホバーの下線表示のために明示的に有効化する。
        window?.acceptsMouseMovedEvents = true
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = linkTrackingArea { removeTrackingArea(area) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self)
        addTrackingArea(area)
        linkTrackingArea = area
    }

    public override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        refreshLinkHover(
            atPoint: convert(event.locationInWindow, from: nil),
            commandHeld: event.modifierFlags.contains(.command))
    }

    public override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        // Cmd の押下/解放時はポインタが動かなくてもホバー状態を更新する
        let location = window?.mouseLocationOutsideOfEventStream ?? .zero
        refreshLinkHover(
            atPoint: convert(location, from: nil),
            commandHeld: event.modifierFlags.contains(.command))
    }

    public override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        clearLinkHoverOnExit()
    }

    /// ポインタがビュー外へ出たときのホバー解除(下線とカーソル形状の両方を戻す)。
    /// mouseExited から分離してあるのはテストで直接呼べるようにするため。
    func clearLinkHoverOnExit() {
        guard hoveredLinkRange != nil else { return }
        clearLinkHover()
        NSCursor.iBeam.set()
    }

    /// Cmd+ホバーの下線・カーソル形状を更新する。
    /// mouseMoved / flagsChanged から分離してあるのはテストで直接呼べるようにするため。
    ///
    /// `flagsChanged` は `window?.mouseLocationOutsideOfEventStream` を使ってポインタ位置を
    /// 取得するが、この値はウィンドウ内のどこでもありうる(サイドバー・ガター・ウィンドウ外)。
    /// そのためまずポイントが `visibleRect` 内かどうかを確認し、外なら新規ホバーを作らない
    /// (既存ホバーの解除処理は下の共通パスで通す)。
    func refreshLinkHover(atPoint point: NSPoint, commandHeld: Bool) {
        var newRange: NSRange?
        if commandHeld, linkOptions.opensOnCommandClick, visibleRect.contains(point) {
            newRange = engine.interactiveLinkRange(atPoint: point, characterIndex: characterIndexForInsertion(at: point))
        }
        guard newRange != hoveredLinkRange else { return }
        hoveredLinkRange = newRange
        updateLinkHoverOverlay()
        if newRange != nil {
            NSCursor.pointingHand.set()
        } else {
            NSCursor.iBeam.set()
        }
    }

    /// 編集でレンジがずれるため、ホバー状態は編集のたびに破棄する。
    private func clearLinkHover() {
        hoveredLinkRange = nil
        updateLinkHoverOverlay()
    }

    /// ホバー中リンクの下線オーバーレイを配置する。
    ///
    /// `NSTextLayoutManager.addRenderingAttribute(.underlineStyle, ...)` を使う実装を
    /// 実機の GUI 検証で試したが、ビューポート再レイアウトを強制しても描画に反映されなかった
    /// (`.backgroundColor` など他のレンダリング属性は同じ手順で反映されるため、TextKit2 の
    /// 下線レンダリング属性特有の制約と判断した)。InsertionPointOverlayView と同じ
    /// 「座標を計算してオーバーレイに描く」方式に置き換えている。
    private func updateLinkHoverOverlay() {
        guard let range = hoveredLinkRange,
            let rects = engine.segmentFrames(for: range),
            !rects.isEmpty
        else {
            linkHoverOverlay.underlineRects = []
            linkHoverOverlay.removeFromSuperview()
            return
        }
        if linkHoverOverlay.superview !== self {
            addSubview(linkHoverOverlay)
        }
        linkHoverOverlay.frame = bounds
        linkHoverOverlay.color = engine.hoverUnderlineColor(for: range)
        linkHoverOverlay.underlineRects = rects
    }

    // MARK: - 入力インターセプト

    public override func keyDown(with event: NSEvent) {
        if interceptsKeyDown(event) { return }
        if handlesCompletionKey(event) { return }
        super.keyDown(with: event)
    }

    /// keyDown をインターセプタが消費すべきなら true。
    /// mouseDown / toggleCheckbox と同様、テストから直接呼べるよう分離してある。
    func interceptsKeyDown(_ event: NSEvent) -> Bool {
        guard let interceptor = inputInterceptor,
            !hasMarkedText(),
            let input = KeyInput(event: event)
        else { return false }
        return interceptor.textView(self, handle: input) == .handled
    }

    // MARK: - カーソル形状

    public override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool
    ) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if !isTypingEdit {
            completion.caretDidMove(text: string as NSString, caret: selectedRange(), plan: engine.highlighter.currentPlan)
        }
        updateInsertionPointOverlay()
        engine.autoExpandFolds(atSelectedRanges: selectedRanges.map(\.rangeValue))
        engine.selectionDidChangeForLivePreview()
        engine.refreshTypingAttributes()
    }

    public override func didChangeText() {
        super.didChangeText()
        clearLinkHover()
        updateInsertionPointOverlay()
    }

    /// IME 変換の終了。変換中に見送ったハイライト適用(highlightNow は marked text 中は
    /// 何もしない)を、確定で文字が変化しなかった場合でも確実に再開する。
    public override func unmarkText() {
        isTypingEdit = true
        defer {
            isTypingEdit = false
            noteTypingForCompletion()
        }
        super.unmarkText()
        engine.scheduleHighlight()
    }

    /// IME の未確定文字の変化も打鍵: 一覧は未確定の文字で絞り込まれる(Laperm ADR 0047)。
    public override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        isTypingEdit = true
        defer {
            isTypingEdit = false
            noteTypingForCompletion()
        }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    /// `margins` からテキストコンテナの左右 inset を決める(上下は触らない)。中央寄せはビュー幅に
    /// 依るので、幅が変わる `setFrameSize` からも呼ぶ。`NSTextView.textContainerInset` は左右同値。
    private func updateTextInsets() {
        let horizontal = margins.symmetricHorizontalInset(
            viewWidth: frame.width, fontSize: engine.theme.bodyFont.pointSize)
        let inset = NSSize(width: horizontal, height: textContainerInset.height)
        if inset != textContainerInset {
            textContainerInset = inset
        }
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateTextInsets()
    }

    /// ヘッダの分だけ本文を下げる(左右は `updateTextInsets` が持つ)。有限でない高さは 0 として扱う。
    private func updateHeaderInset() {
        let top = headerView == nil || !headerHeight.isFinite ? 0 : max(0, headerHeight)
        let inset = NSSize(width: textContainerInset.width, height: top)
        if inset != textContainerInset {
            textContainerInset = inset
        }
    }

    /// NSTextView(AXTextArea)は子要素を公開しないので、ヘッダの中のコントロール(ボタン・テキストフィールド)を
    /// 支援技術と XCUITest から見えるように、ヘッダを子として返す。
    public override func accessibilityChildren() -> [Any]? {
        var children = super.accessibilityChildren() ?? []
        if let headerView {
            children.append(contentsOf: NSAccessibility.unignoredChildren(from: [headerView]))
        }
        return children
    }

    /// ヘッダをテキストコンテナの左右位置に合わせて上端に置く。幅はテキストコンテナの実際の幅(行のパディングを除く)
    /// に合わせる(幅追従を切った構成ではビュー幅より狭い)。
    private func layoutHeader() {
        guard let headerView else { return }
        let padding = textContainer?.lineFragmentPadding ?? 0
        let x = textContainerInset.width + padding
        var width = max(0, bounds.width - 2 * x)
        if let containerWidth = textContainer?.size.width, containerWidth.isFinite, containerWidth > 0 {
            width = min(width, max(0, containerWidth - 2 * padding))
        }
        let frame = NSRect(x: x, y: 0, width: width, height: textContainerInset.height)
        if headerView.frame != frame { headerView.frame = frame }
    }

    /// `layout()` の実行中か。その中で立てた `needsLayout` は AppKit が `layout()` の後で下ろすので、
    /// 中から要求された再レイアウト(幅の変化で Front Matter の表を作り直すなど)は次のランループで改めて要求する。
    private var isPerformingLayout = false

    public override func layout() {
        isPerformingLayout = true
        defer { isPerformingLayout = false }
        super.layout()
        layoutHeader()
        updateInsertionPointOverlay()
        updateLinkHoverOverlay()
        imageOverlay.frame = bounds
        if imageContainerWidth != lastImageContainerWidth {
            lastImageContainerWidth = imageContainerWidth
            engine.imageContainerWidthDidChange()
        }
    }

    private func updateInsertionPointOverlay() {
        guard insertionPointStyle != .bar,
            selectedRange().length == 0,
            let frame = caretOverlayFrame()
        else {
            insertionPointOverlay.removeFromSuperview()
            return
        }
        if insertionPointOverlay.superview !== self {
            addSubview(insertionPointOverlay)
        }
        insertionPointOverlay.style = insertionPointStyle
        insertionPointOverlay.color = barInsertionPointColor ?? .textInsertionPointColor
        insertionPointOverlay.frame = frame
        insertionPointOverlay.needsDisplay = true
    }

    /// カーソル位置の文字を覆う矩形(textView 座標)。行末・空行では等幅 1 文字ぶんの幅。
    private func caretOverlayFrame() -> NSRect? {
        let text = string as NSString
        let caret = selectedRange().location
        guard caret != NSNotFound, caret <= text.length else { return nil }
        var characterRange = NSRange(location: caret, length: 0)
        if caret < TextMotions.lineEnd(text: text, at: caret) {
            characterRange = text.rangeOfComposedCharacterSequence(at: caret)
        }
        // キーストロークごとに呼ばれるため、レイアウト保証はキャレット周辺のみに絞る
        // (documentRange 全体だとビューポート単位の増分レイアウトが無効化される)
        guard var frame = engine.segmentFrames(for: characterRange)?.first else { return nil }
        if frame.width < 1 {
            // キャレットのみ(行末・空行)は等幅 1 文字ぶんの幅を与える
            frame.size.width = ("M" as NSString)
                .size(withAttributes: [.font: theme.bodyFont]).width
        }
        return frame
    }

    // MARK: - 編集支援

    public override func insertNewline(_ sender: Any?) {
        if editingOptions.continuesLists,
            let command = engine.newlineCommand(text: string as NSString, selection: selectedRange()),
            perform(command) {
            return
        }
        super.insertNewline(sender)
    }

    public override func insertTab(_ sender: Any?) {
        if editingOptions.indentsListItems,
            let command = engine.indentCommand(text: string as NSString, selection: selectedRange(), outdent: false),
            perform(command) {
            return
        }
        super.insertTab(sender)
    }

    public override func insertBacktab(_ sender: Any?) {
        if editingOptions.indentsListItems,
            let command = engine.indentCommand(text: string as NSString, selection: selectedRange(), outdent: true),
            perform(command) {
            return
        }
        super.insertBacktab(sender)
    }

    public override func insertText(_ insertString: Any, replacementRange: NSRange) {
        isTypingEdit = true
        defer {
            isTypingEdit = false
            noteTypingForCompletion()
        }
        // IME 変換中・属性付き文字列・置換指定付きの挿入(IME 確定等)は対象外
        if editingOptions.completesPairs, !hasMarkedText(),
            replacementRange.location == NSNotFound,
            let typed = insertString as? String,
            let command = EditingAssistant.insertion(
                text: string as NSString, selection: selectedRange(), typing: typed),
            perform(command) {
            return
        }
        super.insertText(insertString, replacementRange: replacementRange)
    }

    /// 語の削除と前方削除も打鍵(一覧は閉じずに絞り直す)。
    public override func deleteForward(_ sender: Any?) {
        isTypingEdit = true
        defer {
            isTypingEdit = false
            noteTypingForCompletion()
        }
        super.deleteForward(sender)
    }

    public override func deleteWordBackward(_ sender: Any?) {
        isTypingEdit = true
        defer {
            isTypingEdit = false
            noteTypingForCompletion()
        }
        super.deleteWordBackward(sender)
    }

    public override func deleteWordForward(_ sender: Any?) {
        isTypingEdit = true
        defer {
            isTypingEdit = false
            noteTypingForCompletion()
        }
        super.deleteWordForward(sender)
    }

    public override func deleteBackward(_ sender: Any?) {
        isTypingEdit = true
        defer {
            isTypingEdit = false
            noteTypingForCompletion()
        }
        // 空ペアの間で Backspace したら両側をまとめて削除(ペア補完の対になる操作)
        if editingOptions.completesPairs, !hasMarkedText(),
            let command = EditingAssistant.deleteBackward(
                text: string as NSString, selection: selectedRange()),
            perform(command) {
            return
        }
        // リスト項目の本文の先頭で Backspace したらマーカーごと消す(引用の行なら引用の記号を 1 段)
        if editingOptions.continuesLists, !hasMarkedText(),
            let command = engine.deleteMarkerCommand(text: string as NSString, selection: selectedRange()),
            perform(command) {
            return
        }
        super.deleteBackward(sender)
    }

    public override func paste(_ sender: Any?) {
        // 画像データ → 画像ファイルの URL → テキストの順(ADR 0045): 画像があれば Embed し、テキストは見ない
        if attachmentStore != nil, !hasMarkedText(), ImageSourceReader.hasImages(NSPasteboard.general) {
            embedImages(from: NSPasteboard.general, at: nil)
            return
        }
        if let pasted = NSPasteboard.general.string(forType: .string),
            applyLinkifiedPaste(pasted) {
            return
        }
        super.paste(sender)
    }

    // MARK: - Embed(Laperm ADR 0045)

    /// 画像を `attachmentStore` に保存させ、`![](…)` を挿入する(ホストの Command「Insert Image…」など)。`location` が nil なら
    /// 保存が終わった時点のキャレットに。保存先が無ければ何もせず nil。返した Task は挿入できたかを答える(テスト用)。
    @discardableResult
    public func embedImages(_ sources: [ImageAttachmentSource], at location: Int? = nil) -> Task<Bool, Never>? {
        guard let store = attachmentStore else { return nil }
        return Task { @MainActor in
            await ImageEmbedder.embed(
                sources, store: store, at: location,
                textLength: { (self.string as NSString).length },
                selection: { self.selectedRange() },
                perform: { self.perform($0) })
        }
    }

    /// ペーストボードの画像を Embed する(ペースト、ドロップ)。
    @discardableResult
    func embedImages(from pasteboard: NSPasteboard, at location: Int?) -> Task<Bool, Never>? {
        guard attachmentStore != nil else { return nil }
        return Task { @MainActor in
            let sources = await ImageSourceReader.imageSources(from: pasteboard)
            guard let task = embedImages(sources, at: location) else { return false }
            return await task.value
        }
    }

    /// ドロップされた文字列を `location` に挿入する(ホスト独自の項目の参照)。
    @discardableResult
    func insertDroppedText(_ text: String, at location: Int) -> Bool {
        let range = NSRange(location: min(location, (string as NSString).length), length: 0)
        return perform(EditCommand(replacementRange: range, replacementString: text,
                                   selectedRange: NSRange(location: range.location + (text as NSString).length, length: 0)))
    }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        let location = characterIndexForInsertion(at: convert(sender.draggingLocation, from: nil))
        if let handler = droppedItemHandler {
            let items = ImageSourceReader.droppedItemData(from: pasteboard, for: handler)
            if !items.isEmpty {
                if let text = handler.text(items) { insertDroppedText(text, at: location) }
                return true
            }
        }
        if attachmentStore != nil, ImageSourceReader.hasImages(pasteboard) {
            embedImages(from: pasteboard, at: location)
            return true
        }
        return super.performDragOperation(sender)
    }

    /// ペースト文字列がリンク化条件を満たせば適用して true。
    /// paste から分離してあるのはテストでペースト文字列を直接渡せるようにするため。
    func applyLinkifiedPaste(_ pasted: String) -> Bool {
        guard editingOptions.linkifiesPastedURL, !hasMarkedText(),
            let command = EditingAssistant.linkifyPaste(
                text: string as NSString, selection: selectedRange(), pasted: pasted)
        else { return false }
        return perform(command)
    }

    public override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // deviceIndependentFlagsMask は capsLock を含み、Caps Lock 中は常時セットされるため
        // 実際に押されうる修飾キーだけを見る
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        if event.clickCount == 1, modifiers == [.command], openLink(atPoint: point) {
            return
        }
        // Control+クリックは右クリックと同じ(リンクの上なら選択を動かさずにリンクのメニュー)
        if modifiers == [.control], popUpLinkMenu(for: event) {
            return
        }
        // Live Preview で描かれたリンクはクリックで開く(ADR 0031)。押した所から動かさずに離したときだけ: リンクの上から
        // 始めたドラッグは通常の選択にする
        if event.clickCount == 1, modifiers.isEmpty, linkOptions.opensRenderedLinksOnClick,
           let hit = linkHit(atPoint: point), hit.isRendered {
            if releasesWithoutDragging(from: event) {
                activateRenderedLink(hit)
                return
            }
        }
        if event.clickCount == 1, modifiers.isEmpty, expandFrontMatter(atPoint: point) {
            return
        }
        if event.clickCount == 1, modifiers.isEmpty, expandTable(atPoint: point) {
            return
        }
        if event.clickCount == 1, modifiers.isEmpty, copyCodeBlock(atPoint: point) || expandCodeBlock(atPoint: point) {
            return
        }
        if editingOptions.togglesCheckboxOnClick,
            event.clickCount == 1,
            modifiers.isEmpty,
            toggleCheckbox(atPoint: point) {
            return
        }
        // NSTextView はボタンを離すまで追跡し、離した点で選択を決め直す。その間に Live Preview がキャレットの行の
        // Syntax Marker を見せてレイアウトがずれると、同じ点が別の文字に写像されて範囲選択になる(見出しの行末より
        // 右をクリック → 行末までが選択される)。追跡が終わるまで段落の再生成を保留する。
        engine.isMouseTracking = true
        defer { engine.isMouseTracking = false }
        super.mouseDown(with: event)
    }

    /// point(ビュー座標)が Live Preview の Front Matter の表の上なら、その Property の行末にキャレットを置いて
    /// ブロックを展開する(ADR 0016)。展開したら true。mouseDown から分離してあるのはテストで座標を直接渡せるようにするため。
    @discardableResult
    func expandFrontMatter(atPoint point: NSPoint) -> Bool {
        guard let caret = engine.frontMatterCaretRange(atPoint: point) else { return false }
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        setSelectedRange(caret)
        return true
    }

    /// point(ビュー座標)が Live Preview のテーブルの表の上なら、そのセルの内容の末尾にキャレットを置いて
    /// ブロックを展開する(ADR 0019)。展開したら true。
    @discardableResult
    func expandTable(atPoint point: NSPoint) -> Bool {
        guard let caret = engine.tableCaretRange(atPoint: point) else { return false }
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        setSelectedRange(caret)
        return true
    }

    /// point(ビュー座標)が Live Preview のコードブロックの箱の上(コピーボタンの上を除く)なら、その点の文字の間に
    /// キャレットを置いてブロックを展開する(ADR 0020)。展開したら true。
    @discardableResult
    func expandCodeBlock(atPoint point: NSPoint) -> Bool {
        guard let caret = engine.codeBlockCaretRange(atPoint: point) else { return false }
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        setSelectedRange(caret)
        return true
    }

    /// point(ビュー座標)が Live Preview のコードブロックのコピーボタンの上なら、本文(フェンスとインデントを除く)を
    /// ペーストボードへコピーする。コピーしたら true(ブロックは展開しない)。
    @discardableResult
    func copyCodeBlock(atPoint point: NSPoint) -> Bool {
        guard let target = engine.codeBlockCopyTarget(atPoint: point) else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(target.text, forType: .string)
        engine.noteCodeBlockCopied(at: target.location)
        return true
    }

    /// point(ビュー座標)のクリックでチェックボックスをトグルする。トグルしたら true。
    /// mouseDown から分離してあるのはテストで座標を直接渡せるようにするため。
    func toggleCheckbox(atPoint point: NSPoint) -> Bool {
        let offset = characterIndexForInsertion(at: point)
        guard let command = engine.toggleCheckboxCommand(text: string as NSString, at: offset) else { return false }
        // 同長 1 文字の置換なので選択座標はずれない — 適用前の選択を復元する
        let selectionBefore = selectedRanges
        guard perform(command) else { return false }
        selectedRanges = selectionBefore
        return true
    }

    /// point(ビュー座標)の Cmd+クリックでリンクを開く。開いたら true。
    /// mouseDown から分離してあるのはテストで座標を直接渡せるようにするため。
    func openLink(atPoint point: NSPoint) -> Bool {
        guard linkOptions.opensOnCommandClick else { return false }
        // Link Preview のカード(ADR 0046): 隠れた URL の文字ではなくカードで当てる
        if let hit = engine.linkPreviewHit(atPoint: point) { return open(hit.target) }
        if let wiki = engine.wikiLinkReference(atPoint: point, characterIndex: characterIndexForInsertion(at: point)) {
            return onOpenWikiLink?(wiki) == true
        }
        guard let reference = linkReference(atScreenPoint: point),
            let url = LinkURLResolver.resolve(
                destination: reference.destination, baseURL: linkOptions.baseURL)
        else { return false }
        if onOpenLink?(url) == true { return true }
        NSWorkspace.shared.open(url)
        return true
    }

    // MARK: - 描かれたリンクのクリックとリンクのメニュー(Laperm ADR 0031)

    /// point(ビュー座標)のリンク(本文 / テーブルの格子 / Front Matter の表)。
    func linkHit(atPoint point: NSPoint) -> LinkHit? {
        engine.linkHit(atPoint: point, characterIndex: characterIndexForInsertion(at: point))
    }

    /// マウスボタンを押した(`down`)後、動かさずに離したら true。ドラッグになったら、そのイベントをキューの先頭へ戻して
    /// false(呼び出し側は通常の `mouseDown` に進み、NSTextView の選択の追跡がそのイベントから続ける)。
    private func releasesWithoutDragging(from down: NSEvent) -> Bool {
        guard let window else { return true }
        while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            if next.type == .leftMouseUp { return true }
            let dx = next.locationInWindow.x - down.locationInWindow.x
            let dy = next.locationInWindow.y - down.locationInWindow.y
            if dx * dx + dy * dy > 9 {
                NSApp.postEvent(next, atStart: true)
                return false
            }
        }
        return true
    }

    /// 描かれたリンクのクリック: 開く。開けなければその位置で編集を始める(表 / Front Matter ならクリックと同じセルの末尾 /
    /// Property の行末)。
    func activateRenderedLink(_ hit: LinkHit) {
        if !open(hit.target) { beginEditing(at: hit.editCaret) }
    }

    /// point(ビュー座標)が Live Preview で描かれたリンクの上なら開く。開いたら true。
    @discardableResult
    func openRenderedLink(atPoint point: NSPoint) -> Bool {
        guard linkOptions.opensRenderedLinksOnClick, let hit = linkHit(atPoint: point), hit.isRendered else { return false }
        return open(hit.target)
    }

    /// リンクを開く: Wiki Link はホスト(`onOpenWikiLink`)、URL は `onOpenLink`、無ければシステムで開く。
    @discardableResult
    func open(_ target: LinkHit.Target) -> Bool {
        switch target {
        case .wiki(let reference):
            return onOpenWikiLink?(reference) == true
        case .url(let destination):
            guard let url = LinkURLResolver.resolve(destination: destination, baseURL: linkOptions.baseURL) else { return false }
            if onOpenLink?(url) == true { return true }
            NSWorkspace.shared.open(url)
            return true
        }
    }

    /// リンクの文字列をペーストボードへ(URL は解決したもの、Wiki Link は記法そのもの)。
    @discardableResult
    func copyLink(_ target: LinkHit.Target) -> Bool {
        guard let text = engine.copyableText(for: target, baseURL: linkOptions.baseURL) else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return true
    }

    /// 「編集」: リンクの位置(表なら従来のクリックと同じ位置)にキャレットを置く。メニューを出している間に本文が
    /// 変わっていても文書の中に収める。
    func beginEditing(at caret: NSRange) {
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        setSelectedRange(NSRange(location: min(caret.location, (string as NSString).length), length: 0))
    }

    /// リンクの上の右クリックは、選択を動かさずにリンクのメニューを出す。NSTextView 標準の右クリック(`menu(for:)` を含む)は
    /// その位置の単語を選択してフォーカスも取るので、描かれたリンクの段落が編集状態(記号が見える)に切り替わってしまう。
    /// 標準の項目は位置に依らない既定のメニュー(今の選択に対する切り取り・コピーなど)から足す。
    public override func rightMouseDown(with event: NSEvent) {
        if popUpLinkMenu(for: event) { return }
        super.rightMouseDown(with: event)
    }

    /// event の位置がリンクの上ならリンクのメニューを出して true。
    private func popUpLinkMenu(for event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        guard let hit = linkHit(atPoint: point) else { return false }
        let standard = Self.defaultMenu?.copy() as? NSMenu
        NSMenu.popUpContextMenu(linkMenu(for: hit, appendingItemsOf: standard), with: event, for: self)
        return true
    }

    /// コンテキストメニュー(Control+クリックなど): リンクの上なら「リンクを開く / リンクをコピー / 編集」を標準の項目の上に足す。
    public override func menu(for event: NSEvent) -> NSMenu? {
        let base = super.menu(for: event)
        let point = convert(event.locationInWindow, from: nil)
        guard let hit = linkHit(atPoint: point) else { return base }
        return linkMenu(for: hit, appendingItemsOf: base)
    }

    /// リンクのメニュー。`base` の項目はその下に区切り線を挟んで続ける。
    func linkMenu(for hit: LinkHit, appendingItemsOf base: NSMenu?) -> NSMenu {
        let menu = NSMenu()
        // コピーする文字列はメニューを作った時点のもの(表示中に本文が変わっても、見て選んだリンクをコピーする)
        let copyText = engine.copyableText(for: hit.target, baseURL: linkOptions.baseURL)
        menu.addItem(LinkMenuItem(LinkMenuTitle.open) { [weak self] in self?.open(hit.target) })
        let copyItem = LinkMenuItem(LinkMenuTitle.copy) {
            guard let copyText else { return }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(copyText, forType: .string)
        }
        copyItem.representedObject = copyText  // テスト用: コピーする文字列(メニューを作った時点のもの)
        menu.addItem(copyItem)
        menu.addItem(LinkMenuItem(LinkMenuTitle.edit) { [weak self] in self?.beginEditing(at: hit.editCaret) })
        if let base, !base.items.isEmpty {
            menu.addItem(.separator())
            for item in base.items {
                base.removeItem(item)
                menu.addItem(item)
            }
        }
        return menu
    }

    /// point(ビュー座標)にオンスクリーンで実際に重なっているリンク参照を返す。
    /// `characterIndexForInsertion` は最寄りの文字へクランプするため、リンクを含む行の
    /// 末尾より右や次行の余白をクリック/ホバーしても、そのままではリンクにヒットしてしまう。
    /// エンジン側で実際の描画矩形と照合して除外する。
    private func linkReference(atScreenPoint point: NSPoint) -> LinkReference? {
        engine.linkReference(atPoint: point, characterIndex: characterIndexForInsertion(at: point))
    }

    /// 選択範囲(なければカーソル位置の単語)のボールド / イタリックを切り替える(EditingAssistant.toggleEmphasis)。
    /// IME 変換中と複数選択のときは何もしない。適用できたら true。
    @discardableResult
    public func toggleEmphasis(_ style: EmphasisStyle) -> Bool {
        let ranges = editorSelectedRanges
        guard !editorHasMarkedText, ranges.count == 1,
              let command = EditingAssistant.toggleEmphasis(
                text: editorText as NSString, selection: ranges[0], style: style)
        else { return false }
        return perform(command)
    }

    /// EditCommand を undo 対応の経路で適用する。
    /// shouldChangeText / didChangeText を通すことで NSTextView 標準の undo に乗り、
    /// 既存の NSTextStorageDelegate 経由で再ハイライトも自動で走る。
    /// 範囲が文書外のコマンドは適用せず false を返す。
    /// IME 変換中(`hasMarkedText()` が true)の呼び出しは変換セッションを乱す恐れがあるため避けること。
    @discardableResult
    public func perform(_ command: EditCommand) -> Bool {
        let length = (string as NSString).length
        guard command.replacementRange.location != NSNotFound,
            NSMaxRange(command.replacementRange) <= length
        else { return false }
        // 適用後の文書長で selectedRange を検証(範囲外だと NSTextView が例外を投げる)
        let newLength = length - command.replacementRange.length
            + (command.replacementString as NSString).length
        guard command.selectedRange.location != NSNotFound,
            NSMaxRange(command.selectedRange) <= newLength
        else { return false }
        // 純粋なカーソル移動(タイプオーバー)は置換なしで選択だけ動かす
        if command.replacementRange.length == 0, command.replacementString.isEmpty {
            setSelectedRange(command.selectedRange)
            return true
        }
        guard shouldChangeText(
                in: command.replacementRange, replacementString: command.replacementString),
            let textStorage else { return false }
        textStorage.replaceCharacters(
            in: command.replacementRange, with: command.replacementString)
        didChangeText()
        setSelectedRange(command.selectedRange)
        return true
    }
}

extension MarkdownTextView: MarkdownEditorHost {
    var editorContentStorage: NSTextContentStorage? { textContentStorage }
    var editorLayoutManager: NSTextLayoutManager? { textLayoutManager }
    var editorText: String { string }
    var editorHasMarkedText: Bool { hasMarkedText() }
    var editorTypingAttributes: [NSAttributedString.Key: Any] {
        get { typingAttributes }
        set { typingAttributes = newValue }
    }
    var editorTextContainerOrigin: CGPoint { textContainerOrigin }
    var editorLineFragmentPadding: CGFloat { textContainer?.lineFragmentPadding ?? 0 }

    func editorDidResync() {
        updateInsertionPointOverlay()
    }

    func editorTextDidChange() {
        // NSTextView は didChangeText でも解除するが、textStorage 直接編集の経路も同じ扱いにする
        clearLinkHover()
        // 打鍵以外の本文の変化(ペースト、Undo、プログラムからの置換)で一覧は閉じる
        if !isTypingEdit { completion.textDidChangeOutsideTyping() }
    }

    func editorNeedsViewportRelayout() {
        gutterView?.needsDisplay = true
        needsLayout = true
        if isPerformingLayout {
            // 幅の変化を layout() の中で受け取って作り直した場合、この needsLayout は layout() の終わりで下ろされ、
            // Note を開いた直後は他の契機が無いまま古いフラグメント(初期の極小幅で計測した Front Matter の表)が
            // 残る(Laperm で確認)。次のランループでビューポートを直接レイアウトし直す。
            RunLoop.main.perform { [weak self] in
                guard let self else { return }
                self.textLayoutManager?.textViewportLayoutController.layoutViewport()
                self.gutterView?.needsDisplay = true
                self.needsDisplay = true
            }
        }
    }

    var editorSelectedRanges: [NSRange] { selectedRanges.map(\.rangeValue) }

    func editorSelect(_ range: NSRange) {
        setSelectedRange(range)
    }
}
/// クロージャで動くメニュー項目(リンクのメニュー)。
final class LinkMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("LinkMenuItem does not support NSCoder")
    }

    @objc private func run() { handler() }
}
#endif
