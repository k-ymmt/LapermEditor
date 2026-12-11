import Foundation
import LapermWeb

/// Link Preview の取得の規則のうち、アプリが変えられるもの。規則の全体は `LinkPreviewService`。
nonisolated public struct LinkPreviewFetchPolicy: Sendable {
    public var timeout: TimeInterval = 10
    /// 受け取る本文の上限(バイト)。`<head>` だけで足りる。超えたページはカードにしない。
    public var maxBytes: Int = 512_000
    /// OGP だけを出すサイトがボットの UA を弾くことがあるので、既定はブラウザ相当。
    public var userAgent = BrowserUserAgent.safari

    public init() {}
}

nonisolated enum LinkPreviewFetchError: Error, Equatable, Sendable {
    case notWebURL
    case privateAddress
    case httpStatus(Int)
    case notHTML(String?)
    case tooLarge
    case undecodable
}

/// ページの `<head>` を取りにいく。1 回の呼び出しに 1 つの一時セッション(拒否した応答の転送を続けない)。
nonisolated struct LinkPreviewFetcher: Sendable {
    let policy: LinkPreviewFetchPolicy
    private let configuration: URLSessionConfiguration

    /// `configuration` はテストが `URLProtocol` を差し込むため。既定は一時セッション。
    init(policy: LinkPreviewFetchPolicy = LinkPreviewFetchPolicy(), configuration: URLSessionConfiguration? = nil) {
        self.policy = policy
        let configuration = configuration ?? URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = policy.timeout
        configuration.timeoutIntervalForResource = policy.timeout
        configuration.httpAdditionalHeaders = [
            "User-Agent": policy.userAgent,
            "Accept": "text/html,application/xhtml+xml;q=0.9,*/*;q=0.5",
            "Accept-Language": Locale.preferredLanguages.prefix(3).joined(separator: ","),
        ]
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.waitsForConnectivity = false
        self.configuration = configuration
    }

    /// ページの情報。タイトルが取れなければ nil。取れない理由(状態コード、HTML でない、大きすぎる)は投げる。
    @concurrent
    func fetch(_ url: URL) async throws -> LinkPreviewMetadata? {
        guard LinkPreviewService.isWebURL(url) else { throw LinkPreviewFetchError.notWebURL }
        guard let host = url.host(), !PrivateAddressRule.isPrivate(host: host) else { throw LinkPreviewFetchError.privateAddress }
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let outcome: BoundedDownload.Outcome
        do {
            // リダイレクトの先がプライベートなアドレス(または http(s) 以外)なら追わない: 3xx がそのまま最終の応答になり、
            // 状態コードで断る(その先には要求を出さない)
            outcome = try await BoundedDownload.perform(
                URLRequest(url: url), session: session, maxBytes: policy.maxBytes,
                accept: { response in Self.rejection(of: response) == nil },
                followRedirect: { request in request.url.map(Self.isFetchable) ?? false })
        } catch is BoundedDownload.TooLarge {
            // `<head>` は普通 512 KB の中に収まる: 上限までに読めたぶんは使わず、取れなかったことにする(途中で切れた HTML を
            // 読んで半端なタイトルを出さない)
            throw LinkPreviewFetchError.tooLarge
        }
        let data: Data
        let response: URLResponse
        switch outcome {
        case .rejected(let rejected):
            throw Self.rejection(of: rejected) ?? LinkPreviewFetchError.notHTML(rejected.mimeType)
        case .completed(let received, let accepted):
            data = received
            response = accepted
        }
        let finalURL = response.url.flatMap { LinkPreviewService.isWebURL($0) ? $0 : nil } ?? url
        // 念のため最終 URL も見る(追わない判定をすり抜ける経路は無いはずだが、ページの情報は見せない)
        guard Self.isFetchable(finalURL) else { throw LinkPreviewFetchError.privateAddress }
        guard let html = HTMLTextDecoder.decode(data, declaredEncoding: response.textEncodingName) else {
            throw LinkPreviewFetchError.undecodable
        }
        return LinkPreviewMetadata.make(head: HTMLHeadScanner.scan(html), finalURL: finalURL)
    }

    /// 取りに行ってよい URL か: http(s) で、ホストがプライベートなアドレスでない。
    static func isFetchable(_ url: URL) -> Bool {
        guard LinkPreviewService.isWebURL(url), let host = url.host() else { return false }
        return !PrivateAddressRule.isPrivate(host: host)
    }

    /// ヘッダの時点で断る理由(状態コード、HTML でない)。nil なら本文を受け取る。
    static func rejection(of response: URLResponse) -> LinkPreviewFetchError? {
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            return .httpStatus(http.statusCode)
        }
        guard let mimeType = response.mimeType?.lowercased(), Self.htmlTypes.contains(mimeType) else {
            return .notHTML(response.mimeType)
        }
        return nil
    }

    static let htmlTypes: Set<String> = ["text/html", "application/xhtml+xml"]
}
