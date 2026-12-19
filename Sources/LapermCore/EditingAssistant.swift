import Foundation

/// 編集操作の結果。UI 層がこれを undo 対応の経路で適用する。
/// replacementRange は現在のテキスト座標、selectedRange は適用後座標。
public struct EditCommand: Equatable, Sendable {
    public var replacementRange: NSRange
    public var replacementString: String
    public var selectedRange: NSRange

    public init(replacementRange: NSRange, replacementString: String, selectedRange: NSRange) {
        self.replacementRange = replacementRange
        self.replacementString = replacementString
        self.selectedRange = selectedRange
    }
}

/// 編集支援の判断を行う純粋関数群(状態を持たない)。
/// 全関数は「判断できない・対象外 = nil(→ 呼び出し側はデフォルト動作)」の規約。
/// 判断は行単位のテキスト走査のみで行い、パーサーには依存しない。
public enum EditingAssistant {
    /// Enter: リスト・引用の自動継続。空項目ならリストから脱出(行内容全体を削除)、空の引用行なら引用を 1 段抜ける。
    /// 引用の中のリスト(`> - item`)は引用の記号ごと継続し、空項目の脱出では引用の記号を残す。
    /// コードブロックの中では呼ばないこと(行単位の走査なので、コードの `- ` もリストに見える)。
    /// 呼び出し側は `newlineKeepingIndent` を使う。
    public static func newline(text: NSString, selection: NSRange) -> EditCommand? {
        guard selection.length == 0, selection.location <= text.length else { return nil }
        let lineRange = text.lineRange(for: NSRange(location: selection.location, length: 0))
        var contentsEnd = 0
        text.getLineStart(
            nil, end: nil, contentsEnd: &contentsEnd,
            for: NSRange(location: lineRange.location, length: 0))
        if let item = ListItemLine.parse(text: text, lineRange: lineRange) {
            // マーカーより前にカーソルがあるときはデフォルト動作(マーカーを分断しない)
            guard selection.location >= item.contentStart else { return nil }
            // 空項目脱出: 本文が空ならインデントごと行内容を削除して空行にする(引用の中なら引用の記号だけ残す)
            if item.contentStart >= contentsEnd {
                return EditCommand(
                    replacementRange: NSRange(
                        location: lineRange.location, length: contentsEnd - lineRange.location),
                    replacementString: item.quote.prefix,
                    selectedRange: NSRange(
                        location: lineRange.location + (item.quote.prefix as NSString).length, length: 0))
            }
            let inserted = "\n" + item.quote.prefix + item.indent + item.continuationMarker
            return EditCommand(
                replacementRange: NSRange(location: selection.location, length: 0),
                replacementString: inserted,
                selectedRange: NSRange(
                    location: selection.location + (inserted as NSString).length, length: 0))
        }
        let quote = QuotePrefix.parse(text: text, lineStart: lineRange.location, contentsEnd: contentsEnd)
        guard !quote.levels.isEmpty, selection.location >= quote.end else { return nil }
        // 空の引用行: 引用を 1 段抜ける(`> ` だけの行は空行に、`> > ` は `> ` に)
        if quote.isBlank(text: text, contentsEnd: contentsEnd) {
            let outer = quote.levels.dropLast().joined()
            return EditCommand(
                replacementRange: NSRange(location: lineRange.location, length: contentsEnd - lineRange.location),
                replacementString: outer,
                selectedRange: NSRange(location: lineRange.location + (outer as NSString).length, length: 0))
        }
        let inserted = "\n" + quote.prefix
        return EditCommand(
            replacementRange: NSRange(location: selection.location, length: 0),
            replacementString: inserted,
            selectedRange: NSRange(location: selection.location + (inserted as NSString).length, length: 0))
    }

