import Foundation

/// Wiki Link(`[[Note]]` / `[[Note|Alias]]` / `[[Note#見出し]]`)、または Wiki 記法の埋め込み(`![[image.png]]`、Laperm ADR 0054)
/// 1 箇所ぶんの参照情報。解決(どの Note / Attachment か)はエディタの外(ホスト)の仕事で、ここには記法に書かれた文字列だけを持つ。
public struct WikiLinkReference: Hashable, Sendable {
    /// 指す Note のタイトル、または `/` を含む Vault ルートからのパス(前後の空白を除く)。
    /// `[[#見出し]]` のように空なら「同じ Note」を指す。埋め込みでは Attachment の名前(拡張子付き)かパス。
    public var target: String
    /// `#` の後ろの見出し(無ければ nil)。前後の空白は除く。
    public var heading: String?
    /// `|` の後ろの表示文字(無ければ nil)。前後の空白は除く。解決には関わらない。
    public var alias: String?
    /// 記法全体(`[[` から `]]` まで。埋め込みなら `![[` から)の UTF-16 レンジ
    public var range: NSRange
    /// `![[…]]`(Wiki 記法の埋め込み)。拾うのは素の画像の埋め込み(`|` も `#` も無い、画像の拡張子の名前)だけで、ホストが
    /// `.attachment(URL)` に解決すれば `![](…)` と同じ画像のプレビューになる(ADR 0054)。
    public var isEmbed: Bool

    public init(target: String, heading: String? = nil, alias: String? = nil, range: NSRange, isEmbed: Bool = false) {
        self.target = target
        self.heading = heading
        self.alias = alias
        self.range = range
        self.isEmbed = isEmbed
    }

    /// 画像とみなす拡張子(小文字比較)。Laperm の `Attachment.imageFileExtensions`(VaultKit)と同じ一覧を保つこと。
    public static let imageFileExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "tif", "tiff", "bmp", "svg", "avif", "jp2", "ico",
    ]

    /// `name`(ファイル名かパス)が画像の拡張子で終わるか。
    public static func isImageName(_ name: String) -> Bool {
        imageFileExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    /// Live Preview でフォーカスの無い行に見える文字(Alias があれば Alias、無ければ `Note` / `Note#見出し`)。
    public var displayText: String {
        if let alias { return alias }
        if let heading { return target.isEmpty ? "#\(heading)" : "\(target)#\(heading)" }
        return target
    }

    /// `[[target]]` / `[[target#heading]]`(`isEmbed` なら `![[target]]`)を本文に書いたとき、エディタがちょうどその target と heading の
    /// Wiki Link として読むか(前後の空白は無視)。補完の候補を作るホストが、確定してもリンクにならない、または別の先を指す題名や
    /// 見出しを外す(別の書き方に替える)ために使う。`[` `]` 改行や、題名の `|` `#`、`^` で始まる見出し(ブロック参照)に加えて、
    /// 強調やコードの記号で文字が分かれるもの(`a*b*`)も false になる: 規則を写さず、エディタと同じパーサに読ませて決める。
    /// 同じ文書の見出し(`[[#見出し]]`)は target を空にする。記法だけを見るので、入れる先の文書に `[target]: URL` の参照定義がある
    /// 場合(`[[target]]` が参照リンクになる)までは分からない。
    public static func canLink(target: String, heading: String? = nil, isEmbed: Bool = false) -> Bool {
        let inner = heading.map { "\(target)#\($0)" } ?? target
        let text = "\(isEmbed ? "!" : "")[[\(inner)]]"
        let links = MarkdownParser().highlightPlan(for: text).wikiLinks
        guard links.count == 1, let link = links.first else { return false }
        return link.range == NSRange(location: 0, length: (text as NSString).length)
            && link.isEmbed == isEmbed && link.alias == nil
            && link.target == target.trimmingCharacters(in: .whitespaces)
            && link.heading == heading?.trimmingCharacters(in: .whitespaces)
    }

    /// `[[` と `]]` の間の文字列を分解する。`[`、`]`、改行を含むもの、`|` の左が空(`[[|x]]`)、
    /// 全体が空、ブロック参照(`#^id`)は Wiki Link として扱わず nil。
    /// `unescapesPipes` はテーブルのセルの中(GFM はセル内の `|` を `\|` と書く)で、意味の上では `\|` を `|` として扱う。
    /// レンジは原文のまま。
    static func parse(inner rawInner: String, range: NSRange, unescapesPipes: Bool = false) -> WikiLinkReference? {
        let inner = unescapesPipes ? rawInner.replacingOccurrences(of: "\\|", with: "|") : rawInner
        guard !inner.contains("["), !inner.contains("]"), !inner.contains("\n"), !inner.contains("\r") else { return nil }
        var alias: String?
        var head = Substring(inner)
        if let pipe = inner.firstIndex(of: "|") {
            head = inner[..<pipe]
            alias = inner[inner.index(after: pipe)...].trimmingCharacters(in: .whitespaces)
        }
        var heading: String?
        var target = head
        if let hash = head.firstIndex(of: "#") {
            target = head[..<hash]
            let rest = head[head.index(after: hash)...].trimmingCharacters(in: .whitespaces)
            if rest.hasPrefix("^") { return nil }
            heading = rest
        }
        let trimmedTarget = target.trimmingCharacters(in: .whitespaces)
        if trimmedTarget.isEmpty, heading == nil { return nil }
        if trimmedTarget.isEmpty, heading?.isEmpty == true { return nil }
        // `[[Note|]]` は Alias 無しとして扱う(空の Alias は表示文字が消える)
        if alias?.isEmpty == true { alias = nil }
        return WikiLinkReference(target: trimmedTarget, heading: heading, alias: alias, range: range)
    }
}
