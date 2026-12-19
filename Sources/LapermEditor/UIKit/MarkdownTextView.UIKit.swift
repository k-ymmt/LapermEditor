#if canImport(UIKit)
import UIKit
import LapermCore

/// TextKit2 ベースの Markdown エディタビュー(UIKit)。
/// 警告: このクラス(および利用側)は `layoutManager` プロパティに絶対にアクセスしないこと。
/// アクセスした瞬間に TextKit1 互換モードへフォールバックし、全機能が壊れる。
///
/// ハイライト・折畳・画像プレビューのロジックは AppKit 版と共有の
/// `MarkdownEditorEngine` にあり、このクラスは UIKit 固有の入力・描画・座標系を担う。
/// - 行番号ガターはサブビューとして可視領域にピン留めし、`textContainerInset.left` で
///   テキストを右へ逃がす(UIKit に NSRulerView 相当が無いため)。
/// - リンクは編集メニュー「リンクを開く」(editMenu(forTextIn:suggestedActions:) を delegate から
///   返す)と、ハードウェアキーボードの Cmd+タップで開く。iPad のポインタでは Cmd+ホバーで下線を出す。
/// - macOS 版の TextInputInterceptor / insertionPointStyle は提供しない。
@MainActor
public final class MarkdownTextView: UITextView {
    let engine: MarkdownEditorEngine
    private let gutter = LineNumberGutterView()
    private let imageOverlay = ImagePreviewOverlayView()
    private let frontMatterTableView = FrontMatterTableView()
    private var collectedFrontMatterEntry: FrontMatterTableEntry?
    private let tablePreviewOverlay = TablePreviewOverlayView()
    private var collectedTableEntries: [TablePreviewEntry] = []
    private let codeBlockPreviewOverlay = CodeBlockPreviewOverlayView()
    private var collectedCodeBlockEntries: [CodeBlockPreviewEntry] = []
    private let linkPreviewOverlay = LinkPreviewOverlayView()
    private var collectedLinkPreviewEntries: [LinkPreviewEntry] = []
    private let linkHoverOverlay = LinkHoverOverlayView()
    private var collectedLines: [GutterLine] = []
    private var collectedImageEntries: [ImagePreviewOverlayEntry] = []
    private var lastImageContainerWidth: CGFloat = 0
    private var hoveredLinkRange: NSRange?
    private var lastHoverPoint: CGPoint?
    private var commandKeyHeld = false
    private let tapDelegate = EditorTapGestureDelegate()
    private let linkLongPressDelegate = LinkLongPressGestureDelegate()
    private let linkMenuDelegate = LinkEditMenuDelegate()
    private lazy var linkMenuInteraction = UIEditMenuInteraction(delegate: linkMenuDelegate)
    private let dropDelegate = EditorTextDropDelegate()

    /// Embed(Laperm ADR 0045)の保存先。設定されていれば、画像のペースト / ドロップ(iPad)とホストの `embedImages` が画像を
    /// ここに保存し、返った相対パスの `![](…)` をキャレット(ドロップなら落とした位置)に挿入する。nil(既定)なら画像の
    /// ペースト / ドロップは UITextView のまま(受け付けない)。weak 保持なので利用側が持つ。
    public weak var attachmentStore: (any AttachmentStore)?

    /// ホスト独自のペーストボードの型のドロップを文字列にして挿入する(Laperm のサイドバーの行、ADR 0045)。
    public var droppedItemHandler: DroppedItemHandler?

    /// テスト用: 共有エンジンのコンポーネントへの近道
    var markdownHighlighter: Highlighter { engine.highlighter }
    var imagePreviewController: ImagePreviewController { engine.imagePreviewController }
    var foldingController: FoldingController { engine.foldingController }
    /// テスト用: ガター(サブビュー)
    var gutterView: LineNumberGutterView { gutter }
    /// テスト用: 現在ホバー中のリンクレンジ。
    var debugHoveredLinkRange: NSRange? { hoveredLinkRange }
    /// テスト用: ホバー下線オーバーレイに設定されている矩形群(テキストビュー座標)。
    var debugLinkHoverUnderlineRects: [CGRect] {
        linkHoverOverlay.underlineRects.map { $0.offsetBy(dx: bounds.minX, dy: bounds.minY) }
    }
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

    public var theme: MarkdownTheme {
        get { engine.theme }
        set {
            engine.theme = newValue
            backgroundColor = newValue.backgroundColor
            font = newValue.bodyFont
            textColor = newValue.bodyColor
            engine.applyThemeChange()
            updateTextInsets()
        }
    }

    /// 行番号ガターの表示(デフォルト true)。
    public var showsLineNumbers: Bool = true {
        didSet {
            guard showsLineNumbers != oldValue else { return }
            updateTextInsets()
            // 広いビューでは余白がガターを覆うので inset が変わらず、レイアウトが走らない。ガターの
            // 幅(0 ↔ 44)と、非表示中は集めていない行情報を次のレイアウトで取り直す。
            gutterNeedsViewportRefresh = true
            setNeedsLayout()
        }
    }

    /// 次の `layoutSubviews` でビューポートのレイアウトをやり直してガターの行情報を集め直す。
    private var gutterNeedsViewportRefresh = false

    /// 本文の左右余白(デフォルトは余白なし)。ガターの幅は左余白に含まれる。
    public var margins: EditorMargins = .none {
        didSet {
            guard margins != oldValue else { return }
            updateTextInsets()
        }
    }

    /// 本文の上に置くヘッダ(サブビュー)。スクロールの内容に含まれ、本文と一緒にスクロールする。本文は
    /// `headerHeight` だけ下から始まり(`textContainerInset.top`)、ヘッダはテキストコンテナと同じ左右位置
    /// (余白 + lineFragmentPadding)に `layoutSubviews` で置かれる。ヘッダの上のタッチはテキストビュー自身の
    /// ジェスチャ(キャレット移動・編集用タップ)に渡さず、スクロールのパンだけ通す。
    public var headerView: UIView? {
        didSet {
            guard headerView !== oldValue else { return }
            // ビューを直接差し替えたら、そのビューを持っていたコントローラも外す(親の children に残さない)。
            // `headerViewController` の didSet からの変更では、そちらが親子関係を扱う。
            if !isUpdatingHeaderViewController, let controller = headerViewController, controller.view !== headerView {
                headerViewController = nil
            }
            if oldValue == nil, headerView != nil {
                topInsetWithoutHeader = textContainerInset.top
            }
            oldValue?.removeFromSuperview()
            if let headerView { addSubview(headerView) }
            if headerView == nil {
                // 外したら、ヘッダを付ける前の上余白(利用側が設定した値か UITextView の既定値)に戻す。
                var inset = textContainerInset
                inset.top = topInsetWithoutHeader
                if inset != textContainerInset { textContainerInset = inset }
            }
            updateTextInsets()
            setNeedsLayout()
        }
    }

    /// ヘッダの高さ(`headerView` が無ければ使われない)。中身の計測から(ヘッダ自身のレイアウトの中で)変わることも
    /// あるので、frame はその場で合わせる。
    public var headerHeight: CGFloat = 0 {
        didSet {
            guard headerHeight != oldValue else { return }
            updateTextInsets()
            layoutHeader()
            setNeedsLayout()
        }
    }

    /// ヘッダをビューコントローラ(`UIHostingController` など)として載せる。その view が `headerView` になり、
    /// テキストビューがウィンドウに付いている間だけ最寄りのビューコントローラの子にする(外れたら親から外す)。SwiftUI の `@FocusState`
    /// (テキストフィールドのキーボード)はビューコントローラ階層につながっていないと効かない。
    public var headerViewController: UIViewController? {
        didSet {
            guard headerViewController !== oldValue else { return }
            isUpdatingHeaderViewController = true
            defer { isUpdatingHeaderViewController = false }
            // 撤去は willMove(nil) → view を外す → removeFromParent、設置は addChild → view を足す → didMove の順
            // (UIKit のコンテナの契約)。
            if let oldValue {
                if oldValue.parent != nil { oldValue.willMove(toParent: nil) }
                if headerView === oldValue.view { headerView = nil }
                if oldValue.parent != nil { oldValue.removeFromParent() }
            }
            guard let controller = headerViewController else { return }
            if window != nil, let parent = nearestViewController {
                parent.addChild(controller)
                headerView = controller.view
                controller.didMove(toParent: parent)
            } else {
                headerView = controller.view
            }
        }
    }