    /// Enter(コードブロックの中): 行頭の字下げ(スペース・タブ)を次の行へ引き継ぐ。字下げが無ければ nil。
    /// 字下げの途中にカーソルがあるときは、カーソルより前の分だけを引き継ぐ。
    public static func newlineKeepingIndent(text: NSString, selection: NSRange) -> EditCommand? {
        guard NSMaxRange(selection) <= text.length else { return nil }
        let lineStart = text.lineRange(for: NSRange(location: selection.location, length: 0)).location
        var end = lineStart
        while end < selection.location, isBlank(text.character(at: end)) { end += 1 }
        guard end > lineStart else { return nil }
        let inserted = "\n" + text.substring(with: NSRange(location: lineStart, length: end - lineStart))
        return EditCommand(
            replacementRange: selection,
            replacementString: inserted,
            selectedRange: NSRange(location: selection.location + (inserted as NSString).length, length: 0))
    }

    /// Backspace: カーソルがリスト項目の本文の先頭(マーカーとチェックボックスの直後)にあれば、マーカーごと消す
    /// (インデントと引用の記号は残す)。引用の行で本文の先頭にあれば、引用を 1 段外す。それ以外は nil。
    /// コードブロックの中では呼ばないこと。
    public static func deleteMarker(text: NSString, selection: NSRange) -> EditCommand? {
        guard selection.length == 0, selection.location <= text.length else { return nil }
        let lineRange = text.lineRange(for: NSRange(location: selection.location, length: 0))
        guard selection.location > lineRange.location else { return nil }
        var contentsEnd = 0
        text.getLineStart(
            nil, end: nil, contentsEnd: &contentsEnd,
            for: NSRange(location: lineRange.location, length: 0))
        if let item = ListItemLine.parse(text: text, lineRange: lineRange) {
            guard selection.location == item.contentStart else { return nil }
            return EditCommand(
                replacementRange: NSRange(location: item.markerLocation, length: item.contentStart - item.markerLocation),
                replacementString: "",
                selectedRange: NSRange(location: item.markerLocation, length: 0))
        }
        let quote = QuotePrefix.parse(text: text, lineStart: lineRange.location, contentsEnd: contentsEnd)
        guard let last = quote.levels.last, selection.location == quote.end else { return nil }
        let length = (last as NSString).length
        return EditCommand(
            replacementRange: NSRange(location: quote.end - length, length: length),
            replacementString: "",
            selectedRange: NSRange(location: quote.end - length, length: 0))
    }

    /// インデント単位(スペース 4。番号付きマーカー幅でもネストが常に成立する値)
    private static let indentUnit = "    "

    /// Tab: 選択範囲(またはカーソル行)内のリスト項目行を 1 段深くする。
    /// 番号付きの項目は、深くした先で直前に同じ深さの番号付き項目があればその続きの番号、無ければ 1 に振り直す
    /// (CommonMark では 1 以外で始まる番号付きリストは段落を中断できず、`2. two` の下の `    3. sub` はリストにならない)。
    public static func indent(text: NSString, selection: NSRange) -> EditCommand? {
        changeIndent(text: text, selection: selection, removing: false)
    }

    /// Shift+Tab: 選択範囲(またはカーソル行)内のリスト項目行を 1 段浅くする
    public static func outdent(text: NSString, selection: NSRange) -> EditCommand? {
        changeIndent(text: text, selection: selection, removing: true)
    }

