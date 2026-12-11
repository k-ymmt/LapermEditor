import SwiftUI

/// MarkdownTextView の SwiftUI ラッパー(macOS: NSViewRepresentable / iOS: UIViewRepresentable)。
public struct MarkdownEditorView {
    @Binding private var text: String
    private var theme: MarkdownTheme
    private var showsLineNumbers = true
    private var margins = EditorMargins.none
    #if os(macOS)
    private var inputInterceptor: (any TextInputInterceptor)?
    private var insertionPointStyle: InsertionPointStyle = .bar
    #endif
    private var imagePreviewOptions = ImagePreviewOptions()
    private var imageLoader: (any ImageLoader)?
    private var linkOptions = LinkOptions()
    private var linkPreviewProvider: (any LinkPreviewProvider)?
    private var linkPreviewOptions = LinkPreviewOptions()
    private var completionProvider: (any CompletionProvider)?
    private var completionOptions = CompletionOptions()
    private var completionList: CompletionListState?
    private var onOpenLink: ((URL) -> Bool)?
    private var onOpenWikiLink: ((WikiLinkReference) -> Bool)?
    private var wikiLinkResolver: ((WikiLinkReference) -> WikiLinkResolution)?
    private var onHighlightPlanChange: ((HighlightPlan, String) -> Void)?
    private var onOutlineChange: (([OutlineItem]) -> Void)?
    private var onFoldingChange: (([Int]) -> Void)?
    private var foldingEnabled = true
    private var livePreviewEnabled = false
    private var editingOptions = EditingOptions()
    private var proxy: MarkdownEditorProxy?
    private var attachmentStore: (any AttachmentStore)?
    private var droppedItemHandler: DroppedItemHandler?
    private var header: AnyView?
    /// ヘッダの高さ。nil なら中身の理想の高さに追従する(`headerView(_:)`)。
    private var headerHeight: CGFloat?
    #if canImport(UIKit)
    private var keyboardAccessory: AnyView?
    private var adjustsContentInsetForKeyboard = true
    #endif

    public init(text: Binding<String>, theme: MarkdownTheme = .default) {
        self._text = text
        self.theme = theme
    }

    public func showsLineNumbers(_ flag: Bool) -> MarkdownEditorView {
        var copy = self
        copy.showsLineNumbers = flag
        return copy
    }

    /// 本文の左右余白(デフォルトは余白なし)。`.readable` で読みやすい行長に中央寄せする。
    public func editorMargins(_ margins: EditorMargins) -> MarkdownEditorView {
        var copy = self
        copy.margins = margins
        return copy
    }

    #if os(macOS)
    /// キー入力のインターセプタを設定する(macOS のみ)。MarkdownTextView 側は weak 保持のため、
    /// 呼び出し側がインターセプタの所有権を持つこと(@State 等)。
    public func inputInterceptor(_ interceptor: (any TextInputInterceptor)?) -> MarkdownEditorView {
        var copy = self
        copy.inputInterceptor = interceptor
        return copy
    }

    /// カーソル形状を設定する(macOS のみ)。
    public func insertionPointStyle(_ style: InsertionPointStyle) -> MarkdownEditorView {
        var copy = self
        copy.insertionPointStyle = style
        return copy
    }
    #endif

    /// 画像プレビューの設定(baseURL・最大高さ・リモート許可など)。
    public func imagePreviewOptions(_ options: ImagePreviewOptions) -> MarkdownEditorView {
        var copy = self
        copy.imagePreviewOptions = options
        return copy
    }

    /// 画像ローダーを差し替える(キャッシュ戦略・認証付き取得などの注入点)。
    public func imageLoader(_ loader: any ImageLoader) -> MarkdownEditorView {
        var copy = self
        copy.imageLoader = loader
        return copy
    }

