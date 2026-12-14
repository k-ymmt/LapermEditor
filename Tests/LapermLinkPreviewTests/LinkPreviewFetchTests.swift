import Foundation
import LapermEditor
import Synchronization
import Testing
@testable import LapermLinkPreview

/// `URLProtocol` でサーバーの代わりをする。応答は URL ごとに登録し、URL ごとの `delay`
/// で応答を遅らせられる(同時数と取り消しのテスト。テストは並列に走るので遅延も URL ごと)。
nonisolated class StubProtocol: URLProtocol, @unchecked Sendable {
    typealias Response = (status: Int, headers: [String: String], body: Data, delay: TimeInterval)
    private static let state = Mutex<(responses: [URL: Response], requests: [URLRequest])>(([:], []))
    /// 要求が始まった / 応答を返した(同時数を数えるサブクラスの継ぎ目。テストは並列に走るので、数えるのはそのテスト専用の
    /// サブクラスだけ)。
    class func noteRequestStarted() {}
    class func noteRequestDelivered() {}

    static func respond(to url: URL, with response: Response) {
        state.withLock { $0.responses[url] = response }
    }

    static func requests(for url: URL) -> [URLRequest] {
        state.withLock { $0.requests.filter { $0.url == url } }
    }

    static func html(_ body: String, charset: String? = "utf-8", delay: TimeInterval = 0) -> Response {
        (200, ["Content-Type": charset.map { "text/html; charset=\($0)" } ?? "text/html"], Data(body.utf8), delay)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private let cancelled = Mutex(false)

    override func startLoading() {
        let request = self.request
        let stub = Self.state.withLock { state -> Response? in
            state.requests.append(request)
            return request.url.flatMap { state.responses[$0] }
        }
        guard let url = request.url, let stub else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let deliver = { [self] in
            type(of: self).noteRequestDelivered()
            guard !cancelled.withLock({ $0 }) else { return }
            let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: stub.headers)!
            if (300 ..< 400).contains(stub.status), let location = stub.headers["Location"], let target = URL(string: location, relativeTo: url) {
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target.absoluteURL), redirectResponse: response)
                // 追う(URLSession が `stopLoading` を呼ぶ)なら以下は捨てられる。追わない(`followRedirect` が false)なら、本物の
                // サーバと同じく 3xx の応答そのものが最終の応答として届く
                guard !cancelled.withLock({ $0 }) else { return }
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: stub.body)
            client?.urlProtocolDidFinishLoading(self)
        }
        type(of: self).noteRequestStarted()
        if stub.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + stub.delay, execute: deliver)
        } else {
            deliver()
        }
    }

    override func stopLoading() { cancelled.withLock { $0 = true } }
}

/// 同時数の上限のテスト専用: 応答を遅らせている間の同時の要求数と、その最大を数える。
nonisolated final class CountingStubProtocol: StubProtocol, @unchecked Sendable {
    private static let active = Mutex<(now: Int, peak: Int)>((0, 0))
    static var peakActive: Int { active.withLock { $0.peak } }

    override class func noteRequestStarted() {
        active.withLock { state in
            state.now += 1
            state.peak = max(state.peak, state.now)
        }
    }

    override class func noteRequestDelivered() {
        active.withLock { $0.now -= 1 }
    }
}

private func fetcher(maxBytes: Int = 512_000) -> LinkPreviewFetcher {
    var policy = LinkPreviewFetchPolicy()
    policy.maxBytes = maxBytes
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubProtocol.self]
    return LinkPreviewFetcher(policy: policy, configuration: configuration)
}

private func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "LapermLinkPreviewTests-\(UUID().uuidString)", directoryHint: .isDirectory)
}

@Test func theFetcherReadsTheHeadWithABrowserUserAgentFollowsRedirectsAndUsesTheFinalHost() async throws {
    let url = URL(string: "https://short.example/x")!
    let final = URL(string: "https://www.example.com/post")!
    StubProtocol.respond(to: url, with: (302, ["Location": final.absoluteString], Data(), 0))
    StubProtocol.respond(to: final, with: StubProtocol.html("<html><head><title>日本語のページ</title><meta name=\"description\" content=\"説明\"><meta property=\"og:image\" content=\"/a.png\"></head><body>…</body></html>"))
    let metadata = try #require(try await fetcher().fetch(url))
    #expect(metadata == LinkPreviewMetadata(title: "日本語のページ", description: "説明", siteName: "www.example.com", imageURL: URL(string: "https://www.example.com/a.png")))
    let request = try #require(StubProtocol.requests(for: url).first)
    #expect(request.value(forHTTPHeaderField: "User-Agent")?.contains("Safari") == true)
    #expect(request.value(forHTTPHeaderField: "Accept")?.hasPrefix("text/html") == true)

    // 文字コードはヘッダ → meta → UTF-8 → Shift_JIS(`HTMLTextDecoder`)
    let sjis = URL(string: "https://example.jp/sjis")!
    let body = try #require("<html><head><title>宣言なし</title></head><body></body></html>".data(using: .shiftJIS))
    StubProtocol.respond(to: sjis, with: (200, ["Content-Type": "text/html"], body, 0))
    #expect(try await fetcher().fetch(sjis)?.title == "宣言なし")
    // タイトルの無いページは nil(エラーではない)
    let untitled = URL(string: "https://example.com/untitled")!
    StubProtocol.respond(to: untitled, with: StubProtocol.html("<html><head></head><body>no title</body></html>"))
    #expect(try await fetcher().fetch(untitled) == nil)
}