    private static func changeIndent(
        text: NSString, selection: NSRange, removing: Bool
    ) -> EditCommand? {
        guard NSMaxRange(selection) <= text.length else { return nil }
        let linesRange = text.lineRange(for: selection)
        var rebuilt = ""
        var firstDelta: Int?
        var totalDelta = 0
        var foundListLine = false
        // この操作で深くした番号付き項目の最後の番号(引用の記号 + 新しいインデントごと)。複数行をまとめて
        // 深くしたとき、2 行目以降が 1 行目の続きの番号になるように使う。
        var renumbered: [String: Int] = [:]
        var location = linesRange.location
        while location < NSMaxRange(linesRange) {
            let lineRange = text.lineRange(for: NSRange(location: location, length: 0))
            let line = NSMutableString(string: text.substring(with: lineRange))
            var delta = 0
            if let item = ListItemLine.parse(text: text, lineRange: lineRange) {
                foundListLine = true
                let indentOffset = item.indentLocation - lineRange.location
                if removing {
                    // インデントの先頭のタブ 1 個(タブでインデントした項目の 1 段)か、最大 indentUnit 分のスペースを削除
                    let removable = item.indent.first == "\t"
                        ? 1 : item.indent.prefix(indentUnit.count).prefix(while: { $0 == " " }).count
                    if removable > 0 {
                        line.deleteCharacters(in: NSRange(location: indentOffset, length: removable))
                        delta = -removable
                    }
                } else {
                    if let numberRange = item.numberRange {
                        let newIndent = indentUnit + item.indent
                        let key = item.quote.prefix + "\u{0}" + newIndent
                        let number = renumbered[key].map { $0 + 1 }
                            ?? previousNumber(before: lineRange.location, text: text, quotePrefix: item.quote.prefix,
                                              indentWidth: columnWidth(newIndent)).map { $0 + 1 }
                            ?? 1
                        renumbered[key] = number
                        let digits = String(number)
                        line.replaceCharacters(
                            in: NSRange(location: numberRange.location - lineRange.location, length: numberRange.length),
                            with: digits)
                        delta += (digits as NSString).length - numberRange.length
                    }
                    line.insert(indentUnit, at: indentOffset)
                    delta += indentUnit.count
                }
            }
            rebuilt += line as String
            if firstDelta == nil { firstDelta = delta }
            totalDelta += delta
            location = NSMaxRange(lineRange)
        }
        guard foundListLine, rebuilt != text.substring(with: linesRange) else { return nil }
        // 選択範囲の維持: 先頭行の増減分だけ開始位置をずらす。終端は編集後座標へ直接
        // 写像することで、開始側のクランプ分が長さへ漏れて範囲が文字数を超えるのを防ぐ。
        let first = firstDelta ?? 0
        let newLocation = max(linesRange.location, selection.location + first)
        let newEnd = max(newLocation, NSMaxRange(selection) + totalDelta)
        let newLength = newEnd - newLocation
        return EditCommand(
            replacementRange: linesRange,
            replacementString: rebuilt,
            selectedRange: NSRange(location: newLocation, length: newLength))
    }

    /// `location` の行より上で、同じ引用の中・同じ深さ(`indentWidth` 桁)にある直前の番号付き項目の番号。
    /// それより浅い項目・引用の違う行に当たったら、そこで探すのをやめて nil(深くした先の最初の項目)。
    private static func previousNumber(
        before location: Int, text: NSString, quotePrefix: String, indentWidth: Int
    ) -> Int? {
        var lineEnd = location
        var scanned = 0
        while lineEnd > 0, scanned < 500 {
            let lineRange = text.lineRange(for: NSRange(location: lineEnd - 1, length: 0))
            lineEnd = lineRange.location
            scanned += 1
            guard let item = ListItemLine.parse(text: text, lineRange: lineRange) else { continue }
            guard item.quote.prefix == quotePrefix else { return nil }
            let width = columnWidth(item.indent)
            if width < indentWidth { return nil }
            if width == indentWidth { return item.number }
        }
        return nil
    }

    /// インデントの桁数(タブは次の 4 の倍数まで)
    private static func columnWidth(_ indent: String) -> Int {
        indent.reduce(0) { width, character in character == "\t" ? (width / 4 + 1) * 4 : width + 1 }
    }

    static func isBlank(_ character: unichar) -> Bool {
        character == 0x20 || character == 0x09
    }

    /// 囲い込み対象(開き文字 → 閉じ文字)
    private static let wrapPairs: [Character: Character] = [
        "*": "*", "_": "_", "`": "`", "~": "~", "[": "]", "(": ")",
    ]
    /// 自動閉じ対象(強調記号は日本語の文章中で誤発火しやすいため除外)
    private static let autoClosing: Set<Character> = ["`", "[", "("]
    /// タイプオーバー対象の閉じ文字
    private static let closers: Set<Character> = ["`", "]", ")"]