    /// リンク操作の設定(Cmd+クリックで開く・相対パスの baseURL)。
    /// Link Preview(Laperm ADR 0046)のページの情報の取得元。注入しなければ機能は無効。
    public func linkPreviewProvider(_ provider: (any LinkPreviewProvider)?) -> MarkdownEditorView {
        var copy = self
        copy.linkPreviewProvider = provider
        return copy
    }

    /// Link Preview の設定(有効 / 無効)。無効なら取得もしない。
    public func linkPreviewOptions(_ options: LinkPreviewOptions) -> MarkdownEditorView {
        var copy = self
        copy.linkPreviewOptions = options
        return copy
    }

    public func linkOptions(_ options: LinkOptions) -> MarkdownEditorView {
        var copy = self
        copy.linkOptions = options
        return copy
    }

    /// Completion(Laperm ADR 0047)の候補の供給元。注入しなければ Completion は起きない。テキストビューは強く持つ。
    public func completionProvider(_ provider: (any CompletionProvider)?) -> MarkdownEditorView {
        var copy = self
        copy.completionProvider = provider
        return copy
    }

    /// Completion の設定(有効 / 無効)。無効なら検出も候補の取得もしない。
    public func completionOptions(_ options: CompletionOptions) -> MarkdownEditorView {
        var copy = self
        copy.completionOptions = options
        return copy
    }

    /// Completion List の状態の公開先。iOS ではキーボードアクセサリの段(`keyboardAccessory`)がこれを読んで候補を並べ、
    /// `choose(_:)` で確定する。ホストが所有する(@State など)。
    public func completionList(_ state: CompletionListState?) -> MarkdownEditorView {
        var copy = self
        copy.completionList = state
        return copy
    }

    /// リンクを開く前のフック。true を返すと消費(デフォルトの NSWorkspace.open を行わない)。
    public func onOpenLink(_ handler: @escaping (URL) -> Bool) -> MarkdownEditorView {
        var copy = self
        copy.onOpenLink = handler
        return copy
    }

    /// Wiki Link(`[[Note]]`)を開く操作のフック。エディタは解決先を知らないので記法の内容を渡す。true を返すと開いた扱い。
    public func onOpenWikiLink(_ handler: @escaping (WikiLinkReference) -> Bool) -> MarkdownEditorView {
        var copy = self
        copy.onOpenWikiLink = handler
        return copy
    }

    /// Wiki Link の解決関数。`.unresolved` を返した Wiki Link は Theme の Unresolved の色で描かれる。
    /// 解決結果だけが変わったら `MarkdownEditorProxy.refreshWikiLinkResolution()` を呼ぶ。
    public func wikiLinkResolver(_ resolver: @escaping (WikiLinkReference) -> WikiLinkResolution) -> MarkdownEditorView {
        var copy = self
        copy.wikiLinkResolver = resolver
        return copy
    }

    /// パースが確定するたびに、確定した計画(リンク・Wiki Link・見出しなど)と、その計画が指す本文を受け取る。
    public func onHighlightPlanChange(_ action: @escaping (HighlightPlan, String) -> Void) -> MarkdownEditorView {
        var copy = self
        copy.onHighlightPlanChange = action
        return copy
    }

    /// アウトライン変化の通知を受け取る(パース確定時、実変化があったときだけ)。
    public func onOutlineChange(
        _ action: @escaping ([OutlineItem]) -> Void
    ) -> MarkdownEditorView {
        var copy = self
        copy.onOutlineChange = action
        return copy
    }

    /// 折りたたまれている見出しの集合が変わったときの通知を受け取る(折りたたまれている見出し位置、昇順)。
    /// ガターのクリックや編集による自動展開も含む。
    public func onFoldingChange(
        _ action: @escaping ([Int]) -> Void
    ) -> MarkdownEditorView {
        var copy = self
        copy.onFoldingChange = action
        return copy
    }

    /// セクション折りたたみの有効/無効(デフォルト有効)。
    public func foldingEnabled(_ enabled: Bool) -> MarkdownEditorView {
        var copy = self
        copy.foldingEnabled = enabled
        return copy
    }

