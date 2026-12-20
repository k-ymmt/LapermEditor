import Foundation

/// 見出し 1 件分のアウトライン項目。
public struct OutlineItem: Hashable, Sendable {
    /// 見出しレベル(1...6)
    public var level: Int
    /// 見出しの書かれたままのテキスト(行頭の `#…` と閉じ `#…` を除き、強調などの記号は残す)。`[[Note#見出し]]` の見出しの
    /// 名前として照合や Link Index に使う。
    public var title: String
    /// 見せるための見出しテキスト: `title` から Live Preview が隠す記号(強調・コード・打ち消し線の記号、リンクの括弧と URL、
    /// Wiki Link の `[[` `]]` と Alias の前)を除いたもの。アウトラインの一覧など、文字だけで見出しを示す所に使う。
    public var displayTitle: String
    /// 見出し(スパン)の UTF-16 レンジ
    public var headingRange: NSRange
    /// 見出し行頭から、次の同位以上見出しの行頭直前(または文書末尾)まで
    public var sectionRange: NSRange
    /// 折畳時に隠す本体(見出し行の次行頭〜sectionRange 末尾)。本体がなければ length 0
    public var bodyRange: NSRange

    /// 折畳操作のキーとして使う見出し位置
    public var headingLocation: Int { headingRange.location }

    /// `displayTitle` を省くと `title` と同じ。
    public init(
        level: Int, title: String, displayTitle: String? = nil,
        headingRange: NSRange, sectionRange: NSRange, bodyRange: NSRange
    ) {
        self.level = level
        self.title = title
        self.displayTitle = displayTitle ?? title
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
        // 見出しの順に進む Live Preview の隠す記号の読み位置(見出しも記号も位置の順なので、一度の走査で済む)
        let markers = plan.concealableMarkers.sorted { $0.location < $1.location }
        var markerIndex = 0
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
            let titleRange = titleRange(ofHeadingAt: heading.range, in: ns)
            while markerIndex < markers.count, NSMaxRange(markers[markerIndex]) <= titleRange.location { markerIndex += 1 }
            return OutlineItem(
                level: heading.level,
                title: ns.substring(with: titleRange),
                displayTitle: displayTitle(of: titleRange, in: ns, markers: markers[markerIndex...]),
                headingRange: heading.range,
                sectionRange: NSRange(location: sectionStart, length: sectionEnd - sectionStart),
                bodyRange: NSRange(location: bodyStart, length: max(0, sectionEnd - bodyStart))
            )
        }
    }

    /// `range` の文字から、そこに掛かる隠す記号を除いて前後の空白を落としたもの。
    private static func displayTitle(of range: NSRange, in text: NSString, markers: ArraySlice<NSRange>) -> String {
        var result = ""
        var cursor = range.location
        for marker in markers {
            guard marker.location < NSMaxRange(range) else { break }
            let start = max(marker.location, range.location)
            if start > cursor { result += text.substring(with: NSRange(location: cursor, length: start - cursor)) }
            cursor = max(cursor, min(NSMaxRange(marker), NSMaxRange(range)))
        }
        if cursor < NSMaxRange(range) {
            result += text.substring(with: NSRange(location: cursor, length: NSMaxRange(range) - cursor))
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// 見出しテキスト(`title`)の UTF-16 レンジ。
    /// ATX: 先頭の `#…`、および空白で区切られた末尾の閉じ `#…` を除去。
    /// Setext: 1 行目(テキスト行)をそのまま使う。前後の空白は含まない。
    private static func titleRange(ofHeadingAt range: NSRange, in text: NSString) -> NSRange {
        // 1 行目 = 見出しレンジ先頭を含む行の内容(改行を含まない)。NSString の行末判定(CR / LF / CRLF / U+2028 等)で切る。
        var contentsEnd = 0
        text.getLineStart(
            nil, end: nil, contentsEnd: &contentsEnd,
            for: NSRange(location: range.location, length: 0))
        var start = range.location
        var end = max(start, min(contentsEnd, NSMaxRange(range)))
        // 以前の `trimmingCharacters(in: .whitespaces)` と同じ空白(U+3000 などの Zs とタブ)を落とす
        func isSpace(_ c: unichar) -> Bool { Unicode.Scalar(c).map(CharacterSet.whitespaces.contains) ?? false }
        while start < end, text.character(at: start) == 0x23 { start += 1 }  // 行頭の `#…`
        // 空白で区切られた末尾の閉じ `#…`
        var hashStart = end
        while hashStart > start, text.character(at: hashStart - 1) == 0x23 { hashStart -= 1 }
        if hashStart < end, hashStart > start, text.character(at: hashStart - 1) == 0x20 { end = hashStart }
        while start < end, isSpace(text.character(at: start)) { start += 1 }
        while end > start, isSpace(text.character(at: end - 1)) { end -= 1 }
        return NSRange(location: start, length: end - start)
    }
}