    /// 文字入力: ペア補完(囲い込み・自動閉じ・タイプオーバー)。
    /// タイプオーバーは「置換なし・選択移動のみ」のコマンドを返す。
    public static func insertion(
        text: NSString, selection: NSRange, typing: String
    ) -> EditCommand? {
        guard NSMaxRange(selection) <= text.length,
            typing.count == 1, let character = typing.first else { return nil }
        // 囲い込み: 選択範囲をペアで囲み、内側のテキストを選択したままにする
        if selection.length > 0 {
            guard let closing = wrapPairs[character] else { return nil }
            let selected = text.substring(with: selection)
            return EditCommand(
                replacementRange: selection,
                replacementString: "\(character)\(selected)\(closing)",
                selectedRange: NSRange(location: selection.location + 1, length: selection.length))
        }
        // タイプオーバー: カーソル直後が同じ閉じ文字ならカーソルだけ進める
        // (closers 通過後なので character は必ず ASCII — asciiValue は非 nil)
        if closers.contains(character), selection.location < text.length,
            text.character(at: selection.location) == unichar(character.asciiValue!) {
            return EditCommand(
                replacementRange: NSRange(location: selection.location, length: 0),
                replacementString: "",
                selectedRange: NSRange(location: selection.location + 1, length: 0))
        }
        // 自動閉じ: 閉じ側を挿入してカーソルを間に置く
        if autoClosing.contains(character), let closing = wrapPairs[character] {
            return EditCommand(
                replacementRange: selection,
                replacementString: "\(character)\(closing)",
                selectedRange: NSRange(location: selection.location + 1, length: 0))
        }
        return nil
    }

    /// Backspace: カーソルが空ペア("()" / "[]" / "``")の間にあるときだけ
    /// 両側をまとめて削除する(自動閉じで入った閉じ側を消す対の操作)。
    /// 中身のあるペアや選択ありは nil(通常の削除に任せる)。
    public static func deleteBackward(text: NSString, selection: NSRange) -> EditCommand? {
        guard selection.length == 0,
            selection.location >= 1, selection.location < text.length else { return nil }
        let previous = text.character(at: selection.location - 1)
        let next = text.character(at: selection.location)
        // 対象は自動閉じと同じペアのみ(asciiValue は全対象文字が ASCII なので非 nil)
        for character in autoClosing {
            guard let closing = wrapPairs[character],
                previous == unichar(character.asciiValue!),
                next == unichar(closing.asciiValue!) else { continue }
            return EditCommand(
                replacementRange: NSRange(location: selection.location - 1, length: 2),
                replacementString: "",
                selectedRange: NSRange(location: selection.location - 1, length: 0))
        }
        return nil
    }

    /// クリック: offset がタスク項目のチェックボックス "[ ]" / "[x]" / "[X]" の 3 文字上に
    /// あるときだけ状態文字 1 文字を置換するコマンドを返す。
    /// 置換は同長 1 文字なので、UI 層は適用前の選択範囲をそのまま復元できる。
    public static func toggleCheckbox(text: NSString, at offset: Int) -> EditCommand? {
        guard offset >= 0, offset <= text.length else { return nil }
        let lineRange = text.lineRange(for: NSRange(location: offset, length: 0))
        guard let item = ListItemLine.parse(text: text, lineRange: lineRange),
            let boxLocation = item.checkboxLocation,
            offset >= boxLocation, offset < boxLocation + 3 else { return nil }
        let stateLocation = boxLocation + 1
        let state = text.character(at: stateLocation)
        let isChecked = state == unichar(UnicodeScalar("x").value)
            || state == unichar(UnicodeScalar("X").value)
        return EditCommand(
            replacementRange: NSRange(location: stateLocation, length: 1),
            replacementString: isChecked ? " " : "x",
            selectedRange: NSRange(location: stateLocation, length: 1))
    }