    /// Live Preview の有効/無効(デフォルト無効 = Source)。有効なら、キャレットのある行と選択範囲が触れる行を
    /// 除いて Syntax Marker を幅ゼロで隠す(テキストは変換しない)。
    public func livePreviewEnabled(_ enabled: Bool) -> MarkdownEditorView {
        var copy = self
        copy.livePreviewEnabled = enabled
        return copy
    }

    /// 編集支援(リスト継続・括弧補完など)の個別 ON/OFF(デフォルトは全部有効)。
    public func editingOptions(_ options: EditingOptions) -> MarkdownEditorView {
        var copy = self
        copy.editingOptions = options
        return copy
    }

    /// 命令的 API(scrollToHeading / fold 等)の呼び出し口を接続する。
    public func editorProxy(_ proxy: MarkdownEditorProxy) -> MarkdownEditorView {
        var copy = self
        copy.proxy = proxy
        return copy
    }

    /// Embed(Laperm ADR 0045)の保存先。設定すると、画像のペースト / ドロップ(と `MarkdownEditorProxy.embedImages`)が画像を
    /// ここに保存し、返った相対パスの `![](…)` を挿入する。テキストビューは weak に持つので、利用側(@State 等)が所有すること。
    public func attachmentStore(_ store: (any AttachmentStore)?) -> MarkdownEditorView {
        var copy = self
        copy.attachmentStore = store
        return copy
    }

    /// 利用側独自のペーストボードの型(`typeIdentifiers`)のドロップを受け、その型のデータ(項目ごとに 1 つ)から作った文字列を
    /// 落とした位置に挿入する(nil なら何も挿入しない)。
    public func onDropItems(ofTypes typeIdentifiers: [String], _ text: @escaping @MainActor @Sendable ([Data]) -> String?) -> MarkdownEditorView {
        var copy = self
        copy.droppedItemHandler = DroppedItemHandler(typeIdentifiers: typeIdentifiers, text: text)
        return copy
    }

    /// 本文の上に置くヘッダ(Note のタイトル欄など)。スクロールの内容に含まれ、本文と一緒にスクロールする。
    /// 本文と同じ左右位置(`editorMargins` の余白 + 行のパディング)に幅いっぱいで置かれ、高さは `height` に固定、
    /// 本文はその分だけ下から始まる。親の SwiftUI 環境(Environment)は引き継がない。
    /// macOS では `NSTextView.textContainerInset` が上下同値のため、同じ高さの余白が本文の下にも付く。
    public func headerView<Content: View>(height: CGFloat, @ViewBuilder _ content: () -> Content) -> MarkdownEditorView {
        var copy = self
        copy.header = AnyView(content())
        copy.headerHeight = height
        return copy
    }

    /// 高さが中身に追従するヘッダ。中身はヘッダの幅(テキストコンテナの幅)で理想の高さに置かれ(縦は `fixedSize`)、
    /// その高さが変わるたび(タイトルが折り返して 2 行になるなど)に本文の開始位置も追従する。
    /// 複数のビューを並べたら縦に積んだ全体の高さになる。この形ではテキストビューの `headerHeight` はエディタが
    /// 持つ(利用側が直接書いた値は次の計測で上書きされる)。それ以外は `headerView(height:_:)` と同じ。
    public func headerView<Content: View>(@ViewBuilder _ content: () -> Content) -> MarkdownEditorView {
        var copy = self
        copy.header = AnyView(content())
        copy.headerHeight = nil
        return copy
    }

    /// ホストに載せるヘッダのルート。高さ固定なら中身そのまま、追従なら計測するラッパーで包む。
    /// 計測した高さはテキストビューの `headerHeight` に入る(ホストの frame の高さはテキストビューが決める)。
    @MainActor
    func headerRootView(for textView: MarkdownTextView) -> AnyView? {
        guard let header else { return nil }
        guard headerHeight == nil else { return header }
        return AnyView(AutoHeightHeader(content: header) { [weak textView] height in
            textView?.headerHeight = height
        })
    }