@Test func nonHTMLErrorsOversizedPagesAndPrivateAddressesAreRefused() async throws {
    let pdf = URL(string: "https://example.com/file.pdf")!
    StubProtocol.respond(to: pdf, with: (200, ["Content-Type": "application/pdf"], Data([0x25, 0x50, 0x44, 0x46]), 0))
    await #expect(throws: LinkPreviewFetchError.notHTML("application/pdf")) { try await fetcher().fetch(pdf) }
    let missing = URL(string: "https://example.com/missing")!
    StubProtocol.respond(to: missing, with: (404, ["Content-Type": "text/html"], Data("<html><head><title>nope</title></head></html>".utf8), 0))
    await #expect(throws: LinkPreviewFetchError.httpStatus(404)) { try await fetcher().fetch(missing) }
    let big = URL(string: "https://example.com/big")!
    StubProtocol.respond(to: big, with: StubProtocol.html("<html><head><title>big</title></head>" + String(repeating: "a", count: 2000)))
    await #expect(throws: LinkPreviewFetchError.tooLarge) { try await fetcher(maxBytes: 1000).fetch(big) }
    await #expect(throws: LinkPreviewFetchError.notWebURL) { try await fetcher().fetch(URL(string: "ftp://example.com/x")!) }
    await #expect(throws: LinkPreviewFetchError.notWebURL) { try await fetcher().fetch(URL(string: "file:///etc/hosts")!) }
    // プライベートなアドレスは要求そのものを出さない
    let local = URL(string: "http://192.168.1.1/admin")!
    await #expect(throws: LinkPreviewFetchError.privateAddress) { try await fetcher().fetch(local) }
    #expect(StubProtocol.requests(for: local).isEmpty)
    // リダイレクトの先がプライベートなら追わない(その先には要求が 1 つも届かない): 3xx が最終の応答になって状態コードで断る
    let bounce = URL(string: "https://example.com/bounce")!
    let router = URL(string: "http://10.0.0.5/")!
    StubProtocol.respond(to: bounce, with: (302, ["Location": router.absoluteString], Data(), 0))
    StubProtocol.respond(to: router, with: StubProtocol.html("<title>router</title>"))
    await #expect(throws: LinkPreviewFetchError.httpStatus(302)) { try await fetcher().fetch(bounce) }
    #expect(StubProtocol.requests(for: router).isEmpty, "the private target never receives a request")
    // 公開 → プライベート → 公開の鎖も、プライベートの手前で止まる
    let chain = URL(string: "https://example.com/chain")!
    let hop = URL(string: "http://192.168.0.1/hop")!
    StubProtocol.respond(to: chain, with: (302, ["Location": hop.absoluteString], Data(), 0))
    StubProtocol.respond(to: hop, with: (302, ["Location": "https://example.com/final"], Data(), 0))
    StubProtocol.respond(to: URL(string: "https://example.com/final")!, with: StubProtocol.html("<title>final</title>"))
    await #expect(throws: LinkPreviewFetchError.httpStatus(302)) { try await fetcher().fetch(chain) }
    #expect(StubProtocol.requests(for: hop).isEmpty)
    #expect(StubProtocol.requests(for: URL(string: "https://example.com/final")!).isEmpty)
}

private func service(directory: URL, maxConcurrent: Int = 4, protocolClass: AnyClass = StubProtocol.self) -> LinkPreviewService {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [protocolClass]
    return LinkPreviewService(
        cache: LinkPreviewCache(directory: directory), fetcher: LinkPreviewFetcher(configuration: configuration), maxConcurrentFetches: maxConcurrent)
}

