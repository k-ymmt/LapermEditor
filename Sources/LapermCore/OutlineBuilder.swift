import Foundation

/// 見出し 1 件分のアウトライン項目。
public struct OutlineItem: Hashable, Sendable {
    /// 見出しレベル(1...6)
    public var level: Int
    /// マーカー除去済みの見出しテキスト
    public var title: String
    /// 見出し(スパン)の UTF-16 レンジ
    public var headingRange: NSRange
    /// 見出し行頭から、次の同位以上見出しの行頭直前(または文書末尾)まで
    public var sectionRange: NSRange
    /// 折畳時に隠す本体(見出し行の次行頭〜sectionRange 末尾)。本体がなければ length 0
    public var bodyRange: NSRange

    /// 折畳操作のキーとして使う見出し位置
    public var headingLocation: Int { headingRange.location }

    public init(
        level: Int, title: String,
        headingRange: NSRange, sectionRange: NSRange, bodyRange: NSRange
    ) {
        self.level = level
        self.title = title
        self.headingRange = headingRange
        self.sectionRange = sectionRange
        self.bodyRange = bodyRange
    }
}

extension Sequence<OutlineItem> {
    /// `[[Note#見出し]]` の見出しの名前が指す項目。大文字小文字、空白の数、Unicode の正規化の違いは無視する。そのまま一致するものを
    /// 優先し(`filename` は `file_name` より `filename`)、無ければ Syntax Marker(`*` `_` `` ` `` `~`)を除いて比べる。同じ名前が
    /// いくつもあれば文書順で最初のもの。無ければ nil。
    public func first(named name: String) -> OutlineItem? {
        func folded(_ title: String) -> String {
            title.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased().precomposedStringWithCanonicalMapping
        }
        func stripped(_ title: String) -> String { folded(title.filter { !"*_`~".contains($0) }) }
        let exact = folded(name)
        guard !exact.isEmpty else { return nil }
        if let item = first(where: { folded($0.title) == exact }) { return item }
        let loose = stripped(name)
        return loose.isEmpty ? nil : first { stripped($0.title) == loose }
    }
}

/// HighlightPlan の heading スパンと原文からアウトラインを構築する純関数。
public enum OutlineBuilder {
    public static func build(from plan: HighlightPlan, text: String) -> [OutlineItem] {
        let ns = text as NSString
        let headings = plan.spans
            .compactMap { span -> (range: NSRange, level: Int)? in
                guard case .heading(let level) = span.kind else { return nil }
                return (span.range, level)
            }
            .sorted { $0.range.location < $1.range.location }
        return headings.enumerated().map { index, heading in
            let headingLine = ns.lineRange(
                for: NSRange(location: heading.range.location, length: 0))
            let sectionStart = headingLine.location
            // 同位以上(数値が同じか小さい)の次見出しの行頭がセクション終端
            let sectionEnd = headings[(index + 1)...]
                .first { $0.level <= heading.level }
                .map { ns.lineRange(for: NSRange(location: $0.range.location, length: 0)).location }
                ?? ns.length
            // Setext 見出しは 2 行(テキスト行 + 下線行)。本体は見出しレンジ末尾を
            // 含む行の次行頭から。
            let headingEndLine = ns.lineRange(
                for: NSRange(
                    location: max(heading.range.location, NSMaxRange(heading.range) - 1),
                    length: 0))
            let bodyStart = min(NSMaxRange(headingEndLine), sectionEnd)
            return OutlineItem(
                level: heading.level,
                title: title(ofHeadingAt: heading.range, in: ns),
                headingRange: heading.range,
                sectionRange: NSRange(location: sectionStart, length: sectionEnd - sectionStart),
                bodyRange: NSRange(location: bodyStart, length: max(0, sectionEnd - bodyStart))
            )
        }
    }

    /// 見出しテキストからマーカーを除去したタイトル。
    /// ATX: 先頭の `#…`、および空白で区切られた末尾の閉じ `#…` を除去。
    /// Setext: 1 行目(テキスト行)をそのまま使う。
    private static func title(ofHeadingAt range: NSRange, in text: NSString) -> String {
        // 1 行目 = 見出しレンジ先頭を含む行の内容(改行を含まない)。
        // String.split(separator: "\n") は "\r\n" を 1 Character として扱い分割できないため、
        // NSString の行末判定(CR / LF / CRLF / U+2028 等)で切る。
        var contentsEnd = 0
        text.getLineStart(
            nil, end: nil, contentsEnd: &contentsEnd,
            for: NSRange(location: range.location, length: 0))
        let firstLineEnd = min(contentsEnd, NSMaxRange(range))
        let firstLine = text.substring(
            with: NSRange(location: range.location, length: max(0, firstLineEnd - range.location)))
        var body = firstLine.drop(while: { $0 == "#" })
        let trailingHashes = body.reversed().prefix(while: { $0 == "#" }).count
        if trailingHashes > 0 {
            let cut = body.index(body.endIndex, offsetBy: -trailingHashes)
            if cut > body.startIndex, body[body.index(before: cut)] == " " {
                body = body[..<cut]
            }
        }
        return body.trimmingCharacters(in: .whitespaces)
    }
}
