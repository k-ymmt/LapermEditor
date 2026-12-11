#if os(macOS)
import AppKit
import Foundation
import Synchronization
import Testing
@testable import LapermEditor

/// 要求を横取りして決まった応答を返す。パスで振る舞いを選ぶ(テストは並行に走るので状態は URL に持たせる)。
private final class StubProtocol: URLProtocol {
    static let requested = Mutex<[URL]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        Self.requested.withLock { $0.append(url) }
        func respond(_ status: Int, _ headers: [String: String] = [:]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        }
        switch url.path() {
        case "/redirect":
            let target = URL(string: url.query()!)!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: respond(302, ["Location": target.absoluteString]))
            // 追わないときは、本物のサーバと同じく 3xx の応答そのものが最終の応答として届く(追うときは捨てられる)
            client?.urlProtocol(self, didReceive: respond(302, ["Location": target.absoluteString]), cacheStoragePolicy: .notAllowed)
        case "/declared":
            client?.urlProtocol(self, didReceive: respond(200, ["Content-Length": "1000000"]), cacheStoragePolicy: .notAllowed)
        case "/chunked":
            client?.urlProtocol(self, didReceive: respond(200), cacheStoragePolicy: .notAllowed)
            for _ in 0..<100 { client?.urlProtocol(self, didLoad: Data(count: 10_000)) }
        default:
            client?.urlProtocol(self, didReceive: respond(200), cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: makeStubPNG())
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

private func makeStubPNG() -> Data {
    Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!
}

@MainActor private func makeLoader(
    maximumByteCount: Int = 100_000, allowsRequest: @escaping @Sendable (URL) -> Bool = { _ in true }
) -> DefaultImageLoader {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubProtocol.self]
    return DefaultImageLoader(remoteImageOptions: RemoteImageOptions(
        maximumByteCount: maximumByteCount, sessionConfiguration: configuration, allowsRequest: allowsRequest))
}

@Test @MainActor func remoteImagesAreFetchedAndDecoded() async throws {
    let image = try await makeLoader().loadImage(for: URL(string: "https://img.example/a.png")!)
    #expect(image.size == NSSize(width: 1, height: 1))
}

/// 上限を超える応答は、長さを名乗っていても(本文を待たず)、名乗っていなくても(受け取りながら)打ち切る。
@Test(arguments: ["https://img.example/declared", "https://img.example/chunked"])
@MainActor func oversizedRemoteImagesAreRefused(url: String) async throws {
    await #expect(throws: ImageLoadError.tooLarge) { try await makeLoader().loadImage(for: URL(string: url)!) }
}

@Test @MainActor func redirectsAreFollowedOnlyWhereTheHostAllows() async throws {
    let allowed: @Sendable (URL) -> Bool = { $0.host() != "192.168.0.1" }
    let toPublic = URL(string: "https://img.example/redirect?https://cdn.example/a.png")!
    #expect(try await makeLoader(allowsRequest: allowed).loadImage(for: toPublic).size.width == 1)

    let secret = URL(string: "https://192.168.0.1/admin.png")!
    let toPrivate = URL(string: "https://img.example/redirect?\(secret.absoluteString)")!
    await #expect(throws: ImageLoadError.requestNotAllowed) { try await makeLoader(allowsRequest: allowed).loadImage(for: toPrivate) }
    await #expect(throws: ImageLoadError.requestNotAllowed) { try await makeLoader(allowsRequest: allowed).loadImage(for: secret) }
    #expect(!StubProtocol.requested.withLock { $0.contains(secret) }, "the refused address never receives a request")
}

/// 取り消しの完了が待ち始めるより先に届いても、取得は必ず終わる(競合なので何度も試す)。
@Test(.timeLimit(.minutes(1))) @MainActor func aCancelledFetchAlwaysEnds() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubProtocol.self]
    let fetcher = RemoteImageFetcher(options: RemoteImageOptions(sessionConfiguration: configuration))
    await withTaskGroup(of: Void.self) { group in
        for _ in 0..<500 {
            group.addTask {
                let task = Task.detached { try await fetcher.data(from: URL(string: "https://img.example/a.png")!) }
                task.cancel()
                _ = await task.result
            }
        }
    }
}

/// 画像として読めなかった応答は URL キャッシュに残さない: 読み直しが同じ壊れた応答を受け取らない。
@Test @MainActor func aResponseThatDoesNotDecodeIsDroppedFromTheURLCache() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubProtocol.self]
    let cache = URLCache(memoryCapacity: 1_000_000, diskCapacity: 0)
    configuration.urlCache = cache
    let url = URL(string: "https://img.example/chunked")!
    cache.storeCachedResponse(
        CachedURLResponse(response: URLResponse(url: url, mimeType: "image/png", expectedContentLength: 3, textEncodingName: nil), data: Data([1, 2, 3])),
        for: URLRequest(url: url))
    #expect(cache.cachedResponse(for: URLRequest(url: url)) != nil)
    let loader = DefaultImageLoader(remoteImageOptions: RemoteImageOptions(sessionConfiguration: configuration))
    await #expect(throws: ImageLoadError.decodingFailed) { try await loader.loadImage(for: url) }
    #expect(cache.cachedResponse(for: URLRequest(url: url)) == nil)
}

@Test func theDefaultSessionCarriesNoCookiesOrCredentials() {
    let configuration = RemoteImageOptions.defaultSessionConfiguration
    #expect(configuration.httpCookieStorage == nil)
    #expect(configuration.urlCredentialStorage == nil)
    #expect(configuration.urlCache === URLCache.shared)
}
#endif