    #if canImport(UIKit)
    /// キーボードの上に出すアクセサリ(iOS)。UITextView の `inputAccessoryView` に SwiftUI ビューを載せる。
    /// SwiftUI の `.toolbar(placement: .keyboard)` は UIViewRepresentable のテキストビューには付かないための口。
    /// 背景は透明で、高さはコンテンツの固有サイズから決まる。親の SwiftUI 環境(Environment)は引き継がない。
    /// テキストビューはキーボード(アクセサリ込み)に隠れる分の `contentInset` を自分で持つので、利用側は
    /// エディタに `.ignoresSafeArea(.keyboard)` を付けて SwiftUI に縮めさせないこと(縮めると本文が
    /// アクセサリの上で終わり、ガラス越しに見えるのがウィンドウの背景になる)。
    public func keyboardAccessory<Content: View>(@ViewBuilder _ content: () -> Content) -> MarkdownEditorView {
        var copy = self
        copy.keyboardAccessory = AnyView(content())
        return copy
    }

    /// キーボード回避(iOS)。既定ではテキストビューがキーボード(アクセサリ込み)に隠れる分の
    /// `contentInset` を自分で持つので、エディタには `.ignoresSafeArea(.keyboard)` を付ける。
    /// SwiftUI のキーボード回避に任せたい(エディタを縮めたい)ときは `false` にする。
    public func adjustsContentInsetForKeyboard(_ enabled: Bool) -> MarkdownEditorView {
        var copy = self
        copy.adjustsContentInsetForKeyboard = enabled
        return copy
    }
    #endif

    /// make / update 共通の反映処理(テストの継ぎ目): ハンドラ → 設定の順。
    @MainActor
    func apply(to textView: MarkdownTextView) {
        applyHandlers(to: textView)
        applyOptions(to: textView)
    }

    /// ハンドラ・解決関数・proxy(副作用の無い設定)。同じビューで別の文書に切り替えるときは本文の差し替えより前に付け替える:
    /// 新しい文書の計画を古い `onHighlightPlanChange` / 古い resolver で処理しない。
    @MainActor
    func applyHandlers(to textView: MarkdownTextView) {
        textView.onOpenLink = onOpenLink
        textView.onOpenWikiLink = onOpenWikiLink
        textView.wikiLinkResolver = wikiLinkResolver
        textView.onHighlightPlanChange = onHighlightPlanChange.map { callback in
            { plan, text in DispatchQueue.main.async { callback(plan, text) } }
        }
        // SwiftUI のビュー更新中(makeNSView / updateNSView 内の highlightAll)に同期発火すると
        // 利用側の @State 更新が破棄されるため、次のランループへ遅延して届ける
        textView.onOutlineChange = onOutlineChange.map { callback in
            { items in DispatchQueue.main.async { callback(items) } }
        }
        textView.onFoldingChange = onFoldingChange.map { callback in
            { locations in DispatchQueue.main.async { callback(locations) } }
        }
        if textView.attachmentStore !== attachmentStore { textView.attachmentStore = attachmentStore }
        textView.droppedItemHandler = droppedItemHandler
        if textView.completionProvider !== completionProvider { textView.completionProvider = completionProvider }
        if textView.completionList !== completionList { textView.completionList = completionList }
        proxy?.textView = textView
    }