@Test func theServiceCachesSuccessesAndFailuresAndSkipsURLsItMustNotFetch() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = service(directory: directory)
    let url = URL(string: "https://example.com/cached?q=1#top")!
    let withoutFragment = URL(string: "https://example.com/cached?q=1")!
    StubProtocol.respond(to: withoutFragment, with: StubProtocol.html("<title>Cached</title>"))
    StubProtocol.respond(to: url, with: StubProtocol.html("<title>Cached</title>"))
    #expect(await service.metadata(for: url)?.title == "Cached")
    // 2 回目はキャッシュ(フラグメントの違う URL も同じ鍵)、要求は 1 回だけ
    #expect(await service.metadata(for: URL(string: "https://example.com/cached?q=1#other")!)?.title == "Cached")
    #expect(await service.metadata(for: withoutFragment)?.title == "Cached")
    #expect(StubProtocol.requests(for: url).count + StubProtocol.requests(for: withoutFragment).count == 1)
    // 別のインスタンス(次の起動)もディスクから読む
    #expect(await LinkPreviewService(cache: LinkPreviewCache(directory: directory)).metadata(for: withoutFragment)?.title == "Cached")
    // 公開の入口: 渡したフォルダそのものを使い、`LinkPreviewProvider` として答える
    let provider: any LinkPreviewProvider = LinkPreviewService(cacheDirectory: directory)
    #expect(await provider.linkPreview(for: withoutFragment)?.title == "Cached")

    // 失敗は 1 時間覚えて取り直さない
    let missing = URL(string: "https://example.com/gone")!
    StubProtocol.respond(to: missing, with: (404, ["Content-Type": "text/html"], Data(), 0))
    #expect(await service.metadata(for: missing) == nil)
    #expect(await service.metadata(for: missing) == nil)
    #expect(StubProtocol.requests(for: missing).count == 1)
    #expect(service.cache.entry(for: LinkPreviewCache.key(for: missing)) == .failure)

    // 取りに行かないもの: http(s) 以外、プライベートなアドレス(要求ゼロ、キャッシュにも書かない)
    let local = URL(string: "http://localhost:8080/")!
    #expect(await service.metadata(for: local) == nil)
    #expect(await service.metadata(for: URL(string: "mailto:a@example.com")!) == nil)
    #expect(StubProtocol.requests(for: local).isEmpty)
    #expect(service.cache.entry(for: LinkPreviewCache.key(for: local)) == nil)
}

@Test func concurrentRequestsForTheSameURLShareOneFetchAndTheLimitIsFourAtATime() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = service(directory: directory, maxConcurrent: 2, protocolClass: CountingStubProtocol.self)
    let urls = (0..<6).map { URL(string: "https://example.com/many/\($0)")! }
    for url in urls { StubProtocol.respond(to: url, with: StubProtocol.html("<title>\(url.lastPathComponent)</title>", delay: 0.2)) }
    let titles = await withTaskGroup(of: String?.self, returning: [String?].self) { group in
        for url in urls + [urls[0], urls[0]] {
            group.addTask { await service.metadata(for: url)?.title }
        }
        var result: [String?] = []
        for await title in group { result.append(title) }
        return result
    }
    #expect(Set(titles.compactMap { $0 }) == Set(urls.map(\.lastPathComponent)))
    #expect(StubProtocol.requests(for: urls[0]).count == 1, "the same URL is fetched once")
    // 6 件を同時に頼んでも、サーバに同時に届いているのは上限の 2 件まで(応答を遅らせている間に数える)
    #expect(CountingStubProtocol.peakActive == 2, "\(CountingStubProtocol.peakActive)")
    #expect(service.inflightCount == 0)
}

@Test func cancellingTheLastWaiterCancelsTheFetchAndRemembersNothing() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = service(directory: directory)
    let url = URL(string: "https://example.com/slow")!
    StubProtocol.respond(to: url, with: StubProtocol.html("<title>Slow</title>", delay: 3))
    let task = Task { await service.metadata(for: url) }
    // 取得が始まるまで(キャッシュを見てから登録する)を待つ。決まった時間だけ眠ると、負荷の高い機械では登録の前に数えてしまう
    for _ in 0..<400 where service.inflightCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(service.inflightCount == 1)
    task.cancel()
    #expect(await task.value == nil)
    for _ in 0..<50 where service.inflightCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(service.inflightCount == 0)
    // 取り消しは失敗として覚えない: 次は取りにいく
    #expect(service.cache.entry(for: LinkPreviewCache.key(for: url)) == nil)
    StubProtocol.respond(to: url, with: StubProtocol.html("<title>Slow</title>"))
    #expect(await service.metadata(for: url)?.title == "Slow")
}

@Test func aCancelledWaiterReturnsAtOnceWhileTheOthersGetTheResult() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = service(directory: directory)
    let url = URL(string: "https://example.com/shared-slow")!
    StubProtocol.respond(to: url, with: StubProtocol.html("<title>Shared</title>", delay: 1.5))
    let staying = Task { await service.metadata(for: url) }
    for _ in 0..<400 where service.inflightCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
    let leaving = Task { await service.metadata(for: url) }
    try await Task.sleep(for: .milliseconds(100))
    let clock = ContinuousClock()
    let started = clock.now
    leaving.cancel()
    #expect(await leaving.value == nil)
    // 取得の終わり(1.5 秒)を待たずに戻る
    #expect(clock.now - started < .milliseconds(1000), "\(clock.now - started)")
    #expect(service.inflightCount == 1, "the fetch goes on for the waiter that stays")
    #expect(await staying.value?.title == "Shared")
    #expect(StubProtocol.requests(for: url).count == 1)
    #expect(service.inflightCount == 0)
}

@Test func aWaiterCancelledBeforeItAsksReturnsNilWithoutWaiting() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = service(directory: directory)
    let url = URL(string: "https://example.com/never-asked")!
    StubProtocol.respond(to: url, with: StubProtocol.html("<title>Never</title>", delay: 3))
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return await service.metadata(for: url)
    }
    #expect(await task.value == nil)
    for _ in 0..<50 where service.inflightCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(service.inflightCount == 0)
    #expect(service.cache.entry(for: LinkPreviewCache.key(for: url)) == nil)
}
