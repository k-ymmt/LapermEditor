import Foundation

/// Link Preview のカードに出すページの情報(Laperm ADR 0046)。`<head>` から読む: `og:title` → `<title>`、`og:description` →
/// `meta description`、`og:site_name` → 最終 URL のホスト名、`og:image` → 無し。タイトルが取れなければページの情報は無い。
struct LinkPreviewMetadata: Hashable, Codable, Sendable {
    var title: String
    var description: String?
    var siteName: String?
    /// 絶対 URL(相対の `og:image` は最終 URL で解決済み)。http(s) 以外とプライベートなアドレスのものは捨てる(エディタの
    /// `ImageLoader` はこの規則を知らない)。
    var imageURL: URL?

    init(title: String, description: String? = nil, siteName: String? = nil, imageURL: URL? = nil) {
        self.title = title
        self.description = description
        self.siteName = siteName
        self.imageURL = imageURL
    }

    /// 持つ文字数の上限(カードはタイトル 1 行・説明 2 行・サイト名 1 行: それ以上はキャッシュにもエディタにも渡さない)。
    static let maxTitleLength = 1_000
    static let maxDescriptionLength = 2_000
    static let maxSiteNameLength = 500

    /// `<head>` の読み取り結果と最終 URL から作る。タイトル(`og:title` も `<title>` も)が無ければ nil。
    static func make(head: HTMLHead, finalURL: URL) -> LinkPreviewMetadata? {
        guard let title = (head.openGraph["og:title"] ?? head.title).map({ String($0.prefix(maxTitleLength)) }), !title.isEmpty else { return nil }
        let description = (head.openGraph["og:description"] ?? head.metaDescription).map { String($0.prefix(maxDescriptionLength)) }
        let siteName = (head.openGraph["og:site_name"] ?? finalURL.host()).map { String($0.prefix(maxSiteNameLength)) }
        let imageURL = head.openGraph["og:image"]
            .flatMap { URL(string: $0, relativeTo: finalURL)?.absoluteURL }
            .flatMap { LinkPreviewFetcher.isFetchable($0) ? $0 : nil }
        return LinkPreviewMetadata(title: title, description: description, siteName: siteName, imageURL: imageURL)
    }
}