    /// 副作用のある設定(画像の読み直し、余白、折りたたみ、Live Preview)。本文の差し替えの後に反映する: 古い文書の画像参照を
    /// 新しい文書の baseURL / loader で読み始めない。
    @MainActor
    func applyOptions(to textView: MarkdownTextView) {
        #if os(macOS)
        textView.inputInterceptor = inputInterceptor
        textView.insertionPointStyle = insertionPointStyle
        #else
        textView.adjustsContentInsetForKeyboard = adjustsContentInsetForKeyboard
        #endif
        textView.margins = margins
        textView.imagePreviewOptions = imagePreviewOptions
        if let imageLoader { textView.imageLoader = imageLoader }
        textView.linkOptions = linkOptions
        textView.linkPreviewOptions = linkPreviewOptions
        if textView.linkPreviewProvider !== linkPreviewProvider { textView.linkPreviewProvider = linkPreviewProvider }
        textView.completionOptions = completionOptions
        textView.isFoldingEnabled = foldingEnabled
        textView.isLivePreviewEnabled = livePreviewEnabled
        textView.editingOptions = editingOptions
    }
}

#if os(macOS)
extension MarkdownEditorView: NSViewRepresentable {
    public func makeNSView(context: Context) -> NSScrollView {
        let scrollView = MarkdownTextView.scrollableMarkdownEditor(theme: theme)
        let textView = scrollView.documentView as! MarkdownTextView
        textView.delegate = context.coordinator
        apply(to: textView)
        applyHeader(to: textView, coordinator: context.coordinator)
        textView.string = text
        textView.highlightAll()
        textView.showsLineNumbers = showsLineNumbers
        return scrollView
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let textView = scrollView.documentView as! MarkdownTextView
        context.coordinator.text = $text
        // 本文の差し替え(同じビューで別の文書へ)より前にハンドラと解決関数を、後に副作用のある設定を反映する。
        applyHandlers(to: textView)
        if context.coordinator.needsTextReplacement(with: text, current: textView.string) {
            context.coordinator.isUpdatingFromSwiftUI = true
            textView.string = text
            textView.highlightAll()
            context.coordinator.didReplaceText()
            context.coordinator.isUpdatingFromSwiftUI = false
        }
        if textView.theme != theme {
            textView.theme = theme
        }
        textView.showsLineNumbers = showsLineNumbers
        applyOptions(to: textView)
        applyHeader(to: textView, coordinator: context.coordinator)
    }

    /// ヘッダの SwiftUI ビューをホスティングしてテキストビューに載せる(なければ外す)。
    /// 再適用では同じホストを使い回し、内容だけ差し替える。
    @MainActor
    func applyHeader(to textView: MarkdownTextView, coordinator: Coordinator) {
        guard let header else {
            guard coordinator.headerHost != nil else { return }
            coordinator.headerHost = nil
            textView.headerView = nil
            return
        }
        let root = headerRootView(for: textView) ?? header
        let host: NSHostingView<AnyView>
        if let existing = coordinator.headerHost {
            existing.rootView = root
            host = existing
        } else {
            host = NSHostingView(rootView: root)
            // 大きさはテキストビューが決める(固有サイズの制約を張らせない)。
            host.sizingOptions = []
            host.translatesAutoresizingMaskIntoConstraints = true
            coordinator.headerHost = host
        }
        // 追従する高さは中身の計測(AutoHeightHeader)がテキストビューに入れるので、ここでは触らない。
        if let headerHeight { textView.headerHeight = headerHeight }
        if textView.headerView !== host { textView.headerView = host }
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    @MainActor
    public final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var isUpdatingFromSwiftUI = false
        /// 直近にビューから binding へ書いた文字列(同一インスタンス判定用)
        var lastPushedText: String?
        /// ヘッダのホスト(`headerView` が設定されているときだけ)
        var headerHost: NSHostingView<AnyView>?

        init(text: Binding<String>) {
            self.text = text
        }

        public func textDidChange(_ notification: Notification) {
            guard !isUpdatingFromSwiftUI,
                  let textView = notification.object as? NSTextView else { return }
            let string = textView.string
            lastPushedText = string
            text.wrappedValue = string
        }

        /// binding の値をビューへ書き戻す必要があるか。
        /// キーストロークごとに textDidChange → binding 更新 → updateNSView と戻ってくるが、
        /// そのたびに `textView.string != text` で文書全体を比較すると 10k 行で約 17ms かかる
        /// (NSTextView.string は毎回別インスタンスの非連続 String を返し、比較が低速経路に落ちる)。
        /// 自分が binding へ書いた String と同一インスタンスなら(String の == は
        /// バッファ同一で O(1))ビューは既にその内容なので比較を省く。
        func needsTextReplacement(with binding: String, current: @autoclosure () -> String) -> Bool {
            if let lastPushedText, lastPushedText == binding { return false }
            return current() != binding
        }

        /// binding の値でビューの本文を差し替えた: 直近に書いた文字列はもうビューの中身ではないので忘れる。残すと、binding が
        /// その文字列に戻ったときに「ビューは既にその内容」と誤って差し替えを省く(issue #2)。
        func didReplaceText() {
            lastPushedText = nil
        }
    }
}
#elseif canImport(UIKit)
extension MarkdownEditorView: UIViewRepresentable {
    public func makeUIView(context: Context) -> MarkdownTextView {
        let textView = MarkdownTextView(theme: theme)
        textView.delegate = context.coordinator
        apply(to: textView)
        applyKeyboardAccessory(to: textView, coordinator: context.coordinator)
        applyHeader(to: textView, coordinator: context.coordinator)
        textView.text = text
        textView.highlightAll()
        textView.showsLineNumbers = showsLineNumbers
        return textView
    }

