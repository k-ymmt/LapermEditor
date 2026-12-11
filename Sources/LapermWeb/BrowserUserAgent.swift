/// アプリが Web ページを取りにいくときの User-Agent。Safari 相当にするのは、OGP だけを出すサイトがボットの UA を弾くことが
/// あるため(Laperm ADR 0046)。
nonisolated public enum BrowserUserAgent {
    public static let safari = "Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Mobile/15E148 Safari/604.1"
}