    /// ヘッダを付ける前の本文の上余白(利用側が設定した値か UITextView の既定値)。外したときに戻す。
    private var topInsetWithoutHeader: CGFloat = 8
    /// `headerViewController` の didSet が `headerView` を変えている間(そちらが親子関係を扱う)。
    private var isUpdatingHeaderViewController = false

    /// 編集支援機能の設定(デフォルト全 ON)
    public var editingOptions = EditingOptions()

    /// リンク操作の設定。`opensOnCommandClick` は iOS では「リンクを開く操作全体
    /// (長押しメニュー・Cmd+タップ・Cmd+ホバー下線)」の有効/無効として扱う。
    public var linkOptions = LinkOptions()

    /// リンクを開く前のフック。true を返すと消費し、デフォルト動作
    /// (UIApplication.shared.open)を行わない。
    public var onOpenLink: ((URL) -> Bool)?

    /// Wiki Link(`[[Note]]`)を開く操作(Cmd+タップ、長押しメニュー)のフック。エディタは解決先を知らないので、
    /// URL ではなく記法の内容(タイトル / パス、見出し、Alias)を渡す。無ければ何もしない(デフォルト動作は無い)。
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

    /// Completion の状態(きっかけ、一覧、キー操作)。見せ方は `completionList`(キーボードアクセサリの段)がホスト側で読む。
    let completion = CompletionController()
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

    /// Completion List の状態の公開先(ホストが作り、キーボードアクセサリの段が読む)。タップでの確定(`choose`)もここから届く。
    public var completionList: CompletionListState? {
        get { completion.listState }
        set { completion.listState = newValue }
    }

    /// 一覧の確定(段のタップ、ハードウェアキーボードの Return / Tab)。IME の変換中なら未確定の文字を確定させてから、候補で置き換える。
    @discardableResult
    func commitCompletion(_ item: CompletionItem? = nil) -> Bool {
        guard completion.session != nil else { return false }
        if markedTextRange != nil { unmarkText() }
        guard let command = completion.commitCommand(for: item, in: text as NSString) else { return false }
        return perform(command)
    }

    /// 打鍵の後の判定(一覧を開く / 更新する / 閉じる)。先に保留のハイライトを流して計画を今の本文に合わせる(次のランループで
    /// どのみち走る仕事。変換中と大きな文書では合わず、検出が文字でも読む)。
    private func noteTypingForCompletion() {
        guard completion.options.isEnabled, completion.provider != nil else { return }
        let planIsCurrent = engine.highlightNow()
        let marked = markedTextRange.map { range in
            NSRange(location: offset(from: beginningOfDocument, to: range.start), length: offset(from: range.start, to: range.end))
        }
        completion.noteTyping(
            text: text as NSString, caret: selectedRange, markedRange: marked, plan: engine.highlighter.currentPlan, planIsCurrent: planIsCurrent)
    }

    @objc private func completionMoveUp(_ sender: Any?) { completion.moveSelection(by: -1) }
    @objc private func completionMoveDown(_ sender: Any?) { completion.moveSelection(by: 1) }
    @objc private func completionCommit(_ sender: Any?) { commitCompletion() }
    @objc private func completionDismiss(_ sender: Any?) { completion.dismiss() }

