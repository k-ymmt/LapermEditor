import Foundation

/// `<head>` から読んだもの。値は実体参照を戻し、空白を 1 つにまとめ、前後を削ったもの(空なら無い)。
struct HTMLHead: Hashable, Sendable {
    /// `<title>`
    var title: String?
    /// `<meta name="description">`
    var metaDescription: String?
    /// `<meta property="og:…">`(キーは小文字。同じキーは最初のものを採る)
    var openGraph: [String: String] = [:]

    init(title: String? = nil, metaDescription: String? = nil, openGraph: [String: String] = [:]) {
        self.title = title
        self.metaDescription = metaDescription
        self.openGraph = openGraph
    }
}

/// HTML の `<head>` だけを舐める手書きのスキャナ(Laperm ADR 0046)。タグと属性を読み、`<title>` と `<meta>` を拾い、`<body>` に
/// 入ったら(または `</head>` で)止める。`<script>` / `<style>` の中身とコメントは飛ばす。DOM は作らない(タイトルと
/// 説明を読むだけには重い)。
nonisolated enum HTMLHeadScanner {
    static func scan(_ html: String) -> HTMLHead {
        var head = HTMLHead()
        let scalars = Array(html.unicodeScalars)
        var i = 0
        let count = scalars.count

        func lowercased(_ range: Range<Int>) -> String {
            String(String.UnicodeScalarView(scalars[range])).lowercased()
        }
        func matches(_ keyword: String, at index: Int) -> Bool {
            let k = Array(keyword.unicodeScalars)
            guard index + k.count <= count else { return false }
            for (offset, scalar) in k.enumerated() where lowercaseASCII(scalars[index + offset]) != scalar { return false }
            return true
        }
        /// 終了タグの位置。名前が続くもの(`</script-demo>`)は終了タグではない。
        func index(of keyword: String, from start: Int) -> Int? {
            let length = keyword.unicodeScalars.count
            var j = start
            while j < count {
                if scalars[j] == "<", matches(keyword, at: j),
                   j + length >= count || scalars[j + length] == ">" || scalars[j + length] == "/"
                   || scalars[j + length].properties.isWhitespace { return j }
                j += 1
            }
            return nil
        }

        while i < count {
            guard scalars[i] == "<" else {
                i += 1
                continue
            }
            // コメント、CDATA、処理命令、宣言(中の `<meta>` のような文字列を拾わない)
            if matches("<!--", at: i) {
                guard let end = find("-->", from: i + 4) else { break }
                i = end + 3
                continue
            }
            if matches("<![cdata[", at: i) {
                guard let end = find("]]>", from: i + 9) else { break }
                i = end + 3
                continue
            }
            if matches("<?", at: i) {
                guard let end = find("?>", from: i + 2) else { break }
                i = end + 2
                continue
            }
            if matches("<!", at: i) {
                guard let end = find(">", from: i + 2) else { break }
                i = end + 1
                continue
            }
            // 本文に入ったら終わり
            if matches("<body", at: i) || matches("</head", at: i) { break }
            // script / style の中身は飛ばす
            if matches("<script", at: i) {
                guard let close = index(of: "</script", from: i + 7) else { break }
                i = close + 8
                continue
            }
            if matches("<style", at: i) {
                guard let close = index(of: "</style", from: i + 6) else { break }
                i = close + 7
                continue
            }
            if matches("<title", at: i), i + 6 < count, scalars[i + 6] == ">" || scalars[i + 6].properties.isWhitespace {
                // 開始タグの終わりは属性(引用符の中の `>` を含む)を読んで決める
                let contentStart = parseAttributes(from: i + 6).1
                guard contentStart < count, let close = index(of: "</title", from: contentStart) else { break }
                if head.title == nil {
                    head.title = collapsingWhitespace(decodingEntities(String(String.UnicodeScalarView(scalars[contentStart..<close]))))
                }
                i = close + 7
                continue
            }
            if matches("<meta", at: i), i + 5 < count, scalars[i + 5].properties.isWhitespace || scalars[i + 5] == "/" {
                let (attributes, end) = parseAttributes(from: i + 5)
                // 属性の値は `parseAttributes` が実体参照を戻してある: ここでは空白だけ整える(二度戻すと `&amp;amp;` が `&` になる)
                if let content = attributes["content"].flatMap(collapsingWhitespace) {
                    if let property = attributes["property"]?.lowercased(), property.hasPrefix("og:"), head.openGraph[property] == nil {
                        head.openGraph[property] = content
                    } else if let name = attributes["name"]?.lowercased() {
                        if name == "description", head.metaDescription == nil {
                            head.metaDescription = content
                        } else if name.hasPrefix("og:"), head.openGraph[name] == nil {
                            // `name="og:title"` と書くサイトもある
                            head.openGraph[name] = content
                        }
                    }
                }
                i = end
                continue
            }
            // 他のタグ(開始 / 終了)は属性を読んで終わりまで飛ばす(引用符の中の `>` や `<meta …>` をタグとして読まない)
            if i + 1 < count, scalars[i + 1] == "/" || isASCIILetter(scalars[i + 1]) {
                var j = i + 1
                while j < count, !scalars[j].properties.isWhitespace, scalars[j] != ">", scalars[j] != "/" { j += 1 }
                i = parseAttributes(from: j).1
                continue
            }
            i += 1
        }
        return head

        /// `keyword` が次に現れる位置(タグの外の文字列として)。
        func find(_ keyword: String, from start: Int) -> Int? {
            let k = Array(keyword.unicodeScalars)
            guard k.count <= count else { return nil }
            var j = start
            while j + k.count <= count {
                var hit = true
                for (offset, scalar) in k.enumerated() where scalars[j + offset] != scalar {
                    hit = false
                    break
                }
                if hit { return j }
                j += 1
            }
            return nil
        }

        /// タグの属性(名前は小文字、値は実体参照を戻したもの)と、タグの `>` の次の位置。
        func parseAttributes(from start: Int) -> ([String: String], Int) {
            var attributes: [String: String] = [:]
            var j = start
            while j < count {
                let c = scalars[j]
                if c == ">" { return (attributes, j + 1) }
                if c == "/" && j + 1 < count && scalars[j + 1] == ">" { return (attributes, j + 2) }
                if c.properties.isWhitespace || c == "/" {
                    j += 1
                    continue
                }
                // 属性名
                let nameStart = j
                while j < count, !scalars[j].properties.isWhitespace, scalars[j] != "=", scalars[j] != ">", scalars[j] != "/" { j += 1 }
                let name = lowercased(nameStart..<j)
                while j < count, scalars[j].properties.isWhitespace { j += 1 }
                guard j < count, scalars[j] == "=" else {
                    if attributes[name] == nil { attributes[name] = "" }
                    continue
                }
                j += 1
                while j < count, scalars[j].properties.isWhitespace { j += 1 }
                guard j < count else { break }
                let value: String
                if scalars[j] == "\"" || scalars[j] == "'" {
                    let quote = scalars[j]
                    let valueStart = j + 1
                    j = valueStart
                    while j < count, scalars[j] != quote { j += 1 }
                    value = String(String.UnicodeScalarView(scalars[valueStart..<min(j, count)]))
                    j = min(j + 1, count)
                } else {
                    let valueStart = j
                    while j < count, !scalars[j].properties.isWhitespace, scalars[j] != ">" { j += 1 }
                    value = String(String.UnicodeScalarView(scalars[valueStart..<j]))
                }
                if attributes[name] == nil { attributes[name] = decodingEntities(value) }
            }
            return (attributes, count)
        }
    }

    private static func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool {
        (0x41...0x5A).contains(scalar.value) || (0x61...0x7A).contains(scalar.value)
    }

    private static func lowercaseASCII(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        guard scalar.value >= 0x41, scalar.value <= 0x5A else { return scalar }
        return Unicode.Scalar(scalar.value + 0x20)!
    }

    /// 空白(改行を含む)を 1 つにまとめ、前後を削る。空なら nil。
    static func collapsingWhitespace(_ text: String) -> String? {
        let collapsed = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        return collapsed.isEmpty ? nil : collapsed
    }

    /// テスト用: 実体参照を戻してから空白を整える(`<title>` の中身と同じ扱い)。
    static func normalized(_ text: String) -> String? {
        collapsingWhitespace(decodingEntities(text))
    }

    /// 数値文字参照の置換(HTML の規則の要点): 0、サロゲート、範囲外は U+FFFD、C1 制御文字(0x80–0x9F)は Windows-1252 の文字。
    static func numericReference(_ value: UInt32) -> String {
        if value == 0 || value > 0x10FFFF || (0xD800...0xDFFF).contains(value) { return "\u{FFFD}" }
        if (0x80...0x9F).contains(value), let mapped = windows1252[Int(value - 0x80)] { return mapped }
        guard let scalar = Unicode.Scalar(value) else { return "\u{FFFD}" }
        return String(Character(scalar))
    }

    /// 0x80–0x9F を Windows-1252 で読んだ文字(未定義の位置は nil = そのまま)。
    private static let windows1252: [String?] = [
        "€", nil, "‚", "ƒ", "„", "…", "†", "‡", "ˆ", "‰", "Š", "‹", "Œ", nil, "Ž", nil,
        nil, "‘", "’", "“", "”", "•", "–", "—", "˜", "™", "š", "›", "œ", nil, "ž", "Ÿ",
    ]

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}", "copy": "©", "reg": "®",
        "hellip": "…", "mdash": "—", "ndash": "–", "laquo": "«", "raquo": "»", "lsquo": "‘", "rsquo": "’", "ldquo": "“",
        "rdquo": "”", "middot": "·", "bull": "•", "trade": "™", "euro": "€", "yen": "¥", "pound": "£",
    ]

    /// 実体参照の名前(`&` と `;` の間)の最大の長さ。`;` はこの範囲でしか探さない(`&` だらけの文字列で二乗にしない)。
    static let maxEntityNameLength = 10

    /// `&amp;` などの名前付き実体参照と `&#NNN;` / `&#xHH;` を戻す。知らないものはそのまま。
    static func decodingEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = ""
        result.reserveCapacity(text.utf8.count)
        var remainder = Substring(text)
        while let amp = remainder.firstIndex(of: "&") {
            result += remainder[..<amp]
            let afterAmp = remainder[remainder.index(after: amp)...]
            guard let semicolon = afterAmp.prefix(maxEntityNameLength + 1).firstIndex(of: ";") else {
                result.append("&")
                remainder = afterAmp
                continue
            }
            let name = afterAmp[..<semicolon]
            var decoded: String?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                decoded = UInt32(name.dropFirst(2), radix: 16).map(numericReference)
            } else if name.hasPrefix("#") {
                decoded = UInt32(name.dropFirst(1)).map(numericReference)
            } else {
                decoded = namedEntities[String(name)]
            }
            if let decoded {
                result += decoded
                remainder = afterAmp[afterAmp.index(after: semicolon)...]
            } else {
                result.append("&")
                remainder = afterAmp
            }
        }
        result += remainder
        return result
    }
}
