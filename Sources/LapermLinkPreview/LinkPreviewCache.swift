import Foundation
import Synchronization

/// Link Preview のキャッシュ(Laperm ADR 0046)。端末の Caches(アプリのコンテナ)に置き、文書の隣には何も書かない。
/// 鍵はフラグメント(`#…`)を除いた URL(`?` は残す)。成功は JSON 1 ファイル / URL で 7 日、失敗はメモリだけで 1 時間
/// (圏外で開いた文書が 7 日間カード無しのまま、を避ける)。ファイルは上限 5,000、超えたら最初の読み書きの前に古いものから消す。
nonisolated final class LinkPreviewCache: Sendable {
    enum Entry: Equatable, Sendable {
        case metadata(LinkPreviewMetadata?)
        /// 1 時間の間は取り直さない
        case failure
    }

    /// ディスクのファイル 1 つ。
    struct Record: Codable {
        var key: String
        var fetchedAt: Date
        /// nil はタイトルの無いページ(カードにしないことを 7 日覚える)
        var metadata: LinkPreviewMetadata?
    }

    static let successLifetime: TimeInterval = 7 * 24 * 60 * 60
    static let failureLifetime: TimeInterval = 60 * 60
    static let maxEntries = 5_000

    let directory: URL
    private let now: @Sendable () -> Date
    private let maxEntries: Int
    private struct State {
        /// 失敗した時刻と記録した順番(同じ時刻の記録を古い順に並べるため)
        var failures: [String: (at: Date, order: UInt64)] = [:]
        var nextOrder: UInt64 = 0
        var pruned = false
    }
    private let state = Mutex(State())
    /// ファイルの読み書きと整理を直列にする(整理が古い日時で判断している間に書かれた新しいファイルを消さない)。
    private let io = Mutex(())
    /// メモリの失敗の記録の上限。超えたら期限切れを捨て、それでも超えていれば古い順に捨てる。
    static let maxFailures = 2_000

    init(directory: URL, maxEntries: Int = LinkPreviewCache.maxEntries, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.maxEntries = maxEntries
        self.now = now
    }

    /// フラグメントを除いた URL(キャッシュの鍵)。
    static func key(for url: URL) -> String {
        if var components = URLComponents(url: url, resolvingAgainstBaseURL: true) {
            components.fragment = nil
            if let string = components.string { return string }
        }
        let string = url.absoluteString
        if let hash = string.firstIndex(of: "#") { return String(string[..<hash]) }
        return string
    }

    /// 覚えているもの。期限切れは無いものとして答え、成功のファイルなら消す。
    func entry(for key: String) -> Entry? {
        pruneIfNeeded()
        let current = now()
        let failure: Bool = state.withLock { state in
            if let failure = state.failures[key] {
                if current.timeIntervalSince(failure.at) < Self.failureLifetime { return true }
                state.failures[key] = nil
            }
            return false
        }
        if failure { return .failure }
        let file = fileURL(for: key)
        return io.withLock { _ -> Entry? in
            guard let data = try? Data(contentsOf: file), let record = try? JSONDecoder().decode(Record.self, from: data),
                  record.key == key
            else { return nil }
            guard current.timeIntervalSince(record.fetchedAt) < Self.successLifetime else {
                try? FileManager.default.removeItem(at: file)
                return nil
            }
            return .metadata(record.metadata)
        }
    }

    /// 取れた(タイトルの無いページも含む)。
    func store(_ metadata: LinkPreviewMetadata?, for key: String) {
        pruneIfNeeded()
        state.withLock { $0.failures[key] = nil }
        let record = Record(key: key, fetchedAt: now(), metadata: metadata)
        guard let data = try? JSONEncoder().encode(record) else { return }
        io.withLock { _ in
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: fileURL(for: key), options: .atomic)
        }
    }

    /// 取れなかった(1 時間はメモリで覚える)。記録が `maxFailures` を超えたら期限切れを捨て、それでも超えていれば古い順に捨てる。
    /// 同じ時刻の記録は記録した順で比べる(時刻だけで並べると、同じ時計の値の間では辞書の順になり、いま記録したものが消えることがあった)。
    func storeFailure(for key: String) {
        let current = now()
        state.withLock { state in
            state.failures[key] = (current, state.nextOrder)
            state.nextOrder &+= 1
            guard state.failures.count > Self.maxFailures else { return }
            state.failures = state.failures.filter { current.timeIntervalSince($0.value.at) < Self.failureLifetime }
            if state.failures.count > Self.maxFailures {
                let oldest = state.failures
                    .sorted { ($0.value.at, $0.value.order) < ($1.value.at, $1.value.order) }
                    .prefix(state.failures.count - Self.maxFailures)
                for (key, _) in oldest { state.failures[key] = nil }
            }
        }
    }

    /// テスト用: メモリの失敗の記録の数。
    var failureCount: Int { state.withLock { $0.failures.count } }

    /// テスト用: メモリの失敗の記録を捨てる。
    func forgetFailures() {
        state.withLock { $0.failures = [:] }
    }

    /// 上限を超えたぶんを古いものから消す(起動後の最初の読み書きの前に 1 回)。期限切れのファイルもそのとき消す。
    func pruneIfNeeded() {
        let shouldPrune: Bool = state.withLock { state in
            guard !state.pruned else { return false }
            state.pruned = true
            return true
        }
        guard shouldPrune else { return }
        prune()
    }

    /// 期限切れを消し、残りが上限を超えていれば古い順に消す。消すのはこのキャッシュの名前(16 進 + `.json`)の通常のファイルだけ。
    /// ディレクトリが symlink なら(別のフォルダを指していれば)何もしない。
    func prune() {
        io.withLock { _ in
            let path = directory.path(percentEncoded: false)
            if let attributes = try? FileManager.default.attributesOfItem(atPath: path),
               attributes[.type] as? FileAttributeType == .typeSymbolicLink { return }
            let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
            guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
            else { return }
            let current = now()
            var dated: [(URL, Date)] = []
            for file in files where Self.isCacheFileName(file.lastPathComponent) {
                let values = try? file.resourceValues(forKeys: Set(keys))
                guard values?.isRegularFile == true else { continue }
                let date = values?.contentModificationDate ?? .distantPast
                if current.timeIntervalSince(date) >= Self.successLifetime {
                    try? FileManager.default.removeItem(at: file)
                } else {
                    dated.append((file, date))
                }
            }
            guard dated.count > maxEntries else { return }
            dated.sort { $0.1 < $1.1 }
            for (file, _) in dated.prefix(dated.count - maxEntries) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// `<16 進>.json` か。
    static func isCacheFileName(_ name: String) -> Bool {
        guard name.hasSuffix(".json") else { return false }
        let stem = name.dropLast(5)
        return !stem.isEmpty && stem.count <= 16 && stem.allSatisfy { $0.isHexDigit && ($0.isNumber || $0.isLowercase) }
    }

    /// 鍵のファイル: 鍵の FNV-1a(64 bit)の 16 進 + `.json`。衝突はファイルの中の鍵で見分ける(鍵が違えば無いものとして扱う)。
    func fileURL(for key: String) -> URL {
        directory.appending(path: "\(Self.fnv1a(key)).json", directoryHint: .notDirectory)
    }

    static func fnv1a(_ string: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }
}