    /// ハードウェアキーボード(iPad)で一覧が開いているときのキー: ↑↓ / Return / Tab / Esc(macOS と同じ)。IME の変換中は IME に任せる。
    private var completionKeyCommands: [UIKeyCommand] {
        guard completion.session != nil, markedTextRange == nil else { return [] }
        let commands = [
            UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(completionMoveUp(_:))),
            UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(completionMoveDown(_:))),
            UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(completionCommit(_:))),
            UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(completionCommit(_:))),
            UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(completionDismiss(_:))),
        ]
        for command in commands { command.wantsPriorityOverSystemBehavior = true }
        return commands
    }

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
        let clamped = Self.clamp(range, toLength: (text as NSString).length)
        engine.unfoldAll(intersecting: clamped)
        selectedRange = clamped
        scrollRangeToVisible(clamped)
    }

    /// Find ナビゲータを出す(Laperm ADR 0052)。`replace` なら置換欄も(置換はシステムが `isEditable` を見て受け付ける)。
    /// キーボードを出していなくても開ける(ナビゲータが自分の入力欄を持つ)。ウィンドウに載っていなければ何も起きない。
    public func showFind(replace: Bool) {
        findInteraction?.presentFindNavigator(showingReplace: replace)
    }

    static func clamp(_ range: NSRange, toLength length: Int) -> NSRange {
        let location = max(0, min(range.location, length))
        let end = max(location, min(NSMaxRange(range), length))
        return NSRange(location: location, length: end - location)
    }

    // MARK: - 初期化

    public convenience init(theme: MarkdownTheme = .default) {
        let contentStorage = NSTextContentStorage()
        let layoutManager = NSTextLayoutManager()
        contentStorage.addTextLayoutManager(layoutManager)
        // 高さは 1e7 にする(AppKit 版と同じ理由: 小さい高さは TextKit2 の
        // ビューポート遅延レイアウトを無効化して全段落をレイアウトさせる)。
        let container = NSTextContainer(size: CGSize(width: 0, height: 10_000_000))
        container.widthTracksTextView = true
        layoutManager.textContainer = container
        self.init(frame: .zero, textContainer: container, theme: theme)
    }

    init(frame: CGRect, textContainer container: NSTextContainer?, theme: MarkdownTheme) {
        self.engine = MarkdownEditorEngine(theme: theme)
        super.init(frame: frame, textContainer: container)
        configure()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("MarkdownTextView does not support NSCoder")
    }

    private func configure() {
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        font = engine.theme.bodyFont
        textColor = engine.theme.bodyColor
        backgroundColor = engine.theme.backgroundColor
        alwaysBounceVertical = true
        // Find(Laperm ADR 0052): システムの Find ナビゲータ(ハードウェアキーボードの ⌘F もこれが受ける)。探す対象は
        // ストレージの生の Markdown。一致へ移る選択は `selectedTextRange` を通るので、折畳中の本文の一致はそこで展開される。
        isFindInteractionEnabled = true

        engine.host = self
        if let contentStorage = textContentStorage, let layoutManager = textLayoutManager {
            engine.attach(contentStorage: contentStorage, layoutManager: layoutManager)
        }

        gutter.onToggleFold = { [weak self] headingLocation in
            self?.toggleFold(at: headingLocation)
        }
        addSubview(gutter)
        addSubview(imageOverlay)
        addSubview(frontMatterTableView)
        addSubview(tablePreviewOverlay)
        addSubview(codeBlockPreviewOverlay)
        addSubview(linkPreviewOverlay)
        updateTextInsets()

        // 注意: delegate はビュー自身にしない。UIScrollView は panGestureRecognizer の delegate を
        // 自分自身にしているため、ビューを UIGestureRecognizerDelegate に準拠させると
        // shouldReceive(touch:) がパンにも適用されてスクロールできなくなる(実機検証で確認)。
        dropDelegate.owner = self
        textDropDelegate = dropDelegate
        tapDelegate.owner = self
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleEditorTap(_:)))
        tap.delegate = tapDelegate
        addGestureRecognizer(tap)

        // リンクの長押し: 「リンクを開く / リンクをコピー / 編集」のメニュー(ADR 0031)。リンクの上のタッチだけ受け取り、
        // UITextView 標準の長押し(ルーペ・選択)を待たせる。リンクの上のタップは長押しが失敗してから成立させる。
        linkLongPressDelegate.owner = self
        linkMenuDelegate.owner = self
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLinkLongPress(_:)))
        longPress.minimumPressDuration = 0.4
        longPress.delegate = linkLongPressDelegate
        addGestureRecognizer(longPress)
        tap.require(toFail: longPress)
        addInteraction(linkMenuInteraction)

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        addGestureRecognizer(hover)

        // selector 版は dealloc 時に自動で解除されるので deinit 不要。
        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(keyboardWillChangeFrame(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        center.addObserver(
            self, selector: #selector(keyboardWillHide(_:)),
            name: UIResponder.keyboardWillHideNotification, object: nil)
        engine.editorFocusDidChange(isFirstResponder)
        completion.commit = { [weak self] item in self?.commitCompletion(item) }
    }

    // MARK: - フォーカス(Live Preview)

    /// first responder の変化をエンジンへ流す。Live Preview はフォーカスを失う(キーボードを閉じる)と
    /// 全行のマーカーを隠し(閲覧表示)、戻るとキャレットの行を見せる。
    public override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        engine.editorFocusDidChange(isFirstResponder)
        return became
    }

    public override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        engine.editorFocusDidChange(isFirstResponder)
        if resigned { completion.close() }
        return resigned
    }

    // MARK: - キーボード回避

    /// キーボード(`inputAccessoryView` を含む)に隠れる分だけ `contentInset.bottom` と
    /// スクロールインジケータの余白を増やす。利用側が設定した余白には足し引きするだけで上書きしない。
    /// SwiftUI 側は `.ignoresSafeArea(.keyboard)` でビューを縮めさせないことで、本文がアクセサリの下まで
    /// 伸び、ガラス越しに本文が見える。対象はビューの下端を覆うドックされたキーボードだけで、
    /// iPad の浮動・分割キーボードは無視する。`false` にするとキーボード分の余白を外して何もしない
    /// (利用側が自前で回避するとき)。
    public var adjustsContentInsetForKeyboard = true {
        didSet {
            guard oldValue != adjustsContentInsetForKeyboard else { return }
            if adjustsContentInsetForKeyboard {
                updateKeyboardInset()
            } else {
                applyKeyboardInset(0, animationDuration: 0, curve: 0)
            }
        }
    }

    /// 画面ごとの直近のキーボード終了フレーム(スクリーン座標)。キーボードが出たまま作られたビュー
    /// (Note の切り替えなど)が、ウィンドウに付いた時点で追いつくための共有キャッシュ。
    /// iOS 16.1 以降、通知の `object` はキーボードが出ている `UIScreen`。
    private static var keyboardFramesByScreen: [ObjectIdentifier: CGRect] = [:]
    /// このビューが最後に受けたキーボード終了フレーム(スクリーン座標)と、その画面。
    /// 回転などでレイアウトが変わったときの再計算用。画面が nil なら通知に画面情報がなかった。
    private var keyboardFrameOnScreen: CGRect?
    private weak var keyboardScreen: UIScreen?
    /// 今かけているキーボード分の下余白(テスト用に読める)。
    private(set) var keyboardInset: CGFloat = 0

    @objc private func keyboardWillChangeFrame(_ notification: Notification) {
        guard let frame = (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
        else { return }
        let screen = notification.object as? UIScreen
        if let screen { Self.keyboardFramesByScreen[ObjectIdentifier(screen)] = frame }
        guard isKeyboardNotificationForThisScreen(screen) else { return }
        keyboardFrameOnScreen = frame
        keyboardScreen = screen
        updateKeyboardInset(animationDuration: Self.animationDuration(of: notification), curve: Self.animationCurve(of: notification))
    }

    @objc private func keyboardWillHide(_ notification: Notification) {
        let screen = notification.object as? UIScreen
        if let screen { Self.keyboardFramesByScreen[ObjectIdentifier(screen)] = nil }
        guard isKeyboardNotificationForThisScreen(screen) else { return }
        keyboardFrameOnScreen = nil
        keyboardScreen = nil
        applyKeyboardInset(0, animationDuration: Self.animationDuration(of: notification), curve: Self.animationCurve(of: notification))
    }

    /// 別画面(外部ディスプレイ)のキーボードの通知は無視する。画面が分からない通知、
    /// ウィンドウにまだ付いていないビューは受け入れて、レイアウト時に画面を照合する。
    private func isKeyboardNotificationForThisScreen(_ screen: UIScreen?) -> Bool {
        guard let screen, let window else { return true }
        return screen === Self.screen(of: window)
    }

    /// ウィンドウの画面。シーン経由で取る(画面が複数あるとき、`window.screen` よりシーンがつながる画面が確か)。
    /// シーンの無いウィンドウ(テスト)は `window.screen`。
    private static func screen(of window: UIWindow) -> UIScreen { window.windowScene?.screen ?? window.screen }

    private static func animationDuration(of notification: Notification) -> Double {
        notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0
    }

    private static func animationCurve(of notification: Notification) -> Int {
        notification.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? Int ?? 0
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        // ウィンドウから外れると first responder でなくなる(resign を経ない)ので突き合わせる
        engine.editorFocusDidChange(isFirstResponder)
        // ウィンドウから外れたら親からも外す(親の children に残ると、Note を切り替えるたびにホストが漏れる)。
        if window == nil { detachHeaderViewController(headerViewController) } else { attachHeaderViewControllerIfNeeded() }
        guard let window else { return }
        let windowScreen = Self.screen(of: window)
        // キーボードが出たまま作られた / 付け替えられたビューは画面のキャッシュに追いつく。
        // キャッシュがなければ(キーボードが出ていない)、別画面で受けたフレームは捨てる。
        if let cached = Self.keyboardFramesByScreen[ObjectIdentifier(windowScreen)] {
            keyboardFrameOnScreen = cached
            keyboardScreen = windowScreen
        } else if let keyboardScreen, keyboardScreen !== windowScreen {
            keyboardFrameOnScreen = nil
            self.keyboardScreen = nil
        }
        setNeedsLayout()
    }

    /// 直近のキーボードフレームから下余白を計算し直して適用する(ウィンドウ外なら何もしない)。
    private func updateKeyboardInset(animationDuration: Double = 0, curve: Int = 0) {
        guard adjustsContentInsetForKeyboard, let window else { return }
        let windowScreen = Self.screen(of: window)
        guard let keyboardFrameOnScreen, keyboardScreen == nil || keyboardScreen === windowScreen else {
            applyKeyboardInset(0, animationDuration: animationDuration, curve: curve)
            return
        }
        // 通知が告げた画面(`notification.object`)の座標系から変換する。画面の分からなかった通知はウィンドウの画面。
        let keyboardFrame = convert(keyboardFrameOnScreen, from: (keyboardScreen ?? windowScreen).coordinateSpace)
        let inset = Self.keyboardBottomInset(
            bounds: bounds, keyboardFrame: keyboardFrame, safeAreaBottom: safeAreaBottomAlreadyInset)
        applyKeyboardInset(inset, animationDuration: animationDuration, curve: curve)
    }

    /// adjustedContentInset に既に足されている safe area の下端(behavior が .never のときは 0)。
    private var safeAreaBottomAlreadyInset: CGFloat {
        contentInsetAdjustmentBehavior == .never ? 0 : safeAreaInsets.bottom
    }

    /// ビューの下端がキーボードに隠れる高さ(ビュー座標。bounds.origin = contentOffset なので
    /// スクロール量には依存しない)。safe area 分は既に余白に入っているので差し引く。
    /// ビューの下端を覆っていないキーボード(浮動・分割、横に外れている、下端より下)は 0:
    /// 浮動キーボードの下の空き領域まで余白にすると、本文が不要に押し上げられる。
    static func keyboardBottomInset(bounds: CGRect, keyboardFrame: CGRect, safeAreaBottom: CGFloat) -> CGFloat {
        guard keyboardFrame.minX < bounds.maxX, keyboardFrame.maxX > bounds.minX,
            keyboardFrame.minY < bounds.maxY, keyboardFrame.maxY >= bounds.maxY
        else { return 0 }
        return max(0, bounds.maxY - max(bounds.minY, keyboardFrame.minY) - safeAreaBottom)
    }

    private func applyKeyboardInset(_ inset: CGFloat, animationDuration: Double, curve: Int) {
        let delta = inset - keyboardInset
        guard delta != 0 else { return }
        // 余白が増えてキャレットが隠れるときだけ追従する。見えているキャレットや、候補バーの出入りで
        // 高さが少し変わっただけのときに読んでいる位置を動かさない。指で動かしている最中も触らない。
        let revealsCaret = delta > 0 && isFirstResponder && !isTracking && !isDragging && !isDecelerating
            && caretIsHidden(byBottomInset: inset)
        // 追従のスクロールは余白と同じアニメーションブロックで contentOffset を動かす。
        // `scrollRangeToVisible` は UITextView 独自の長さ・カーブで、タイマー駆動の毎フレーム更新
        // (そのたびに layoutSubviews とビューポートのレイアウト)になるので、キーボードより遅れて
        // カクつく。ブロック内の代入は bounds の変更として Core Animation が補間するので、
        // キーボードと同じカーブで一体に動き、レイアウトは最終位置で一度だけ走る。
        var targetOffset = revealsCaret ? contentOffsetRevealingCaret(bottomInset: inset) : nil
        keyboardInset = inset
        // 一画面より遠いキャレット(復元された選択が画面外にあるなど)へはアニメーションせずに移る:
        // 通過範囲をビューポートに足すと文書の大半を同期レイアウトすることになる。
        if let target = targetOffset, animationDuration > 0, abs(target.y - bounds.minY) > bounds.height {
            UIView.performWithoutAnimation { contentOffset = target }
            targetOffset = nil
        }
        let apply = {
            self.contentInset.bottom += delta
            self.verticalScrollIndicatorInsets.bottom += delta
            if let targetOffset { self.contentOffset = targetOffset }
        }
        guard animationDuration > 0 else {
            apply()
            return
        }
        // 補間中のフレームは最終位置のビューポートしかレイアウトされていないので、通過する範囲
        // (開始時の bounds)を終わるまでビューポート(とガター)に足しておく。でないと出発側が
        // 一瞬白く抜ける。完了ハンドラで外すが、描画されないウィンドウ(テストホストなど)では
        // 呼ばれないので期限も持たせる。
        let traversal: Int? = targetOffset.map { _ in
            keyboardScrollTraversal = (
                bounds: (keyboardScrollTraversedBounds ?? bounds).union(bounds),
                until: CACurrentMediaTime() + animationDuration + 0.1)
            keyboardScrollTraversalGeneration += 1
            gutterNeedsViewportRefresh = true
            return keyboardScrollTraversalGeneration
        }
        // 通知のカーブは UIViewAnimationCurve の生値(キーボードは非公開の 7)。外側のアニメーション
        // ブロックの中で通知を処理しても、キーボードの長さとカーブで動かす。
        let options = UIView.AnimationOptions(rawValue: UInt(curve) << 16)
        UIView.animate(
            withDuration: animationDuration, delay: 0,
            options: [
                options, .beginFromCurrentState, .allowUserInteraction,
                .overrideInheritedDuration, .overrideInheritedCurve,
            ], animations: apply
        ) { [weak self] _ in
            guard let self, let traversal, traversal == keyboardScrollTraversalGeneration else { return }
            keyboardScrollTraversal = nil
            // ビューポートとガターを可視領域に戻す
            gutterNeedsViewportRefresh = true
            setNeedsLayout()
        }
    }

    private var keyboardScrollTraversal: (bounds: CGRect, until: CFTimeInterval)?
    private var keyboardScrollTraversalGeneration = 0

    /// キーボード追従のスクロールアニメーションが通過する範囲(ビュー座標)。アニメーション中だけ非 nil。
    var keyboardScrollTraversedBounds: CGRect? {
        guard let keyboardScrollTraversal, CACurrentMediaTime() < keyboardScrollTraversal.until else { return nil }
        return keyboardScrollTraversal.bounds
    }

    /// ビューポート(可視領域 + overdraw)。キーボード追従のアニメーション中は通過範囲も含める。
    public override func viewportBounds(for textViewportLayoutController: NSTextViewportLayoutController) -> CGRect {
        let viewport = super.viewportBounds(for: textViewportLayoutController)
        guard let traversed = keyboardScrollTraversedBounds else { return viewport }
        return viewport.union(traversed)
    }

    /// キーボード分の下余白を `inset` にしたあとの adjustedContentInset.bottom(ホストの余白 + safe area
    /// + キーボード)。`keyboardInset` を更新する前に呼ぶこと。
    private func adjustedBottomInset(afterKeyboardInset inset: CGFloat) -> CGFloat {
        adjustedContentInset.bottom - keyboardInset + inset
    }

    /// キャレットが、キーボード分の下余白を `inset` にしたあとの可視領域(ホストの余白と safe area も
    /// 除いた領域)からはみ出すか。
    func caretIsHidden(byBottomInset inset: CGFloat) -> Bool {
        guard let end = selectedTextRange?.end else { return false }
        let caret = caretRect(for: end)
        return caret.maxY > bounds.maxY - adjustedBottomInset(afterKeyboardInset: inset)
    }

    /// キーボード分の下余白を `inset` にしたあとキャレットが見える contentOffset(キャレットがなければ
    /// nil)。今の bounds(= contentOffset)と余白変更後のコンテンツの端から計算するので、
    /// アニメーションブロックの中で余白と一緒に設定できる。`keyboardInset` を更新する前に呼ぶこと。
    func contentOffsetRevealingCaret(bottomInset inset: CGFloat) -> CGPoint? {
        guard let end = selectedTextRange?.end else { return nil }
        let caret = caretRect(for: end)
        let bottom = adjustedBottomInset(afterKeyboardInset: inset)
        let y = Self.contentOffsetY(
            revealing: caret, bounds: bounds, bottomInset: bottom, contentHeight: contentSize.height,
            adjustedInsets: (top: adjustedContentInset.top, bottom: bottom))
        return CGPoint(x: contentOffset.x, y: y)
    }

    /// キャレット(ビュー座標)の下に 1 行分の余裕を取って、可視領域の下端(`bounds.maxY - bottomInset`)
    /// より上に収める contentOffset.y。上へは動かさず、コンテンツの端(`adjustedInsets` は余白変更後の
    /// adjustedContentInset)を越えて空白を見せない。
    static func contentOffsetY(
        revealing caret: CGRect, bounds: CGRect, bottomInset: CGFloat, contentHeight: CGFloat,
        adjustedInsets: (top: CGFloat, bottom: CGFloat)
    ) -> CGFloat {
        let visibleBottom = bounds.maxY - bottomInset
        let overshoot = caret.maxY + caret.height - visibleBottom
        guard overshoot > 0 else { return bounds.minY }
        let minY = -adjustedInsets.top
        let maxY = max(minY, contentHeight + adjustedInsets.bottom - bounds.height)
        return min(max(bounds.minY + overshoot, minY), maxY)
    }

    /// TextKit2 のコンテンツストレージ(UITextView は AppKit と違い直接公開していない)
    var textContentStorage: NSTextContentStorage? {
        textLayoutManager?.textContentManager as? NSTextContentStorage
    }

    /// 全文を再ハイライトする。`text` をプログラムで差し替えた後に呼ぶこと。
    public func highlightAll() { engine.highlightAll() }

    /// 保留中の編集を即時処理する(テストの継ぎ目)。
    func highlightNow() { engine.highlightNow() }
    func scheduleHighlight() { engine.scheduleHighlight() }

    // MARK: - 選択変更の監視

    /// キャレットが折畳の隠し領域に入ったら自動展開する。
    /// `delegate` は利用側(SwiftUI の Coordinator 等)のものなので横取りせず、
    /// selectedRange / selectedTextRange の didSet で拾う(プログラムからの設定・UITextInput 経由の
    /// ユーザー操作の両方がここを通る)。編集による解除は MarkdownEditorHost.editorTextDidChange で行う。
    public override var selectedRange: NSRange {
        didSet { selectionDidChange() }
    }

    public override var selectedTextRange: UITextRange? {
        didSet { selectionDidChange() }
    }

    private func selectionDidChange() {
        engine.autoExpandFolds(atSelectedRanges: [selectedRange])
        engine.selectionDidChangeForLivePreview()
        engine.refreshTypingAttributes()
        if !isTypingEdit {
            completion.caretDidMove(text: text as NSString, caret: selectedRange, plan: engine.highlighter.currentPlan)
        }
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
    public override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        isTypingEdit = true
        defer {
            isTypingEdit = false
            noteTypingForCompletion()
        }
        super.setMarkedText(markedText, selectedRange: selectedRange)
    }

    // MARK: - レイアウト

    /// プレビューが使える幅 = テキストコンテナの実効幅(lineFragmentPadding を除く)
    var imageContainerWidth: CGFloat {
        let container = textContainer
        return max(0, container.size.width - container.lineFragmentPadding * 2)
    }

    private var gutterWidth: CGFloat { showsLineNumbers ? LineNumberGutterView.width : 0 }

    /// 本文を置ける幅: ビューの幅から、バーが覆う左右(`adjustedContentInset`)を除く。ホストがビューを safe area の
    /// 外(バーの下)まで広げて `contentInsetAdjustmentBehavior = .always` にすると左右にも付く。UITextView は
    /// テキストコンテナの幅をこの幅から決めるので、余白も同じ幅で計算する(ビューの幅で中央寄せすると本文が狭くなる)。
    private var unobscuredWidth: CGFloat {
        max(0, bounds.width - adjustedContentInset.left - adjustedContentInset.right)
    }

    /// バーが出入りすると本文を置ける幅が変わるので、余白を決め直す。
    public override func adjustedContentInsetDidChange() {
        super.adjustedContentInsetDidChange()
        setNeedsLayout()
    }

    /// ガターの表示と `margins` から左右の `textContainerInset` を、ヘッダがあればその高さから上の inset を決める
    /// (ヘッダが無ければ上下は触らない: 利用側が設定した上余白を保つ)。
    /// 中央寄せはビュー幅に依るので、幅が変わる `layoutSubviews` からも呼ぶ。値が同じなら何もしない
    /// (inset の変更はレイアウトを無効化するので、layoutSubviews からの再入で無限にならないように)。
    private func updateTextInsets() {
        gutter.isHidden = !showsLineNumbers
        let insets = margins.horizontalInsets(
            viewWidth: unobscuredWidth, gutterWidth: gutterWidth, fontSize: engine.theme.bodyFont.pointSize)
        var inset = textContainerInset
        inset.left = insets.leading
        inset.right = insets.trailing
        if headerView != nil {
            inset.top = headerHeight.isFinite ? max(0, headerHeight) : 0
        }
        if inset != textContainerInset {
            textContainerInset = inset
            setNeedsLayout()
        }
    }

    public override func layoutSubviews() {
        // UITextView はこのパスでテキストコンテナの幅を inset から決めるので、その前に余白を確定する。
        updateTextInsets()
        super.layoutSubviews()
        // サブビューはコンテンツ座標に置かれるため、可視領域 = bounds(origin は contentOffset)。
        // ガターと下線オーバーレイは描画バッキングを持つので可視領域にピン留めし、
        // 画像オーバーレイは描画しない(子ビューだけ)のでコンテンツ全体に広げる。
        // キーボード追従のアニメーション中は通過範囲まで広げてコンテンツと一緒に動かす(ピン留めの
        // フレームは最終位置に置かれるので、途中のフレームで出発側の行番号が欠け、数字が本文とずれる)。
        let gutterRange = keyboardScrollTraversedBounds.map { bounds.union($0) } ?? bounds
        // 左のバーの下ではなく、本文を置ける幅の左端に置く(サブビューはコンテンツ座標)。
        gutter.frame = CGRect(
            x: bounds.minX + adjustedContentInset.left, y: gutterRange.minY, width: gutterWidth, height: gutterRange.height)
        gutter.contentOffsetY = gutterRange.minY
        layoutHeader()
        if gutterNeedsViewportRefresh {
            gutterNeedsViewportRefresh = false
            textLayoutManager?.textViewportLayoutController.layoutViewport()
        }
        imageOverlay.frame = CGRect(
            x: 0, y: 0, width: bounds.width, height: max(contentSize.height, bounds.height))
        tablePreviewOverlay.frame = imageOverlay.frame
        codeBlockPreviewOverlay.frame = imageOverlay.frame
        linkPreviewOverlay.frame = imageOverlay.frame
        updateLinkHoverOverlay()
        if imageContainerWidth != lastImageContainerWidth {
            lastImageContainerWidth = imageContainerWidth
            engine.imageContainerWidthDidChange()
        }
        // 回転やウィンドウの付け替えでキーボードとの重なりが変わる(値が同じなら何もしない)。
        if keyboardFrameOnScreen != nil { updateKeyboardInset() }
    }

    /// 応答チェーン上の最寄りのビューコントローラ。
    private var nearestViewController: UIViewController? {
        var responder: UIResponder? = next
        while let current = responder {
            if let controller = current as? UIViewController { return controller }
            responder = current.next
        }
        return nil
    }

    /// ウィンドウに付いていれば `headerViewController` を最寄りのビューコントローラの子にする(既に子なら何もしない)。
    /// 親が変わっていたら付け直す。view は既にサブビューなので、addChild → didMove の順になる。
    private func attachHeaderViewControllerIfNeeded() {
        guard let headerViewController, window != nil, let parent = nearestViewController,
              headerViewController.parent !== parent
        else { return }
        if headerViewController.parent != nil { detachHeaderViewController(headerViewController) }
        parent.addChild(headerViewController)
        headerViewController.didMove(toParent: parent)
    }

    /// 親から外す(view はそのまま: ウィンドウから外れたときの一時的な撤去なので、ヘッダとしての表示は保つ)。
    private func detachHeaderViewController(_ controller: UIViewController?) {
        guard let controller, controller.parent != nil else { return }
        controller.willMove(toParent: nil)
        controller.removeFromParent()
    }

    /// ヘッダをテキストコンテナの左右位置に合わせてコンテンツの上端に置く(サブビューはコンテンツ座標)。
    private func layoutHeader() {
        guard let headerView else { return }
        let padding = textContainer.lineFragmentPadding
        let x = textContainerInset.left + padding
        let width = max(0, unobscuredWidth - x - textContainerInset.right - padding)
        let frame = CGRect(x: x, y: 0, width: width, height: textContainerInset.top)
        if headerView.frame != frame { headerView.frame = frame }
    }

    /// ヘッダの上ではテキストビュー自身のジェスチャ(UITextView のキャレット移動・編集用タップ・ホバー)を
    /// 始めない。ヘッダの中身(ボタン・テキストフィールド)が触れるように、スクロールのパンとピンチだけ通す。
    public override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let headerView, gestureRecognizer !== panGestureRecognizer, gestureRecognizer !== pinchGestureRecognizer,
           headerView.frame.contains(gestureRecognizer.location(in: self))
        {
            return false
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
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
        guard showsLineNumbers, let line = engine.gutterLine(for: textLayoutFragment) else { return }
        collectedLines.append(line)
    }

    public override func textViewportLayoutControllerDidLayout(
        _ textViewportLayoutController: NSTextViewportLayoutController
    ) {
        super.textViewportLayoutControllerDidLayout(textViewportLayoutController)
        gutter.lines = collectedLines
        imageOverlay.update(entries: collectedImageEntries)
        frontMatterTableView.update(entry: collectedFrontMatterEntry)
        tablePreviewOverlay.update(entries: collectedTableEntries)
        codeBlockPreviewOverlay.update(entries: collectedCodeBlockEntries)
        linkPreviewOverlay.update(entries: collectedLinkPreviewEntries)
    }

    // MARK: - 座標

    /// point(ビュー座標)に最も近い文字の UTF-16 オフセット
    func characterIndex(at point: CGPoint) -> Int {
        guard let position = closestPosition(to: point) else { return 0 }
        return offset(from: beginningOfDocument, to: position)
    }

    // MARK: - タップ(チェックボックス / Cmd+タップでリンク)

    @objc private func handleEditorTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        let point = recognizer.location(in: self)
        let modifiers = recognizer.modifierFlags.intersection([.shift, .control, .alternate, .command])
        if modifiers == [.command], openLink(atPoint: point) { return }
        // Live Preview で描かれたリンクはタップで開く(ADR 0031)
        if modifiers.isEmpty, tapRenderedLink(atPoint: point) { return }
        if modifiers.isEmpty, expandFrontMatter(atPoint: point) { return }
        if modifiers.isEmpty, expandTable(atPoint: point) { return }
        if modifiers.isEmpty, copyCodeBlock(atPoint: point) || expandCodeBlock(atPoint: point) { return }
        if editingOptions.togglesCheckboxOnClick, modifiers.isEmpty {
            _ = toggleCheckbox(atPoint: point)
        }
    }

    /// point(ビュー座標)がチェックボックス、または Cmd 押下中のリンク上なら true。
    /// タップ認識をこの場合に限定し、それ以外は UITextView 標準のタップ(キャレット移動)に流す。
    func shouldInterceptTap(atPoint point: CGPoint, modifiers: UIKeyModifierFlags) -> Bool {
        let actual = modifiers.intersection([.shift, .control, .alternate, .command])
        if actual == [.command] {
            return linkOptions.opensOnCommandClick
                && (engine.linkPreviewHit(atPoint: point) != nil
                    || engine.interactiveLinkRange(atPoint: point, characterIndex: characterIndex(at: point)) != nil)
        }
        guard actual.isEmpty else { return false }
        if linkOptions.opensRenderedLinksOnClick, linkHit(atPoint: point)?.isRendered == true { return true }
        // Live Preview の Front Matter の表: 標準のタップ(展開後のレイアウトで最寄りの文字にキャレットを置く)
        // より先に、タップした Property の行へキャレットを置く
        if engine.frontMatterCaretRange(atPoint: point) != nil { return true }
        if engine.tableCaretRange(atPoint: point) != nil { return true }
        if engine.codeBlockCopyTarget(atPoint: point) != nil || engine.codeBlockCaretRange(atPoint: point) != nil { return true }
        guard editingOptions.togglesCheckboxOnClick else { return false }
        return engine.toggleCheckboxCommand(text: text as NSString, at: characterIndex(at: point)) != nil
    }

    /// point(ビュー座標)のタップでチェックボックスをトグルする。トグルしたら true。
    /// ジェスチャから分離してあるのはテストで座標を直接渡せるようにするため。
    func toggleCheckbox(atPoint point: CGPoint) -> Bool {
        let offset = characterIndex(at: point)
        guard let command = engine.toggleCheckboxCommand(text: text as NSString, at: offset) else { return false }
        // 同長 1 文字の置換なので選択座標はずれない — 適用前の選択を復元する
        let selectionBefore = selectedRange
        guard perform(command) else { return false }
        selectedRange = selectionBefore
        return true
    }

    // MARK: - Front Matter(ADR 0016)

    /// point(ビュー座標)が Live Preview の Front Matter の表の上なら、その Property の行末にキャレットを置いて
    /// ブロックを展開する。展開したら true。ジェスチャから分離してあるのはテストで座標を直接渡せるようにするため。
    /// 表の上のタッチは `shouldInterceptTap` が受け取り、標準のタップ(キャレット移動)は待たされて失敗するので
    /// 展開後のレイアウトで上書きされない。
    @discardableResult
    func expandFrontMatter(atPoint point: CGPoint) -> Bool {
        guard let caret = engine.frontMatterCaretRange(atPoint: point) else { return false }
        if !isFirstResponder { becomeFirstResponder() }
        selectedRange = caret
        return true
    }

    // MARK: - テーブル(ADR 0019)

    /// point(ビュー座標)が Live Preview のテーブルの表の上なら、そのセルの内容の末尾にキャレットを置いて
    /// ブロックを展開する。展開したら true。表の上のタッチは `shouldInterceptTap` が受け取る(Front Matter と同じ)。
    @discardableResult
    func expandTable(atPoint point: CGPoint) -> Bool {
        guard let caret = engine.tableCaretRange(atPoint: point) else { return false }
        if !isFirstResponder { becomeFirstResponder() }
        selectedRange = caret
        return true
    }

    // MARK: - コードブロック(ADR 0020)

    /// point(ビュー座標)が Live Preview のコードブロックの箱の上(コピーボタンの上を除く)なら、その点の文字の間に
    /// キャレットを置いてブロックを展開する。展開したら true。箱の上のタッチは `shouldInterceptTap` が受け取る。
    @discardableResult
    func expandCodeBlock(atPoint point: CGPoint) -> Bool {
        guard let caret = engine.codeBlockCaretRange(atPoint: point) else { return false }
        if !isFirstResponder { becomeFirstResponder() }
        selectedRange = caret
        return true
    }

    /// point(ビュー座標)が Live Preview のコードブロックのコピーボタンの上なら、本文(フェンスとインデントを除く)を
    /// ペーストボードへコピーする。コピーしたら true(ブロックは展開しない)。
    @discardableResult
    func copyCodeBlock(atPoint point: CGPoint) -> Bool {
        guard let target = engine.codeBlockCopyTarget(atPoint: point) else { return false }
        UIPasteboard.general.string = target.text
        engine.noteCodeBlockCopied(at: target.location)
        return true
    }

    // MARK: - リンク

    /// point(ビュー座標)のリンクを開く。開いたら true。
    /// ジェスチャから分離してあるのはテストで座標を直接渡せるようにするため。
    func openLink(atPoint point: CGPoint) -> Bool {
        guard linkOptions.opensOnCommandClick else { return false }
        // Link Preview のカード(ADR 0046): 隠れた URL の文字ではなくカードで当てる
        if let hit = engine.linkPreviewHit(atPoint: point) { return open(hit.target) }
        if let wiki = engine.wikiLinkReference(atPoint: point, characterIndex: characterIndex(at: point)) {
            return onOpenWikiLink?(wiki) == true
        }
        guard let reference = linkReference(atScreenPoint: point) else { return false }
        return open(reference)
    }

    /// offset(UTF-16)を含むリンク(Markdown Link か Wiki Link)を開く。開いたら true。編集メニューから使う。
    func openLink(at offset: Int) -> Bool {
        guard linkOptions.opensOnCommandClick else { return false }
        if let wiki = engine.wikiLinkReference(at: offset) {
            return onOpenWikiLink?(wiki) == true
        }
        guard let reference = engine.linkReference(at: offset) else { return false }
        return open(reference)
    }

    private func open(_ reference: LinkReference) -> Bool {
        guard let url = LinkURLResolver.resolve(
            destination: reference.destination, baseURL: linkOptions.baseURL)
        else { return false }
        if onOpenLink?(url) == true { return true }
        UIApplication.shared.open(url)
        return true
    }

    // MARK: - 描かれたリンクのタップと長押しのメニュー(Laperm ADR 0031)

    /// point(ビュー座標)のリンク(本文 / テーブルの格子 / Front Matter の表)。
    func linkHit(atPoint point: CGPoint) -> LinkHit? {
        engine.linkHit(atPoint: point, characterIndex: characterIndex(at: point))
    }

    /// 描かれたリンクのタップ: 開く。開けなかったとき(解決できない相対リンク、ホストが扱わない Wiki Link)は、横取りした
    /// 標準のタップの代わりにその位置で編集を始める。描かれたリンクの上でなければ何もせず false。
    @discardableResult
    func tapRenderedLink(atPoint point: CGPoint) -> Bool {
        guard linkOptions.opensRenderedLinksOnClick, let hit = linkHit(atPoint: point), hit.isRendered else { return false }
        if !open(hit.target, onSystemFailure: { [weak self] in self?.beginEditing(at: hit.editCaret) }) {
            beginEditing(at: hit.editCaret)
        }
        return true
    }

    /// point(ビュー座標)が Live Preview で描かれたリンクの上なら開く。開いたら true。
    @discardableResult
    func openRenderedLink(atPoint point: CGPoint) -> Bool {
        guard linkOptions.opensRenderedLinksOnClick, let hit = linkHit(atPoint: point), hit.isRendered else { return false }
        return open(hit.target)
    }

    /// リンクを開く: Wiki Link はホスト(`onOpenWikiLink`)、URL は `onOpenLink`、無ければシステムで開く。
    /// `onSystemFailure` はシステムに渡した URL が開けなかったとき(対応するアプリが無いなど、結果は後から届く)に呼ぶ。
    @discardableResult
    func open(_ target: LinkHit.Target, onSystemFailure: (@MainActor () -> Void)? = nil) -> Bool {
        switch target {
        case .wiki(let reference):
            return onOpenWikiLink?(reference) == true
        case .url(let destination):
            guard let url = LinkURLResolver.resolve(destination: destination, baseURL: linkOptions.baseURL) else { return false }
            if onOpenLink?(url) == true { return true }
            UIApplication.shared.open(url, options: [:]) { success in
                guard !success, let onSystemFailure else { return }
                Task { @MainActor in onSystemFailure() }
            }
            return true
        }
    }

    /// リンクの文字列をペーストボードへ(URL は解決したもの、Wiki Link は記法そのもの)。
    @discardableResult
    func copyLink(_ target: LinkHit.Target) -> Bool {
        guard let text = engine.copyableText(for: target, baseURL: linkOptions.baseURL) else { return false }
        UIPasteboard.general.string = text
        return true
    }

    /// 「編集」: リンクの位置(表なら従来のタップと同じ位置)にキャレットを置く。
    func beginEditing(at caret: NSRange) {
        if !isFirstResponder { becomeFirstResponder() }
        // メニューを出している間に本文が変わっていても文書の中に収める
        selectedRange = NSRange(location: min(caret.location, (text as NSString).length), length: 0)
    }

    /// 長押しのメニューの対象(メニューを出している間だけ)。
    fileprivate var pendingLinkHit: LinkHit?

    /// 長押しのメニュー。
    func linkMenu(for hit: LinkHit) -> UIMenu {
        // コピーする文字列はメニューを作った時点のもの(表示中に本文が変わっても、見て選んだリンクをコピーする)
        let copyText = engine.copyableText(for: hit.target, baseURL: linkOptions.baseURL)
        return UIMenu(children: [
            UIAction(title: LinkMenuTitle.open, image: UIImage(systemName: "safari")) { [weak self] _ in
                self?.open(hit.target)
            },
            UIAction(title: LinkMenuTitle.copy, image: UIImage(systemName: "doc.on.doc")) { _ in
                if let copyText { UIPasteboard.general.string = copyText }
            },
            UIAction(title: LinkMenuTitle.edit, image: UIImage(systemName: "pencil")) { [weak self] _ in
                self?.beginEditing(at: hit.editCaret)
            },
        ])
    }

    @objc private func handleLinkLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began else { return }
        let point = recognizer.location(in: self)
        guard let hit = linkHit(atPoint: point) else { return }
        pendingLinkHit = hit
        linkMenuInteraction.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
    }

    /// point(ビュー座標)にオンスクリーンで実際に重なっているリンク参照を返す。
    private func linkReference(atScreenPoint point: CGPoint) -> LinkReference? {
        engine.linkReference(atPoint: point, characterIndex: characterIndex(at: point))
    }

    /// 編集メニュー(キャレットのタップ・単語選択)用: range の先頭がリンク上なら「リンクを開く」を
    /// 先頭に足した UIMenu を返す。リンク上でなければ suggestedActions だけの標準メニューを返す。
    ///
    /// UITextView の編集メニューは delegate の
    /// `textView(_:editMenuForTextIn:suggestedActions:)` で決まるため、MarkdownEditorView
    /// (SwiftUI)の Coordinator はこれを呼んで返す。UITextView を直接使う場合は、自前の
    /// UITextViewDelegate の同メソッドからこの関数を呼ぶこと(delegate は横取りしない)。
    public func editMenu(forTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu {
        guard linkOptions.opensOnCommandClick,
              engine.linkReference(at: range.location) != nil || engine.wikiLinkReference(at: range.location) != nil
        else { return UIMenu(children: suggestedActions) }
        let offset = range.location
        let action = UIAction(
            title: String(localized: "Open Link", bundle: .module),
            image: UIImage(systemName: "link")
        ) { [weak self] _ in
            _ = self?.openLink(at: offset)
        }
        return UIMenu(children: [action] + suggestedActions)
    }

    // MARK: - ホバー(iPad ポインタ)

    @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
        switch recognizer.state {
        case .began, .changed:
            let point = recognizer.location(in: self)
            lastHoverPoint = point
            commandKeyHeld = recognizer.modifierFlags.contains(.command)
            refreshLinkHover(atPoint: point, commandHeld: commandKeyHeld)
        default:
            lastHoverPoint = nil
            clearLinkHover()
        }
    }

    /// Cmd キーの押下/解放時はポインタが動かなくてもホバー状態を更新する
    public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesBegan(presses, with: event)
        updateCommandKey(from: presses, pressed: true)
    }

    public override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesEnded(presses, with: event)
        updateCommandKey(from: presses, pressed: false)
    }

    public override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesCancelled(presses, with: event)
        updateCommandKey(from: presses, pressed: false)
    }

    private func updateCommandKey(from presses: Set<UIPress>, pressed: Bool) {
        let isCommand = presses.contains {
            $0.key?.keyCode == .keyboardLeftGUI || $0.key?.keyCode == .keyboardRightGUI
        }
        guard isCommand else { return }
        commandKeyHeld = pressed
        if let point = lastHoverPoint {
            refreshLinkHover(atPoint: point, commandHeld: pressed)
        }
    }

    /// Cmd+ホバーの下線を更新する。ジェスチャから分離してあるのはテストで直接呼べるようにするため。
    func refreshLinkHover(atPoint point: CGPoint, commandHeld: Bool) {
        var newRange: NSRange?
        if commandHeld, linkOptions.opensOnCommandClick, bounds.contains(point) {
            newRange = engine.interactiveLinkRange(atPoint: point, characterIndex: characterIndex(at: point))
        }
        guard newRange != hoveredLinkRange else { return }
        hoveredLinkRange = newRange
        updateLinkHoverOverlay()
    }

    /// 編集でレンジがずれるため、ホバー状態は編集のたびに破棄する。
    private func clearLinkHover() {
        guard hoveredLinkRange != nil else { return }
        hoveredLinkRange = nil
        updateLinkHoverOverlay()
    }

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
        // 可視領域にピン留めし、矩形はそのローカル座標に直す
        linkHoverOverlay.frame = bounds
        linkHoverOverlay.color = engine.hoverUnderlineColor(for: range)
        linkHoverOverlay.underlineRects = rects.map { $0.offsetBy(dx: -bounds.minX, dy: -bounds.minY) }
    }

    // MARK: - 編集支援

    public override func insertText(_ insertString: String) {
        isTypingEdit = true
        defer {
            isTypingEdit = false
            noteTypingForCompletion()
        }
        // IME 変換中(marked text)は変換セッションを優先し、編集支援を挟まない
        if markedTextRange == nil {
            if insertString == "\n", editingOptions.continuesLists,
               let command = engine.newlineCommand(text: text as NSString, selection: selectedRange),
               perform(command) {
                return
            }
            if insertString == "\t", editingOptions.indentsListItems,
               let command = engine.indentCommand(text: text as NSString, selection: selectedRange, outdent: false),
               perform(command) {
                return
            }
            if editingOptions.completesPairs,
               let command = EditingAssistant.insertion(
                text: text as NSString, selection: selectedRange, typing: insertString),
               perform(command) {
                return
            }
        }
        super.insertText(insertString)
    }

    public override func deleteBackward() {
        isTypingEdit = true
        defer {
            isTypingEdit = false
            noteTypingForCompletion()
        }
        // 空ペアの間で Backspace したら両側をまとめて削除(ペア補完の対になる操作)
        if editingOptions.completesPairs, markedTextRange == nil,
           let command = EditingAssistant.deleteBackward(
            text: text as NSString, selection: selectedRange),
           perform(command) {
            return
        }
        // リスト項目の本文の先頭で Backspace したらマーカーごと消す(引用の行なら引用の記号を 1 段)
        if editingOptions.continuesLists, markedTextRange == nil,
           let command = engine.deleteMarkerCommand(text: text as NSString, selection: selectedRange),
           perform(command) {
            return
        }
        super.deleteBackward()
    }

    /// Shift+Tab(ハードウェアキーボード)でリスト項目のネストを下げる
    public override var keyCommands: [UIKeyCommand]? {
        var commands = super.keyCommands ?? []
        let backtab = UIKeyCommand(
            input: "\t", modifierFlags: .shift, action: #selector(handleBacktab(_:)))
        backtab.wantsPriorityOverSystemBehavior = true
        commands.append(backtab)
        commands.append(contentsOf: completionKeyCommands)
        return commands
    }

    @objc private func handleBacktab(_ sender: Any?) {
        guard editingOptions.indentsListItems, markedTextRange == nil,
              let command = engine.indentCommand(text: text as NSString, selection: selectedRange, outdent: true)
        else { return }
        perform(command)
    }

    public override func paste(_ sender: Any?) {
        // 画像データ → 画像ファイルの URL → テキストの順(ADR 0045): 画像があれば Embed し、テキストは見ない
        if attachmentStore != nil, markedTextRange == nil, Self.pasteboardHasImages(UIPasteboard.general) {
            embedImages(from: UIPasteboard.general.itemProviders, at: nil)
            return
        }
        if let pasted = UIPasteboard.general.string, applyLinkifiedPaste(pasted) {
            return
        }
        super.paste(sender)
    }

    /// 画像しか載っていないペーストボードでも Paste を出す(UITextView は文字列のあるときだけ出す)。
    public override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), attachmentStore != nil, Self.pasteboardHasImages(UIPasteboard.general) { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    static func pasteboardHasImages(_ pasteboard: UIPasteboard) -> Bool {
        pasteboard.hasImages || ImageSourceReader.hasImages(pasteboard.itemProviders)
    }

    // MARK: - Embed(Laperm ADR 0045)

    /// 画像を `attachmentStore` に保存させ、`![](…)` を挿入する(ホストの Command「Insert Image…」、写真ピッカー、カメラ)。
    /// `location` が nil なら保存が終わった時点のキャレットに。保存先が無ければ何もせず nil。返した Task は挿入できたかを答える。
    @discardableResult
    public func embedImages(_ sources: [ImageAttachmentSource], at location: Int? = nil) -> Task<Bool, Never>? {
        guard let store = attachmentStore else { return nil }
        return Task { @MainActor in
            await ImageEmbedder.embed(
                sources, store: store, at: location,
                textLength: { (self.text as NSString).length },
                selection: { self.selectedRange },
                perform: { self.perform($0) })
        }
    }

    /// 項目(ペーストボード、ドロップ)の画像を Embed する。
    @discardableResult
    func embedImages(from providers: [NSItemProvider], at location: Int?) -> Task<Bool, Never>? {
        guard attachmentStore != nil else { return nil }
        return Task { @MainActor in
            let sources = await ImageSourceReader.imageSources(from: providers)
            guard let task = embedImages(sources, at: location) else { return false }
            return await task.value
        }
    }

    /// ドロップされた文字列を `location` に挿入する(ホスト独自の項目の参照)。
    @discardableResult
    func insertDroppedText(_ text: String, at location: Int) -> Bool {
        let range = NSRange(location: min(location, (self.text as NSString).length), length: 0)
        return perform(EditCommand(replacementRange: range, replacementString: text,
                                   selectedRange: NSRange(location: range.location + (text as NSString).length, length: 0)))
    }

    /// このドロップをエディタ自身(`UITextDropDelegate` 経由)が引き受けるか: ホスト独自の項目か、保存先のある画像。
    func handlesDrop(_ session: any UIDropSession) -> Bool {
        if let handler = droppedItemHandler, session.hasItemsConforming(toTypeIdentifiers: handler.typeIdentifiers) { return true }
        return attachmentStore != nil && ImageSourceReader.hasImages(session.items.map(\.itemProvider))
    }

    /// `handlesDrop` が true のドロップを行う: 落とした位置に、独自の項目の文字列か画像の Embed を挿入する。
    func performCustomDrop(_ drop: any UITextDropRequest) {
        let location = offset(from: beginningOfDocument, to: drop.dropPosition)
        let providers = drop.dropSession.items.map(\.itemProvider)
        if let handler = droppedItemHandler, drop.dropSession.hasItemsConforming(toTypeIdentifiers: handler.typeIdentifiers) {
            Task { @MainActor in
                let items = await ImageSourceReader.droppedItemData(from: providers, for: handler)
                guard !items.isEmpty, let text = handler.text(items) else { return }
                insertDroppedText(text, at: location)
            }
            return
        }
        embedImages(from: providers, at: location)
    }

    /// ペースト文字列がリンク化条件を満たせば適用して true。
    /// paste から分離してあるのはテストでペースト文字列を直接渡せるようにするため。
    func applyLinkifiedPaste(_ pasted: String) -> Bool {
        guard editingOptions.linkifiesPastedURL, markedTextRange == nil,
              let command = EditingAssistant.linkifyPaste(
                text: text as NSString, selection: selectedRange, pasted: pasted)
        else { return false }
        return perform(command)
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
    /// UITextInput.replace(_:withText:) を通すことで UITextView 標準の undo と
    /// textViewDidChange 通知に乗り、NSTextStorageDelegate 経由で再ハイライトも自動で走る。
    /// 範囲が文書外のコマンドは適用せず false を返す。
    /// IME 変換中(`markedTextRange != nil`)の呼び出しは変換セッションを乱す恐れがあるため避けること。
    @discardableResult
    public func perform(_ command: EditCommand) -> Bool {
        let length = (text as NSString).length
        guard command.replacementRange.location != NSNotFound,
              NSMaxRange(command.replacementRange) <= length
        else { return false }
        // 適用後の文書長で selectedRange を検証
        let newLength = length - command.replacementRange.length
            + (command.replacementString as NSString).length
        guard command.selectedRange.location != NSNotFound,
              NSMaxRange(command.selectedRange) <= newLength
        else { return false }
        // 純粋なカーソル移動(タイプオーバー)は置換なしで選択だけ動かす
        if command.replacementRange.length == 0, command.replacementString.isEmpty {
            selectedRange = command.selectedRange
            return true
        }
        guard let start = position(from: beginningOfDocument, offset: command.replacementRange.location),
              let end = position(from: start, offset: command.replacementRange.length),
              let range = textRange(from: start, to: end)
        else { return false }
        replace(range, withText: command.replacementString)
        selectedRange = command.selectedRange
        return true
    }
}

// MARK: - MarkdownEditorHost

extension MarkdownTextView: MarkdownEditorHost {
    var editorContentStorage: NSTextContentStorage? { textContentStorage }
    var editorLayoutManager: NSTextLayoutManager? { textLayoutManager }
    var editorText: String { text }
    var editorHasMarkedText: Bool { markedTextRange != nil }
    var editorTypingAttributes: [NSAttributedString.Key: Any] {
        get { typingAttributes }
        set { typingAttributes = newValue }
    }
    var editorTextContainerOrigin: CGPoint {
        CGPoint(x: textContainerInset.left, y: textContainerInset.top)
    }
    var editorLineFragmentPadding: CGFloat { textContainer.lineFragmentPadding }

    func editorDidResync() {
        updateLinkHoverOverlay()
    }

    func editorTextDidChange() {
        // textViewDidChange はユーザー操作由来の変更にしか届かないため、
        // プログラムからの編集(perform / textStorage 直接編集)もここで拾う
        clearLinkHover()
        // 打鍵以外の本文の変化(ペースト、Undo、プログラムからの置換)で一覧は閉じる
        if !isTypingEdit { completion.textDidChangeOutsideTyping() }
    }

    func editorNeedsViewportRelayout() {
        gutter.setNeedsDisplay()
        setNeedsLayout()
    }

    var editorSelectedRanges: [NSRange] { [selectedRange] }

    func editorSelect(_ range: NSRange) {
        selectedRange = range
    }
}

// MARK: - タップ認識の delegate(チェックボックス / Cmd+タップ)

/// 編集用タップの UIGestureRecognizerDelegate。ビュー自身を delegate にすると UIScrollView 内蔵の
/// パン(delegate = scrollView 自身)にまで shouldReceive(touch:) が及んでしまうため、別オブジェクトにする。
@MainActor
private final class EditorTapGestureDelegate: NSObject, UIGestureRecognizerDelegate {
    weak var owner: MarkdownTextView?
    private var pendingTouchModifiers: UIKeyModifierFlags = []

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldReceive event: UIEvent
    ) -> Bool {
        pendingTouchModifiers = event.modifierFlags
        return true
    }

    /// チェックボックス上、または Cmd 押下中のリンク上のタッチだけ受け取る。
    /// それ以外は UITextView 標準のタップ(キャレット移動)に流す。
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch
    ) -> Bool {
        guard let owner else { return false }
        return owner.shouldInterceptTap(atPoint: touch.location(in: owner), modifiers: pendingTouchModifiers)
    }

    /// 自分のタップが成立するまで UITextView 標準のタップ(キャレット移動)を待たせる。
    /// 自分が受け取らない(shouldReceive touch が false の)タッチでは即座に標準処理へ進む。
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        otherGestureRecognizer is UITapGestureRecognizer
    }
}

