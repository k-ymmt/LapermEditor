import Foundation

/// 取りに行かないホスト(Laperm ADR 0046): 文書を開いただけで LAN の管理画面やローカルのサーバに要求が飛ぶのは驚かせる。
/// localhost(`.localhost` も)、`.local`、ループバック、プライベートな IPv4(`10.` / `172.16–31.` / `192.168.`)、
/// リンクローカル(`169.254.`)、IPv6 の `::1` / ULA(`fc` / `fd`)/ リンクローカル(`fe80:`)。
nonisolated public enum PrivateAddressRule {
    /// ホスト名の規則だけで決める。DNS の解決先は見ない。
    public static func isPrivate(host: String) -> Bool {
        // 末尾の `.`(FQDN の書き方)は同じホスト
        var host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        while host.hasSuffix(".") { host.removeLast() }
        if host.isEmpty { return true }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") { return true }
        // 10 進 4 組以外の数値の形(`2130706433`、`0x7f.1`、`0177.0.0.1`、`127.1`)は URLSession が IPv4 として解決する: どこを
        // 指すか読まずに取りに行かない
        if isNonCanonicalIPv4(host) { return true }
        if let octets = ipv4Octets(host) {
            switch octets[0] {
            case 0, 10, 127: return true
            case 169: return octets[1] == 254
            case 172: return (16...31).contains(octets[1])
            case 192: return octets[1] == 168
            default: return false
            }
        }
        if host.contains(":") {
            // IPv6(ゾーン ID は除く)。書き方(`::1` と `0:0:0:0:0:0:0:1`)に依らず 8 組に展開して見る。読めない形は取りに行かない
            let address = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
            guard let groups = ipv6Groups(address) else { return true }
            let leading = groups.prefix(7)
            if leading.allSatisfy({ $0 == 0 }), groups[7] <= 1 { return true }  // `::` と `::1`
            if groups[0] & 0xfe00 == 0xfc00 { return true }  // ULA fc00::/7
            if groups[0] & 0xffc0 == 0xfe80 { return true }  // リンクローカル fe80::/10
            if groups.prefix(5).allSatisfy({ $0 == 0 }), groups[5] == 0xffff {
                // IPv4 を埋め込んだ形(`::ffff:10.0.0.1`)
                let octets = [groups[6] >> 8, groups[6] & 0xff, groups[7] >> 8, groups[7] & 0xff]
                return isPrivate(host: octets.map(String.init).joined(separator: "."))
            }
            return false
        }
        return false
    }

    /// IPv6 のアドレスを 8 組(16 bit)に展開する。`::` は 1 回だけ、末尾に IPv4 の書き方(`::ffff:1.2.3.4`)も許す。読めなければ nil。
    static func ipv6Groups(_ address: String) -> [UInt16]? {
        let halves = address.components(separatedBy: "::")
        guard halves.count <= 2 else { return nil }
        func parse(_ part: String) -> [UInt16]? {
            guard !part.isEmpty else { return [] }
            var groups: [UInt16] = []
            let pieces = part.split(separator: ":", omittingEmptySubsequences: false)
            for (index, piece) in pieces.enumerated() {
                if index == pieces.count - 1, piece.contains("."), let octets = ipv4Octets(String(piece)) {
                    groups.append(UInt16(octets[0] << 8 | octets[1]))
                    groups.append(UInt16(octets[2] << 8 | octets[3]))
                } else {
                    guard piece.count >= 1, piece.count <= 4, let value = UInt16(piece, radix: 16) else { return nil }
                    groups.append(value)
                }
            }
            return groups
        }
        guard let head = parse(halves[0]) else { return nil }
        if halves.count == 1 { return head.count == 8 ? head : nil }
        guard let tail = parse(halves[1]), head.count + tail.count <= 7 else { return nil }
        return head + [UInt16](repeating: 0, count: 8 - head.count - tail.count) + tail
    }

    /// 数字と `0x…` だけでできた 1〜3 組、または 4 組でも 10 進でない形(先頭 0 の 8 進、16 進)か。
    static func isNonCanonicalIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return false }
        var canonical = true
        for part in parts {
            if part.isEmpty { return false }
            if part.hasPrefix("0x") {
                guard part.count > 2, part.dropFirst(2).allSatisfy(\.isHexDigit) else { return false }
                canonical = false
            } else {
                guard part.allSatisfy(\.isNumber) else { return false }
                if part.count > 1, part.hasPrefix("0") { canonical = false }
            }
        }
        return parts.count < 4 || !canonical
    }

    /// `a.b.c.d`(10 進のみ)なら 4 つのオクテット。
    static func ipv4Octets(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isNumber), let value = Int(part), value <= 255 else { return nil }
            octets.append(value)
        }
        return octets
    }
}