    public func updateUIView(_ textView: MarkdownTextView, context: Context) {
        context.coordinator.text = $text
        // 本文の差し替えより前にハンドラと解決関数を、後に副作用のある設定を反映する(macOS と同じ理由)。
        applyHandlers(to: textView)
        if context.coordinator.needsTextReplacement(with: text, current: textView.text) {
            context.coordinator.isUpdatingFromSwiftUI = true
            textView.text = text
            textView.highlightAll()
            context.coordinator.didReplaceText()
            context.coordinator.isUpdatingFromSwiftUI = false
        }
        if textView.theme != theme {
            textView.theme = theme
        }
        textView.showsLineNumbers = showsLineNumbers
        applyOptions(to: textView)
        applyKeyboardAccessory(to: textView, coordinator: context.coordinator)
        applyHeader(to: textView, coordinator: context.coordinator)
    }

    /// ヘッダの SwiftUI ビューをホスティングしてテキストビューに載せる(なければ外す)。
    /// 再適用では同じホストを使い回し、内容だけ差し替える。
    @MainActor
    func applyHeader(to textView: MarkdownTextView, coordinator: Coordinator) {
        guard let header else {
            guard coordinator.headerHost != nil else { return }
            coordinator.headerHost = nil
            textView.headerViewController = nil
            return
        }
        let root = headerRootView(for: textView) ?? header
        let host: UIHostingController<AnyView>
        if let existing = coordinator.headerHost {
            existing.rootView = root
            host = existing
        } else {
            host = UIHostingController(rootView: root)
            host.view.backgroundColor = .clear
            // 大きさはテキストビューが決める(固有サイズの制約を張らせない)。スクロールの内容に置くので
            // safe area やキーボードで中身を動かさない。
            host.sizingOptions = []
            host.safeAreaRegions = []
            coordinator.headerHost = host
        }
        // 追従する高さは中身の計測(AutoHeightHeader)がテキストビューに入れるので、ここでは触らない。
        if let headerHeight { textView.headerHeight = headerHeight }
        // 子ビューコントローラとして載せる(SwiftUI のフォーカスがビューコントローラ階層を要する)。
        if textView.headerViewController !== host { textView.headerViewController = host }
    }