    /// ペースト: テキスト選択中に URL をペーストしたら [選択](URL) へ変換する。
    /// 対象外なら nil(呼び出し側は通常のペーストへフォールバック)。
    /// v1 の制限: 選択が既存リンク記法・コードスパン内かどうかの文脈判定は行わない。
    public static func linkifyPaste(
        text: NSString, selection: NSRange, pasted: String
    ) -> EditCommand? {
        guard selection.length > 0, NSMaxRange(selection) <= text.length else { return nil }
        let selected = text.substring(with: selection)
        // 単一行内の選択のみ(改行またぎのリンクは作らない)。
        // "\r\n" は Swift では 1 Character なので contains("\n") では検出できない
        guard selected.rangeOfCharacter(from: .newlines) == nil else { return nil }
        let url = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isURLShaped(url), !isURLShaped(selected) else { return nil }
        let replacement = "[\(selected)](\(url))"
        return EditCommand(
            replacementRange: selection,
            replacementString: replacement,
            selectedRange: NSRange(
                location: selection.location + (replacement as NSString).length, length: 0))
    }

    /// http(s) URL 形状か: スキームで始まり、空白を含まず、スキームより長い。
    private static func isURLShaped(_ string: String) -> Bool {
        let lower = string.lowercased()
        let scheme = lower.hasPrefix("https://") ? "https://"
            : lower.hasPrefix("http://") ? "http://" : nil
        guard let scheme, string.count > scheme.count else { return false }
        return string.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    }
}

/// 行頭の引用の記号(`> `、`> > ` …)。各段は「最大 3 個のスペース + `>` + 任意の空白 1 個」。
struct QuotePrefix {
    /// 段ごとの記号(行に書かれたまま)
    var levels: [String]
    /// 記号の直後(文書座標)
    var end: Int

    var prefix: String { levels.joined() }

    /// 記号の後ろが空白だけ(または何も無い)か
    func isBlank(text: NSString, contentsEnd: Int) -> Bool {
        var i = end
        while i < contentsEnd {
            guard EditingAssistant.isBlank(text.character(at: i)) else { return false }
            i += 1
        }
        return true
    }

    static func parse(text: NSString, lineStart: Int, contentsEnd: Int) -> QuotePrefix {
        let greaterThan = unichar(UnicodeScalar(">").value)
        var levels: [String] = []
        var i = lineStart
        while true {
            var j = i
            while j < contentsEnd, j - i < 3, text.character(at: j) == 0x20 { j += 1 }
            guard j < contentsEnd, text.character(at: j) == greaterThan else { break }
            j += 1
            if j < contentsEnd, EditingAssistant.isBlank(text.character(at: j)) { j += 1 }
            levels.append(text.substring(with: NSRange(location: i, length: j - i)))
            i = j
        }
        return QuotePrefix(levels: levels, end: i)
    }
}

/// リスト項目行の解析結果。行頭の引用の記号・インデント・マーカー・チェックボックスを走査で検出する。
struct ListItemLine {
    /// 行頭の引用の記号(引用の外なら空)
    var quote: QuotePrefix
    /// 引用の記号の後の空白(スペース/タブ)
    var indent: String
    /// インデントの開始(文書座標。引用の記号の直後)
    var indentLocation: Int
    /// マーカーの開始(文書座標)
    var markerLocation: Int
    /// 番号付きマーカーの番号と、その数字列のレンジ(文書座標)。箇条書きなら nil
    var number: Int?
    var numberRange: NSRange?
    /// 継続時に次行へ挿入するマーカー("- " / "4. " / "- [ ] " など、末尾スペース込み)
    var continuationMarker: String
    /// チェックボックス "[ ]" / "[x]" / "[X]" の文書内オフセット(タスク項目のみ)
    var checkboxLocation: Int?
    /// 本文開始オフセット(マーカーと後続スペースの直後、文書座標)
    var contentStart: Int

