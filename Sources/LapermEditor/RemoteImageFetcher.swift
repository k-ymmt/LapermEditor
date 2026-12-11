import Foundation
import LapermWeb
import Synchronization

/// `DefaultImageLoader` が http(s) の画像を取りに行くときの規則。既定は Cookie なし、50 MB まで、どの先へのリダイレクトも追う。
public struct RemoteImageOptions: Sendable {
    /// 1 枚の応答の上限(バイト)。受け取りながら数え、超えたら打ち切って `ImageLoadError.tooLarge`。
    public var maximumByteCount: Int
    /// その URL に要求を出してよいか。最初の URL と、リダイレクトの先ごとに、要求を出す前に聞かれる。false なら
    /// `ImageLoadError.requestNotAllowed`(例: プライベートなアドレスへは行かない)。任意のスレッドで呼ばれる。
    public var allowsRequest: @Sendable (URL) -> Bool
    /// 使うセッションの設定。nil(既定)なら、Cookie も認証情報も持たず、URL キャッシュは共有のものを使う設定。
    /// バックグラウンドの設定(`background(withIdentifier:)`)は使えない。
    public var sessionConfiguration: URLSessionConfiguration?

    public init(
        maximumByteCount: Int = 50_000_000,
        sessionConfiguration: URLSessionConfiguration? = nil,
        allowsRequest: @escaping @Sendable (URL) -> Bool = { _ in true }
    ) {
        self.maximumByteCount = maximumByteCount
        self.sessionConfiguration = sessionConfiguration
        self.allowsRequest = allowsRequest
    }

    static var defaultSessionConfiguration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        return configuration
    }
}

/// 上限とリダイレクトの規則を守って画像のバイト列を取る。数えるのは `BoundedDownload`。
final class RemoteImageFetcher: Sendable {
    /// 設定を渡さないローダーはこのセッションを共有する(テキストビューごとにセッションを作らない)。
    private static let sharedSession = URLSession(configuration: RemoteImageOptions.defaultSessionConfiguration)

    private let options: RemoteImageOptions
    private let session: URLSession
    private let ownsSession: Bool

    init(options: RemoteImageOptions) {
        self.options = options
        if let configuration = options.sessionConfiguration {
            session = URLSession(configuration: configuration)
            ownsSession = true
        } else {
            session = Self.sharedSession
            ownsSession = false
        }
    }

    deinit {
        // 自分のセッションは無効にするまで解放されない。進行中の取得は終わらせる
        if ownsSession { session.finishTasksAndInvalidate() }
    }

    func data(from url: URL) async throws -> Data {
        guard options.allowsRequest(url) else { throw ImageLoadError.requestNotAllowed }
        // 断ったリダイレクトは 3xx の応答そのものになって `accept` に届く
        let refusedRedirect = Mutex(false)
        do {
            let outcome = try await BoundedDownload.perform(
                URLRequest(url: url), session: session, maxBytes: options.maximumByteCount,
                accept: { _ in !refusedRedirect.withLock { $0 } },
                followRedirect: { [options] request in
                    if let url = request.url, options.allowsRequest(url) { return true }
                    refusedRedirect.withLock { $0 = true }
                    return false
                })
            switch outcome {
            case .completed(let data, _): return data
            case .rejected: throw ImageLoadError.requestNotAllowed
            }
        } catch is BoundedDownload.TooLarge {
            throw ImageLoadError.tooLarge
        }
    }

    /// 画像として読めなかった応答を URL キャッシュから捨てる(残すと、読み直しても同じ壊れた応答や 404 のページが返る)。
    func discardCachedResponse(for url: URL) {
        session.configuration.urlCache?.removeCachedResponse(for: URLRequest(url: url))
    }
}
