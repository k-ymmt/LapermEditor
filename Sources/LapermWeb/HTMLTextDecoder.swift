import Foundation

/// 取りにいった HTML の文字コードの判定。
/// ヘッダ → `<meta charset>` → UTF-8 → Shift_JIS / EUC-JP → Latin-1 の順に試す。
nonisolated public enum HTMLTextDecoder {
    /// `declaredEncoding` は IANA 名(`Content-Type` の charset)。ページが UTF-8 と宣言していれば、不正なバイトがあっても
    /// ブラウザと同じく置換文字(U+FFFD)を入れて UTF-8 として読む(厳密な復号に失敗して Shift_JIS や Latin-1 に落ちると、
    /// 1 バイトの不正のためにページ全体が文字化けする)。
    public static func decode(_ data: Data, declaredEncoding: String?) -> String? {
        var candidates: [String.Encoding] = []
        if let declared = declaredEncoding.flatMap(encoding(named:)) { candidates.append(declared) }
        if let meta = metaCharset(in: data).flatMap(encoding(named:)) { candidates.append(meta) }
        if candidates.first == .utf8 { return String(decoding: data, as: UTF8.self) }
        candidates += [.utf8, .shiftJIS, .japaneseEUC, .isoLatin1]
        var seen = Set<UInt>()
        for encoding in candidates where seen.insert(encoding.rawValue).inserted {
            if let text = String(data: data, encoding: encoding) { return text }
        }
        return nil
    }

    /// IANA の charset 名 → `String.Encoding`。知らない名前は nil。
    public static func encoding(named name: String) -> String.Encoding? {
        let cfEncoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard cfEncoding != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
    }

    /// 先頭 4 KB の `<meta charset="…">` / `<meta http-equiv="Content-Type" content="…; charset=…">`。コメントの中は見ない
    /// (HTML の encoding prescan と同じ。コメントに書かれた偽の宣言で復号を決めない)。属性ごとに読む: ほかの属性の値に書かれた
    /// `charset=`(`<meta name="description" content="… charset=ISO-8859-1">`)は宣言ではない。
    public static func metaCharset(in data: Data) -> String? {
        let head = String(decoding: data.prefix(4096), as: UTF8.self).replacing(/<!--.*?(-->|$)/.dotMatchesNewlines(), with: "")
        // タグの終わりは引用符の外の `>`(値の中の `>` で切ると、残った値の断片を属性と読み違える)
        for tag in head.matches(of: /<meta\b((?:"[^"]*"|'[^']*'|[^>"'])*)/.ignoresCase()) {
            var attributes: [String: String] = [:]
            for attribute in tag.1.matches(of: /([^\s"'>\/=]+)\s*(?:=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+)))?/) {
                let name = attribute.1.lowercased()
                // 同じ名前の属性が重なれば最初のもの(HTML の属性と同じ)
                if attributes[name] == nil {
                    attributes[name] = String(attribute.2 ?? attribute.3 ?? attribute.4 ?? "")
                }
            }
            if let charset = attributes["charset"]?.trimmingCharacters(in: .whitespaces), !charset.isEmpty {
                return charset
            }
            if attributes["http-equiv"]?.lowercased() == "content-type", let content = attributes["content"],
               let match = content.firstMatch(of: /charset\s*=\s*["']?\s*([A-Za-z0-9_.:-]+)/.ignoresCase())
            {
                return String(match.1)
            }
        }
        return nil
    }
}