    static func parse(text: NSString, lineRange: NSRange) -> ListItemLine? {
        var contentsEnd = 0
        text.getLineStart(
            nil, end: nil, contentsEnd: &contentsEnd,
            for: NSRange(location: lineRange.location, length: 0))
        let space = unichar(UnicodeScalar(" ").value)
        let tab = unichar(UnicodeScalar("\t").value)
        let quote = QuotePrefix.parse(text: text, lineStart: lineRange.location, contentsEnd: contentsEnd)
        var i = quote.end
        while i < contentsEnd, text.character(at: i) == space || text.character(at: i) == tab {
            i += 1
        }
        let indent = text.substring(with: NSRange(location: quote.end, length: i - quote.end))
        guard i < contentsEnd else { return nil }
        let markerLocation = i

        // マーカー: "-" / "*" / "+" または "数字列." / "数字列)"
        let markerText: String
        var number: Int?
        var numberRange: NSRange?
        if bullets.contains(text.character(at: i)) {
            markerText = String(UnicodeScalar(text.character(at: i))!)
            i += 1
        } else if isDigit(text.character(at: i)) {
            var j = i
            var value = 0
            while j < contentsEnd, isDigit(text.character(at: j)) {
                // CommonMark の番号は最大 9 桁。それを超える数字列(ID・電話番号など)は
                // リストではないので、数値を組み立てる前に打ち切る(Int オーバーフロー防止)
                guard j - i < 9 else { return nil }
                value = value * 10 + Int(text.character(at: j) - 48)
                j += 1
            }
            guard j < contentsEnd else { return nil }
            let delimiter = text.character(at: j)
            guard delimiter == unichar(UnicodeScalar(".").value)
                || delimiter == unichar(UnicodeScalar(")").value) else { return nil }
            // 継続マーカーは番号 +1(区切り文字は元の行に合わせる)
            markerText = "\(value + 1)\(String(UnicodeScalar(delimiter)!))"
            number = value
            numberRange = NSRange(location: i, length: j - i)
            i = j + 1
        } else {
            return nil
        }

        // マーカー直後に少なくとも 1 個の空白(スペースかタブ。CommonMark はタブも認める: `-\titem`)が必要
        func isBlank(_ c: unichar) -> Bool { c == space || c == tab }
        guard i < contentsEnd, isBlank(text.character(at: i)) else { return nil }
        while i < contentsEnd, isBlank(text.character(at: i)) { i += 1 }

        // チェックボックス "[ ]" / "[x]" / "[X]"(直後がスペースまたは行末のときのみ)
        var checkboxLocation: Int?
        var continuation = markerText + " "
        if i + 3 <= contentsEnd,
            text.character(at: i) == unichar(UnicodeScalar("[").value),
            text.character(at: i + 2) == unichar(UnicodeScalar("]").value) {
            let state = text.character(at: i + 1)
            let isState = state == space
                || state == unichar(UnicodeScalar("x").value)
                || state == unichar(UnicodeScalar("X").value)
            let followedBySpaceOrEnd = i + 3 == contentsEnd || isBlank(text.character(at: i + 3))
            if isState && followedBySpaceOrEnd {
                checkboxLocation = i
                // タスクはチェック状態に関わらず未チェックで継続する
                continuation += "[ ] "
                i += 3
                while i < contentsEnd, isBlank(text.character(at: i)) { i += 1 }
            }
        }
        return ListItemLine(
            quote: quote,
            indent: indent,
            indentLocation: quote.end,
            markerLocation: markerLocation,
            number: number,
            numberRange: numberRange,
            continuationMarker: continuation,
            checkboxLocation: checkboxLocation,
            contentStart: i)
    }

    private static let bullets: Set<unichar> = [
        unichar(UnicodeScalar("-").value),
        unichar(UnicodeScalar("*").value),
        unichar(UnicodeScalar("+").value),
    ]

    private static func isDigit(_ character: unichar) -> Bool {
        character >= 48 && character <= 57
    }
}
