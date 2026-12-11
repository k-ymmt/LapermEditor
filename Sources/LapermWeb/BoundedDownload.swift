import Foundation
import Synchronization

/// 上限付きのダウンロード。受信しながら大きさを数え、超えた時点で転送を打ち切る(`URLSession.data(for:)` は全体をメモリに
/// 入れてからしか大きさが分からず、`AsyncBytes` を 1 バイトずつ読むのは 4 MB で数十秒かかる)。
///
/// `accept` はヘッダが届いた時点で呼ばれ、false なら本文を受け取らずに `.rejected` で返す(HTML でないページ、
/// 期待した状態コードでない応答の転送を続けない)。`Content-Length` が上限を超えていれば本文を待たずに `TooLarge`。
/// `followRedirect` はリダイレクトごとに新しい要求で呼ばれ、false なら追わずに 3xx の応答そのものを `accept` に渡す(Link Preview
/// がプライベートなアドレスへのリダイレクトを追わないため、Laperm ADR 0046)。nil(既定)なら全部追う。
nonisolated public enum BoundedDownload {
    public enum Outcome: Sendable {
        case completed(Data, URLResponse)
        /// `accept` が false を返した。転送は打ち切ってある。
        case rejected(URLResponse)
    }

    public struct TooLarge: Error, Sendable {
        public init() {}
    }

    public static func perform(
        _ request: URLRequest,
        session: URLSession,
        maxBytes: Int,
        accept: @escaping @Sendable (URLResponse) -> Bool = { _ in true },
        followRedirect: (@Sendable (URLRequest) -> Bool)? = nil
    ) async throws -> Outcome {
        let task = session.dataTask(with: request)
        let delegate = Delegate(maxBytes: maxBytes, followRedirect: followRedirect, accept: accept)
        task.delegate = delegate
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.register(continuation)
                task.resume()
            }
        } onCancel: {
            // 呼び出し前に取り消されていた Task からは、これが operation より先に走る(完了通知が登録より先に届きうる)
            task.cancel()
        }
    }

    private final class Delegate: NSObject, URLSessionDataDelegate, Sendable {
        private struct State {
            var data = Data()
            var response: URLResponse?
            var rejected = false
            var tooLarge = false
            /// 完了した結果。continuation の登録より先に完了したら、登録のときに再開する。
            var finished: Result<Outcome, any Error>?
            var continuation: CheckedContinuation<Outcome, any Error>?
            /// 打ち切った(拒否・上限超過)後に届くデータは捨てる(取り消しが承認されるまで通知が続くことがある)
            var isTerminated: Bool { rejected || tooLarge || finished != nil }
        }

        private let state = Mutex(State())
        private let maxBytes: Int
        private let followRedirect: (@Sendable (URLRequest) -> Bool)?
        private let accept: @Sendable (URLResponse) -> Bool

        init(maxBytes: Int, followRedirect: (@Sendable (URLRequest) -> Bool)?, accept: @escaping @Sendable (URLResponse) -> Bool) {
            self.maxBytes = maxBytes
            self.followRedirect = followRedirect
            self.accept = accept
        }

        /// continuation を登録する。完了が先に届いていればその場で一度だけ再開する。
        func register(_ continuation: CheckedContinuation<Outcome, any Error>) {
            let finished: Result<Outcome, any Error>? = state.withLock { state in
                if let finished = state.finished { return finished }
                state.continuation = continuation
                return nil
            }
            if let finished { continuation.resume(with: finished) }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void)
        {
            let disposition: URLSession.ResponseDisposition = state.withLock { state in
                state.response = response
                if !accept(response) {
                    state.rejected = true
                    return .cancel
                }
                if response.expectedContentLength > Int64(maxBytes) {
                    state.tooLarge = true
                    return .cancel
                }
                // 名乗られた長さを丸ごと信じて確保しない(上限の大きい呼び出しで、本文が来る前に巨大な確保をしない)
                state.data.reserveCapacity(Int(min(max(0, response.expectedContentLength), 1_000_000)))
                return .allow
            }
            completionHandler(disposition)
        }

        /// リダイレクトは追従する(既定と同じだが、Task のデリゲートでは明示しておく)。`followRedirect` が false を返したら追わず、
        /// 3xx の応答が最終の応答として `didReceive` に届く(呼び出し側の `accept` が状態コードで断る)。
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void)
        {
            if let followRedirect, !followRedirect(request) {
                completionHandler(nil)
            } else {
                completionHandler(request)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let exceeded = state.withLock { state in
                guard !state.isTerminated else { return false }
                // 足す前に上限を見る(長さ不明の応答の 1 チャンクで上限を大きく超えても、上限以上を持たない)
                if state.data.count + data.count > maxBytes {
                    state.tooLarge = true
                    return true
                }
                state.data.append(data)
                return false
            }
            if exceeded { dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            let (continuation, result): (CheckedContinuation<Outcome, any Error>?, Result<Outcome, any Error>?) = state.withLock { state in
                guard state.finished == nil else { return (nil, nil) }  // 二度目の完了通知は無視する
                let result: Result<Outcome, any Error>
                if state.rejected, let response = state.response {
                    result = .success(.rejected(response))
                } else if state.tooLarge {
                    result = .failure(TooLarge())
                } else if let error {
                    result = .failure(error)
                } else if let response = state.response {
                    result = .success(.completed(state.data, response))
                } else {
                    result = .failure(URLError(.badServerResponse))
                }
                state.finished = result
                state.data = Data()
                defer { state.continuation = nil }
                return (state.continuation, result)
            }
            if let continuation, let result { continuation.resume(with: result) }
        }
    }
}
