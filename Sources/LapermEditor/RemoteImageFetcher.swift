import Foundation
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

/// 上限とリダイレクトの規則を守って画像のバイト列を取る。`URLSession.data(from:)` は全体を受け取ってからしか大きさが分からない
/// ので、データタスクのデリゲートで数える。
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
        let task = session.dataTask(with: url)
        let receiver = Receiver(options: options)
        task.delegate = receiver
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                receiver.start(task, continuation: continuation)
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// 画像として読めなかった応答を URL キャッシュから捨てる(残すと、読み直しても同じ壊れた応答や 404 のページが返る)。
    func discardCachedResponse(for url: URL) {
        session.configuration.urlCache?.removeCachedResponse(for: URLRequest(url: url))
    }

    private final class Receiver: NSObject, URLSessionDataDelegate {
        private struct State {
            var data = Data()
            /// こちらから打ち切った理由(タスクの「取り消された」より優先して返す)。
            var failure: ImageLoadError?
            var continuation: CheckedContinuation<Data, any Error>?
            /// 完了した結果。取り消しの完了は `start` より先に届くことがあるので、待つ側が来るまで取っておく。
            var result: Result<Data, any Error>?
        }

        private let options: RemoteImageOptions
        private let state = Mutex(State())

        init(options: RemoteImageOptions) {
            self.options = options
        }

        func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<Data, any Error>) {
            let finished = state.withLock { state in
                if state.result == nil { state.continuation = continuation }
                return state.result
            }
            if let finished {
                continuation.resume(with: finished)
            } else {
                task.resume()
            }
        }

        private func stop(_ task: URLSessionTask, because failure: ImageLoadError) {
            state.withLock { state in
                if state.failure == nil { state.failure = failure }
                state.data = Data()
            }
            task.cancel()
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let url = request.url, options.allowsRequest(url) else {
                stop(task, because: .requestNotAllowed)
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            // 長さの分かっている応答は本文を待たずに断る
            guard response.expectedContentLength <= Int64(options.maximumByteCount) else {
                stop(dataTask, because: .tooLarge)
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let isTooLarge = state.withLock { state in
                // 打ち切った後も、取り消しが届くまでデータが来ることがある
                guard state.failure == nil else { return false }
                guard state.data.count + data.count <= options.maximumByteCount else { return true }
                state.data.append(data)
                return false
            }
            if isTooLarge { stop(dataTask, because: .tooLarge) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            let (continuation, result) = state.withLock { state -> (CheckedContinuation<Data, any Error>?, Result<Data, any Error>) in
                let result: Result<Data, any Error> = if let failure = state.failure {
                    .failure(failure)
                } else if let error {
                    .failure(error)
                } else {
                    .success(state.data)
                }
                defer { state = State(result: state.continuation == nil ? result : nil) }
                return (state.continuation, result)
            }
            continuation?.resume(with: result)
        }
    }
}
