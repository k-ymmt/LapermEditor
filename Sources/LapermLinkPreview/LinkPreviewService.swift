import Foundation
import LapermEditor
import LapermWeb
import Synchronization

/// 標準の `LinkPreviewProvider`: ページの `<head>` を取りにいき、端末にキャッシュする(Laperm ADR 0046 の規則)。
///
/// ```swift
/// MarkdownEditorView(text: $text)
///     .linkPreviewProvider(linkPreviews) // LinkPreviewService(cacheDirectory: …) をアプリで 1 つ持つ
/// ```
///
/// - `http(s)` だけ。Cookie を持たない一時セッション、ブラウザ相当の User-Agent、HTML だけを上限付きで受け取る。
/// - localhost とプライベートなアドレス(`PrivateAddressRule`)には、最初の URL でもリダイレクトの先でも要求を出さない。
///   `og:image` がそこを指していれば画像無しのカードにする。
/// - 同時 4 件まで、同じ URL の要求は 1 つにまとめる。成功(タイトルの無いページを含む)は 7 日ディスクに、失敗は 1 時間
///   メモリに覚える。
/// - 呼び出し側の Task が取り消されると、すぐに nil で戻る(同じ URL を待つ他の Task は待ち続ける)。待つ Task が
///   1 つも残らなければ取得そのものも取り消す。
///
/// カードの画像はこの部品ではなくエディタの `ImageLoader` が読む(その規則は `RemoteImageOptions`)。
nonisolated public final class LinkPreviewService: LinkPreviewProvider {
    static let maxConcurrentFetches = 4

    let cache: LinkPreviewCache
    private let fetcher: LinkPreviewFetcher
    private let limiter: ConcurrencyLimiter

    private typealias Waiter = CheckedContinuation<LinkPreviewMetadata?, Never>
    /// 1 つの URL の取得と、それを待つ呼び出し(それぞれの continuation)。
    private struct Inflight {
        /// どの取得の結果か(取り消された取得の後に同じ URL の新しい取得が始まっていても、古い方が新しい方の待ち手に答えない)。
        var id: UUID
        var task: Task<Void, Never>
        var waiters: [UUID: Waiter]
    }
    private let inflight = Mutex<[String: Inflight]>([:])

    init(
        cache: LinkPreviewCache, fetcher: LinkPreviewFetcher = LinkPreviewFetcher(),
        maxConcurrentFetches: Int = LinkPreviewService.maxConcurrentFetches
    ) {
        self.cache = cache
        self.fetcher = fetcher
        limiter = ConcurrencyLimiter(limit: maxConcurrentFetches)
    }

    /// `cacheDirectory` はこの部品だけが使うフォルダ(Caches の下が向く。無ければ作る。古いファイルはここから消す)。
    /// サンドボックスの無い Mac アプリの Caches は他のアプリと共有なので、bundle ID の下に置く。
    public convenience init(cacheDirectory: URL, policy: LinkPreviewFetchPolicy = LinkPreviewFetchPolicy()) {
        self.init(cache: LinkPreviewCache(directory: cacheDirectory), fetcher: LinkPreviewFetcher(policy: policy))
    }

    public func linkPreview(for url: URL) async -> LinkPreview? {
        guard let metadata = await metadata(for: url) else { return nil }
        return LinkPreview(
            title: metadata.title, description: metadata.description, siteName: metadata.siteName, imageURL: metadata.imageURL)
    }

    static func isWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return !(url.host() ?? "").isEmpty
    }

    /// ページの情報。取れなければ(取りに行かない URL も含めて)nil。
    func metadata(for url: URL) async -> LinkPreviewMetadata? {
        guard Self.isWebURL(url), let host = url.host(), !PrivateAddressRule.isPrivate(host: host) else { return nil }
        let key = LinkPreviewCache.key(for: url)
        // キャッシュの読みはディスクに触る: 呼び出し側(メインアクター)で行わない
        let cached = await Task.detached(priority: .utility) { [cache] in cache.entry(for: key) }.value
        switch cached {
        case .metadata(let metadata): return metadata
        case .failure: return nil
        case .none: break
        }
        let waiter = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: Waiter) in
                inflight.withLock { inflight in
                    if inflight[key] != nil {
                        inflight[key]!.waiters[waiter] = continuation
                    } else {
                        let id = UUID()
                        inflight[key] = Inflight(id: id, task: fetch(url, key: key, id: id), waiters: [waiter: continuation])
                    }
                }
                // 登録より前に取り消されていた(取り消しのハンドラーが空振りした): ここで抜ける
                if Task.isCancelled { leave(key: key, waiter: waiter) }
            }
        } onCancel: {
            leave(key: key, waiter: waiter)
        }
    }

    /// `url` を取りにいき、終わったら待っている呼び出しすべてに答える。ロックの中で呼ばれる(Task を作るだけ)。
    private func fetch(_ url: URL, key: String, id: UUID) -> Task<Void, Never> {
        Task.detached(priority: .utility) { [weak self, fetcher, cache, limiter] in
            let metadata: LinkPreviewMetadata? = await {
                guard await limiter.acquire() else { return nil }
                defer { Task { await limiter.release() } }
                // 枠を待つ間に同じ URL の別の取得が済んでいることがある(2 つの呼び出しが同時に miss を見た): 取りにいく前にもう一度見る
                switch cache.entry(for: key) {
                case .metadata(let metadata): return metadata
                case .failure: return nil
                case .none: break
                }
                do {
                    let metadata = try await fetcher.fetch(url)
                    // 受信後の解析の間に取り消された(待つ人がいなくなった)取得の結果は覚えない
                    guard !Task.isCancelled else { return nil }
                    cache.store(metadata, for: key)
                    return metadata
                } catch {
                    // 取り消しは覚えない: 次に開いたときに取りにいく
                    if !(error is CancellationError), !Task.isCancelled { cache.storeFailure(for: key) }
                    return nil
                }
            }()
            self?.finish(key: key, id: id, with: metadata)
        }
    }

    /// 取得が終わった: 待っている呼び出しすべてに答える。
    private func finish(key: String, id: UUID, with metadata: LinkPreviewMetadata?) {
        let waiters: [Waiter] = inflight.withLock { inflight in
            guard let existing = inflight[key], existing.id == id else { return [] }
            inflight[key] = nil
            return Array(existing.waiters.values)
        }
        for waiter in waiters { waiter.resume(returning: metadata) }
    }

    /// 取り消された呼び出しが待つのをやめる(nil で戻る)。最後の 1 つなら取得も取り消す。答えるのは 1 回だけ
    /// (取り消しのハンドラーと登録の直後の確認の両方から来うる。先に待ち手を外した方だけが答える)。
    private func leave(key: String, waiter: UUID) {
        let (continuation, cancelled): (Waiter?, Task<Void, Never>?) = inflight.withLock { inflight in
            guard var existing = inflight[key], let continuation = existing.waiters.removeValue(forKey: waiter) else {
                return (nil, nil)
            }
            if existing.waiters.isEmpty {
                inflight[key] = nil
                return (continuation, existing.task)
            }
            inflight[key] = existing
            return (continuation, nil)
        }
        continuation?.resume(returning: nil)
        cancelled?.cancel()
    }

    /// テスト用: 進行中の取得の数。
    var inflightCount: Int { inflight.withLock { $0.count } }
}

/// 同時に走る取得の数を抑える(actor で待ち行列を守る)。待っている Task が取り消されたら false で返す。
actor ConcurrencyLimiter {
    private let limit: Int
    private var active = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    /// 枠が取れたら true。取り消されたら false(枠は取っていない)。
    func acquire() async -> Bool {
        if Task.isCancelled { return false }
        if active < limit {
            active += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    func release() {
        if !waiters.isEmpty {
            // 枠はそのまま次の人へ
            let next = waiters.removeFirst()
            next.continuation.resume(returning: true)
        } else {
            active -= 1
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: false)
    }

    var activeCount: Int { active }
}