    /// アクセサリの SwiftUI ビューをホスティングして inputAccessoryView に付ける(なければ外す)。
    /// 表示中に変わったときは reloadInputViews で反映する。
    @MainActor
    func applyKeyboardAccessory(to textView: MarkdownTextView, coordinator: Coordinator) {
        guard let keyboardAccessory else {
            guard coordinator.accessoryHost != nil else { return }
            coordinator.accessoryHost = nil
            textView.inputAccessoryView = nil
            if textView.isFirstResponder { textView.reloadInputViews() }
            return
        }
        if let host = coordinator.accessoryHost {
            host.rootView = keyboardAccessory
            return
        }
        let host = UIHostingController(rootView: keyboardAccessory)
        host.view.backgroundColor = .clear
        // 高さは SwiftUI の固有サイズから。UIKit は autoresizing を使わない inputAccessoryView の
        // 固有サイズ(自動レイアウト)を尊重する。
        host.sizingOptions = .intrinsicContentSize
        host.view.translatesAutoresizingMaskIntoConstraints = false
        coordinator.accessoryHost = host
        textView.inputAccessoryView = host.view
        if textView.isFirstResponder { textView.reloadInputViews() }
    }

    /// UITextView.sizeThatFits は全文の高さを返すため、デフォルト実装のままだとテキストビューが
    /// コンテンツ全体の高さに引き伸ばされて画面外にはみ出し、スクロールできなくなる。
    /// スクロールビューとして提案サイズをそのまま使う。
    public func sizeThatFits(
        _ proposal: ProposedViewSize, uiView: MarkdownTextView, context: Context
    ) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 320, height: 240))
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    @MainActor
    public final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>
        var isUpdatingFromSwiftUI = false
        /// 直近にビューから binding へ書いた文字列(同一インスタンス判定用)
        var lastPushedText: String?
        /// キーボードアクセサリのホスト(`keyboardAccessory` が設定されているときだけ)
        var accessoryHost: UIHostingController<AnyView>?
        /// ヘッダのホスト(`headerView` が設定されているときだけ)
        var headerHost: UIHostingController<AnyView>?

        init(text: Binding<String>) {
            self.text = text
        }

        public func textViewDidChange(_ textView: UITextView) {
            guard !isUpdatingFromSwiftUI else { return }
            let string = textView.text ?? ""
            lastPushedText = string
            text.wrappedValue = string
        }

        /// binding の値をビューへ書き戻す必要があるか(macOS 版と同じ理由で全文比較を省く)。
        func needsTextReplacement(with binding: String, current: @autoclosure () -> String) -> Bool {
            if let lastPushedText, lastPushedText == binding { return false }
            return current() != binding
        }

        /// binding の値でビューの本文を差し替えた: 直近に書いた文字列はもうビューの中身ではないので忘れる。残すと、binding が
        /// その文字列に戻ったときに「ビューは既にその内容」と誤って差し替えを省く(issue #2)。
        func didReplaceText() {
            lastPushedText = nil
        }

        /// 編集メニューにリンク項目を足す(リンク上のときだけ)
        public func textView(
            _ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            (textView as? MarkdownTextView)?
                .editMenu(forTextIn: range, suggestedActions: suggestedActions)
        }
    }
}
#endif

/// 高さが中身に追従するヘッダ(`headerView(_:)`)のルート。中身をホストの幅で理想の高さに置き(縦は `fixedSize`)、
/// その高さを `onHeightChange` で報告する(初回と、折り返しが変わるなど高さが変わるたび)。ホストの frame の高さは
/// テキストビューが報告された値から決めるので、中身は上端に寄せる(ホストがまだ低くても中身の高さは変わらない)。
struct AutoHeightHeader: View {
    let content: AnyView
    let onHeightChange: (CGFloat) -> Void

    var body: some View {
        // 中身が複数のビュー(Group や ViewBuilder の並び)でも、modifier を要素ごとではなく全体に掛けるために積む。
        VStack(alignment: .leading, spacing: 0) { content }
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                onHeightChange(height)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}