/// リンクの長押しのジェスチャ: リンクの上のタッチだけ受け取り、UITextView 標準の長押し(ルーペ・選択)を待たせる。
@MainActor
private final class LinkLongPressGestureDelegate: NSObject, UIGestureRecognizerDelegate {
    weak var owner: MarkdownTextView?

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let owner else { return false }
        return owner.linkHit(atPoint: touch.location(in: owner)) != nil
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        otherGestureRecognizer is UILongPressGestureRecognizer
    }
}

/// 長押しで出すリンクのメニュー(`UIEditMenuInteraction` の中身)。
@MainActor
private final class LinkEditMenuDelegate: NSObject, UIEditMenuInteractionDelegate {
    weak var owner: MarkdownTextView?

    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        guard let owner, let hit = owner.pendingLinkHit else { return nil }
        return owner.linkMenu(for: hit)
    }

    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction, willDismissMenuFor configuration: UIEditMenuConfiguration,
        animator: any UIEditMenuInteractionAnimating
    ) {
        owner?.pendingLinkHit = nil
    }
}

/// ドロップの受け口(iPad、Laperm ADR 0045)。独自の項目と(保存先があれば)画像のドロップはビューでなく delegate が行い
/// (`dropPerformer = .delegate`)、落とした位置に挿入する。それ以外は UITextView の提案のまま。
@MainActor
final class EditorTextDropDelegate: NSObject, UITextDropDelegate {
    weak var owner: MarkdownTextView?

    func textDroppableView(_ textDroppableView: any UIView & UITextDroppable, proposalForDrop drop: any UITextDropRequest) -> UITextDropProposal {
        if owner?.handlesDrop(drop.dropSession) == true {
            let proposal = UITextDropProposal(operation: .copy)
            proposal.dropPerformer = .delegate
            return proposal
        }
        // 引き受けないドロップは UIKit の提案のまま(`localDragSession` は「同じアプリ」で「同じビュー」ではない。codex review)
        return drop.suggestedProposal
    }

    func textDroppableView(_ textDroppableView: any UIView & UITextDroppable, willPerformDrop drop: any UITextDropRequest) {
        guard owner?.handlesDrop(drop.dropSession) == true else { return }
        owner?.performCustomDrop(drop)
    }
}
#endif
