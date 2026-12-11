#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import LapermCore
import os

/// 画像プレビューの状態機械。destination(URL 文字列)単位でロードを管理し、
/// 出現箇所(ImageReference)単位で表示サイズ・予約高さを提供する。
/// レンジではなく destination をロードのキーにするのは、画像より前方の編集で
/// レンジが平行移動するたびに再ロードが走るのを避けるため。
@MainActor
final class ImagePreviewController {
    enum State: Equatable {
        case loading
        case loaded(PlatformImage)
        case failed
    }

    static let loadingHeight: CGFloat = 80
    static let failedHeight: CGFloat = 44
    /// 画像 1 枚あたりの上下パディング合計
    static let padding: CGFloat = 8
    /// プレースホルダー(loading / failed)の幅上限
    static let placeholderMaxWidth: CGFloat = 240

    var options = ImagePreviewOptions()
    var loader: any ImageLoader = DefaultImageLoader()
    /// ロード完了・失敗で予約高さが変わりうるときに呼ばれる(エンジンが spacing を再適用する)
    var onStateChange: (() -> Void)?

    private static let logger = Logger(subsystem: "LapermEditor", category: "ImagePreview")

    /// 現在プレビュー対象の参照(isEnabled かつテーブル外のみ)
    private(set) var references: [ImageReference] = []
    private var states: [String: State] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]

    /// flush 後に最新の参照一覧を渡す。destination 集合の差分でロードを開始/破棄する。
    func update(references newReferences: [ImageReference]) {
        references = options.isEnabled ? newReferences.filter { !$0.isInsideTable } : []
        let needed = Set(references.map(\.destination))
        for destination in Array(states.keys) where !needed.contains(destination) {
            tasks[destination]?.cancel()
            tasks[destination] = nil
            states[destination] = nil
        }
        for destination in needed where states[destination] == nil {
            startLoad(destination: destination)
        }
    }

    /// baseURL / allowsRemoteImages / loader 変更後に呼ぶ。全状態を破棄して再ロードする。
    func resetLoads() {
        for task in tasks.values { task.cancel() }
        tasks = [:]
        states = [:]
        let current = references
        references = []
        update(references: current)
    }

    /// 失敗した画像だけを読み直す(issue #7)。読めた画像と読み込み中の画像には触れない。読み直すものがあれば true。
    func retryFailedLoads() -> Bool {
        let failed = states.filter { $0.value == .failed }.map(\.key)
        for destination in failed { startLoad(destination: destination) }
        return !failed.isEmpty
    }

    func state(for reference: ImageReference) -> State? {
        states[reference.destination]
    }

    /// 1 画像ぶんの表示サイズ(パディング除く)。containerWidth と maxHeight にフィット。
    func displaySize(for reference: ImageReference, containerWidth: CGFloat) -> CGSize {
        switch states[reference.destination] {
        case .loading, .none:
            return CGSize(
                width: min(containerWidth, Self.placeholderMaxWidth),
                height: Self.loadingHeight)
        case .failed:
            return CGSize(
                width: min(containerWidth, Self.placeholderMaxWidth),
                height: Self.failedHeight)
        case .loaded(let image):
            let size = image.size
            guard size.width > 0, size.height > 0, containerWidth > 0 else {
                return CGSize(
                    width: min(containerWidth, Self.placeholderMaxWidth),
                    height: Self.failedHeight)
            }
            let scale = min(1, containerWidth / size.width, options.maxHeight / size.height)
            return CGSize(width: size.width * scale, height: size.height * scale)
        }
    }

    /// 段落レンジごとの予約高さ(paragraphSpacing 値)。段落内の全画像 + 各 padding。
    /// `availableWidth` は画像ごとの使える幅(既定はコンテナ幅。引用の段落はインデントぶん狭い)。
    func reservedHeights(
        containerWidth: CGFloat,
        availableWidth: (ImageReference) -> CGFloat = { _ in .infinity }
    ) -> [NSRange: CGFloat] {
        var result: [NSRange: CGFloat] = [:]
        for reference in references {
            let width = min(containerWidth, availableWidth(reference))
            let height = displaySize(for: reference, containerWidth: width).height
            result[reference.paragraphRange, default: 0] += height + Self.padding
        }
        return result
    }

    /// ログに出すエラーの説明: ドメインとコードだけ。エラーの文字列には失敗した URL(`NSURLErrorFailingURLStringErrorKey`)が入りうる。
    /// 画像の URL は署名のトークンをクエリに持つことがあるので、ログには伏せて(同じ URL を追えるようハッシュで)しか出さない。
    static func logDescription(of error: any Error) -> String {
        let error = error as NSError
        return "\(error.domain) \(error.code)"
    }

    /// `allowsRemoteImages` に従う URL(http / https)か。file と、ホストの独自スキーム(`ImageLoader.imageURL`)は従わない。
    static func isRemote(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased())
    }

    private func startLoad(destination: String) {
        guard let url = loader.imageURL(forDestination: destination, baseURL: options.baseURL) else {
            Self.logger.info("画像 URL を解決できません: \(destination, privacy: .private(mask: .hash))")
            states[destination] = .failed
            return
        }
        guard !Self.isRemote(url) || options.allowsRemoteImages else {
            Self.logger.info(
                "リモート画像はポリシーにより無効化されています: \(destination, privacy: .private(mask: .hash))")
            states[destination] = .failed
            return
        }
        states[destination] = .loading
        let loader = self.loader
        tasks[destination] = Task { [weak self] in
            let result: State
            do {
                result = .loaded(try await loader.loadImage(for: url))
            } catch {
                Self.logger.error(
                    """
                    画像の読み込みに失敗しました: \(destination, privacy: .private(mask: .hash)) \
                    error=\(Self.logDescription(of: error), privacy: .public)
                    """)
                result = .failed
            }
            guard let self, !Task.isCancelled else { return }
            self.tasks[destination] = nil
            // 編集レース対策: この destination がまだ loading のときだけ反映する
            // (update / resetLoads で破棄済みなら何もしない)
            guard self.states[destination] == .loading else { return }
            self.states[destination] = result
            self.onStateChange?()
        }
    }

    /// テスト用: 状態を直接注入する
    func setStateForTesting(_ state: State, destination: String) {
        states[destination] = state
    }

    /// 適用済みスペーシングの発見用マーカー属性。除去時に「どこに適用したか」を
    /// 座標追跡なしで storage 自身から取り出せるようにする(属性は編集に自動追随する)。
    static let spacingAttribute = NSAttributedString.Key("laperm.imageSpacing")

    /// 予約を載せる土台の段落スタイル(テーマの行間)。nil なら予約解除時に段落スタイルを外す。
    var baseParagraphStyle: NSParagraphStyle?

    /// `base`(行間など)の上に予約高さを paragraphSpacing として重ねた段落スタイル。
    static func spacingStyle(height: CGFloat, base: NSParagraphStyle?) -> NSParagraphStyle {
        let style = (base?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        style.paragraphSpacing = height
        return style
    }

    /// 予約高さを paragraphSpacing として textStorage に反映する。
    /// 実属性編集なので TextKit2 の通常経路で再レイアウトされる
    /// (BlockFragment のような recordEditAction ワークアラウンドは不要)。
    /// 属性のみの編集は .editedAttributes しか発火しないため didProcessEditing の
    /// 文字編集ガードと組み合わせて再入しない。
    func applySpacings(
        contentStorage: NSTextContentStorage,
        containerWidth: CGFloat,
        availableWidth: (ImageReference) -> CGFloat = { _ in .infinity }
    ) {
        guard let storage = contentStorage.textStorage else { return }
        var wanted = reservedHeights(containerWidth: containerWidth, availableWidth: availableWidth)
        // 文書外にはみ出た段落レンジは適用しない(パース結果と storage の不整合の防波堤)
        wanted = wanted.filter { NSMaxRange($0.key) <= storage.length }

        // NSAttributedString の enumerateAttribute は「同じ値」の隣接ランを 1 つに
        // 結合して返す。2 つの画像段落がたまたま同じ予約高さ(例: どちらも loading で
        // 88)だと、段落境界をまたいだ 1 レンジとして報告され、wanted のキー(段落単位の
        // レンジ)とは一致しなくなる。そのレンジを enumerate の戻り値そのものと
        // wanted のキーで単純比較すると常に不一致 = stale 扱いになり、変化がなくても
        // 毎回 remove + re-add の編集トランザクションが走ってしまう。
        // そこで「変化なし」の判定は enumerate の結果ではなく、wanted の各レンジ単位で
        // 個別に行う: そのレンジ全域が同じ値(= 求める高さ)で覆われているかを
        // attribute(at:effectiveRange:) で逐次確認する。
        var unchanged: Set<NSRange> = []
        for (range, height) in wanted where range.length > 0 {
            var covered = true
            var location = range.location
            while location < NSMaxRange(range) {
                var effective = NSRange(location: 0, length: 0)
                let value = storage.attribute(
                    Self.spacingAttribute, at: location, effectiveRange: &effective) as? CGFloat
                guard value == height else {
                    covered = false
                    break
                }
                location = NSMaxRange(effective)
            }
            if covered { unchanged.insert(range) }
        }

        // 既存の spacing 属性のうち、上で「変化なし」と確定した wanted レンジに
        // ちょうど属さない部分を stale として集める。結合ランが unchanged な wanted
        // レンジを複数またぐ場合や、変化した/なくなった段落を含む場合はここで
        // 部分的に取り除かれる(= 隣の unchanged な段落の spacing は保持される)。
        // unchanged は互いに重ならない段落レンジなので位置順に並べ、各ランについては
        // 交差しうる区間だけ二分探索で引く(画像数の二乗にしない)。
        let claimedSorted = unchanged.sorted { $0.location < $1.location }
        var stale: [NSRange] = []
        storage.enumerateAttribute(
            Self.spacingAttribute, in: NSRange(location: 0, length: storage.length)
        ) { value, range, _ in
            guard value != nil else { return }
            var remaining = [range]
            var index = Self.firstIndex(in: claimedSorted, endingAfter: range.location)
            while index < claimedSorted.count, claimedSorted[index].location < NSMaxRange(range) {
                let claimed = claimedSorted[index]
                remaining = remaining.flatMap { Self.subtracting(claimed, from: $0) }
                index += 1
            }
            stale.append(contentsOf: remaining)
        }

        guard !stale.isEmpty || wanted.count > unchanged.count else { return }
        contentStorage.performEditingTransaction {
            for range in stale {
                // 予約を外したら土台(行間)に戻す。土台が無ければ段落スタイルごと外す。
                if let baseParagraphStyle {
                    storage.addAttribute(.paragraphStyle, value: baseParagraphStyle, range: range)
                } else {
                    storage.removeAttribute(.paragraphStyle, range: range)
                }
                storage.removeAttribute(Self.spacingAttribute, range: range)
            }
            for (range, height) in wanted where !unchanged.contains(range) {
                let style = Self.spacingStyle(height: height, base: baseParagraphStyle)
                storage.addAttribute(.paragraphStyle, value: style, range: range)
                storage.addAttribute(Self.spacingAttribute, value: height, range: range)
            }
        }
    }

    /// 位置順・非重複の `ranges` のうち、終端が `location` より後にある最初の要素の添字。
    private static func firstIndex(in ranges: [NSRange], endingAfter location: Int) -> Int {
        var low = 0
        var high = ranges.count
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(ranges[mid]) <= location {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    /// `range` から `subtract` と重なる部分を取り除いた残り。
    /// `subtract` が `range` の内側にあるときは前後 2 つに分かれうる。
    private static func subtracting(_ subtract: NSRange, from range: NSRange) -> [NSRange] {
        let intersection = NSIntersectionRange(range, subtract)
        guard intersection.length > 0 else { return [range] }
        var result: [NSRange] = []
        if intersection.location > range.location {
            result.append(NSRange(
                location: range.location, length: intersection.location - range.location))
        }
        let intersectionEnd = NSMaxRange(intersection)
        let rangeEnd = NSMaxRange(range)
        if intersectionEnd < rangeEnd {
            result.append(NSRange(location: intersectionEnd, length: rangeEnd - intersectionEnd))
        }
        return result
    }
}

