#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import ImageIO
import LapermCore

/// 画像の取得・デコードを差し替え可能にするプロトコル。
/// NSImage / UIImage は Sendable でないため @MainActor プロトコルとし、実装側は
/// ダウンロード・デコードを Sendable な型(Data / CGImage)でバックグラウンド処理してから
/// main で PlatformImage 化すること(DefaultImageLoader が参照実装)。
@MainActor
public protocol ImageLoader: AnyObject {
    func loadImage(for url: URL) async throws -> PlatformImage

    /// 本文に書かれた参照先(`![](assets/a.png)` の `assets/a.png`)を、`loadImage(for:)` に渡す URL に直す。nil なら読めない画像の
    /// 表示になる。既定は `ImageURLResolver`(http(s) / file の URL、絶対パス、`baseURL` からの相対パス)。画像をファイルとして
    /// 持たないアプリは、ここで独自スキームの URL(`app-asset:a.png`)を返し、`loadImage(for:)` でそれを読む。
    /// `ImagePreviewOptions.allowsRemoteImages` に従うのは http(s) の URL だけで、file と独自スキームはいつも読む。
    func imageURL(forDestination destination: String, baseURL: URL?) -> URL?
}

extension ImageLoader {
    public func imageURL(forDestination destination: String, baseURL: URL?) -> URL? {
        ImageURLResolver.resolve(destination: destination, baseURL: baseURL)
    }
}

public enum ImageLoadError: Error {
    case decodingFailed
    /// 応答が `RemoteImageOptions.maximumByteCount` を超えた。
    case tooLarge
    /// `RemoteImageOptions.allowsRequest` が断った(最初の URL かリダイレクトの先)。
    case requestNotAllowed
}

/// 内蔵ローダー。file URL はローカル読み込み、http(s) は `RemoteImageOptions` の規則(Cookie なし、大きさの上限、要求してよい先)で取る。
/// メモリキャッシュ(NSCache)付き。デコードまで detached タスクで行い、
/// メインスレッドをブロックしない。
@MainActor
public final class DefaultImageLoader: ImageLoader {
    /// デコード後の長辺の上限(ピクセル)。プレビューは maxHeight(既定 320pt)以下に
    /// 縮小表示されるため、原寸(12MP 写真で約 48MB)を保持・再サンプリングし続ける必要はない。
    /// Retina でコンテナ幅いっぱいに表示しても足りる程度に取る。
    public nonisolated static let maxPixelSize = 2048
    /// メモリキャッシュの上限(デコード済みピクセルのバイト数換算)
    public nonisolated static let cacheCostLimit = 128 * 1024 * 1024

    private let cache = NSCache<NSURL, PlatformImage>()
    private let fetcher: RemoteImageFetcher

    public convenience init() {
        self.init(remoteImageOptions: RemoteImageOptions())
    }

    public init(remoteImageOptions: RemoteImageOptions) {
        fetcher = RemoteImageFetcher(options: remoteImageOptions)
        cache.totalCostLimit = Self.cacheCostLimit
    }

    public func loadImage(for url: URL) async throws -> PlatformImage {
        if let cached = cache.object(forKey: url as NSURL) { return cached }
        let cgImage = try await Self.decode(url: url, fetcher: fetcher)
        // ピクセル寸法をポイントとして扱う(高 DPI 画像は原寸の2倍で扱われるが
        // maxHeight クランプで実害を抑える v1 の割り切り)
        #if canImport(AppKit)
        let image = NSImage(
            cgImage: cgImage,
            size: NSSize(width: cgImage.width, height: cgImage.height))
        #else
        let image = UIImage(cgImage: cgImage, scale: 1, orientation: .up)
        #endif
        cache.setObject(image, forKey: url as NSURL, cost: cgImage.bytesPerRow * cgImage.height)
        return image
    }

    /// 取得とデコードをバックグラウンドで行い、Sendable な CGImage で受け渡す。
    /// デコードは maxPixelSize に収まるサムネイルとして行う(ImageIO がダウンサンプリング
    /// しながらデコードするため、原寸を一度メモリに展開しない)。EXIF の向きも適用する。
    private static func decode(url: URL, fetcher: RemoteImageFetcher) async throws -> CGImage {
        let data: Data
        if url.isFileURL {
            data = try await Task.detached(priority: .utility) {
                try Data(contentsOf: url)
            }.value
        } else {
            data = try await fetcher.data(from: url)
        }
        return try await Task.detached(priority: .utility) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            else {
                if !url.isFileURL { fetcher.discardCachedResponse(for: url) }
                throw ImageLoadError.decodingFailed
            }
            return image
        }.value
    }
}

