import Foundation
import Synchronization
import Testing
@testable import LapermLinkPreview

private func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "LapermLinkPreviewTests-\(UUID().uuidString)", directoryHint: .isDirectory)
}

/// テストが進める時計。
private final class Clock: Sendable {
    let now = Mutex(Date(timeIntervalSince1970: 1_700_000_000))
    func advance(_ seconds: TimeInterval) { now.withLock { $0 = $0.addingTimeInterval(seconds) } }
    var read: @Sendable () -> Date { { self.now.withLock { $0 } } }
}

@Test func theCacheKeyDropsTheFragmentAndKeepsTheQuery() {
    #expect(LinkPreviewCache.key(for: URL(string: "https://a.example/p?q=1#section")!) == "https://a.example/p?q=1")
    #expect(LinkPreviewCache.key(for: URL(string: "https://a.example/p#")!) == "https://a.example/p")
    #expect(LinkPreviewCache.key(for: URL(string: "https://a.example/p")!) == "https://a.example/p")
}

@Test func successesLiveOnDiskForSevenDaysAndFailuresInMemoryForAnHour() throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let clock = Clock()
    let cache = LinkPreviewCache(directory: directory, now: clock.read)
    let metadata = LinkPreviewMetadata(title: "T", description: "D", siteName: "S", imageURL: URL(string: "https://img.example/a.png"))
    #expect(cache.entry(for: "https://a.example/p") == nil)
    cache.store(metadata, for: "https://a.example/p")
    cache.store(nil, for: "https://a.example/untitled")
    #expect(cache.entry(for: "https://a.example/p") == .metadata(metadata))
    #expect(cache.entry(for: "https://a.example/untitled") == .metadata(nil), "a page without a title is remembered too")
    // 別のインスタンス(次の起動)でも読める: JSON 1 ファイル / URL
    #expect(LinkPreviewCache(directory: directory, now: clock.read).entry(for: "https://a.example/p") == .metadata(metadata))
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)).filter { $0.hasSuffix(".json") }.count == 2)
    // 7 日で期限切れ(ファイルも消える)
    clock.advance(LinkPreviewCache.successLifetime - 1)
    #expect(cache.entry(for: "https://a.example/p") == .metadata(metadata))
    clock.advance(2)
    #expect(cache.entry(for: "https://a.example/p") == nil)
    #expect(!FileManager.default.fileExists(atPath: cache.fileURL(for: "https://a.example/p").path(percentEncoded: false)))

    // 失敗はメモリだけ、1 時間
    cache.storeFailure(for: "https://b.example")
    #expect(cache.entry(for: "https://b.example") == .failure)
    #expect(LinkPreviewCache(directory: directory, now: clock.read).entry(for: "https://b.example") == nil, "failures are not on disk")
    clock.advance(LinkPreviewCache.failureLifetime - 1)
    #expect(cache.entry(for: "https://b.example") == .failure)
    clock.advance(2)
    #expect(cache.entry(for: "https://b.example") == nil)
    // 成功を書くと失敗の記録は消える
    cache.storeFailure(for: "https://c.example")
    cache.store(metadata, for: "https://c.example")
    #expect(cache.entry(for: "https://c.example") == .metadata(metadata))
}

@Test func theOldestFilesArePrunedPastTheLimitAndForeignFilesAreIgnored() throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let clock = Clock()
    let writer = LinkPreviewCache(directory: directory, maxEntries: 3, now: clock.read)
    for index in 0..<5 {
        writer.store(LinkPreviewMetadata(title: "\(index)"), for: "https://a.example/\(index)")
        // 更新日時で古い順を決める: 書く間隔を空ける
        let file = writer.fileURL(for: "https://a.example/\(index)")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 60)], ofItemAtPath: file.path(percentEncoded: false))
    }
    try "not a cache file".write(to: directory.appending(path: "notes.txt"), atomically: true, encoding: .utf8)
    // 次の起動(新しいインスタンス)の最初の読みで、古い 2 つが消える
    let cache = LinkPreviewCache(directory: directory, maxEntries: 3, now: clock.read)
    #expect(cache.entry(for: "https://a.example/4") != nil)
    let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)).sorted()
    #expect(remaining.filter { $0.hasSuffix(".json") }.count == 3)
    #expect(remaining.contains("notes.txt"))
    #expect(cache.entry(for: "https://a.example/0") == nil)
    #expect(cache.entry(for: "https://a.example/1") == nil)
    #expect(cache.entry(for: "https://a.example/2") == .metadata(LinkPreviewMetadata(title: "2")))
    // 鍵の衝突(同じファイル名に別の鍵)は無いものとして扱う
    let colliding = LinkPreviewCache(directory: directory, maxEntries: 3, now: clock.read)
    let record = LinkPreviewCache.Record(key: "https://other.example", fetchedAt: clock.read(), metadata: LinkPreviewMetadata(title: "other"))
    try JSONEncoder().encode(record).write(to: colliding.fileURL(for: "https://a.example/2"))
    #expect(colliding.entry(for: "https://a.example/2") == nil)
    // 壊れたファイルも無いものとして扱う
    try Data("garbage".utf8).write(to: colliding.fileURL(for: "https://a.example/3"))
    #expect(colliding.entry(for: "https://a.example/3") == nil)
}

@Test func pruneTouchesOnlyCacheFilesAndNeverASymlinkedDirectory() throws {
    let real = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: real) }
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    let old = Date(timeIntervalSince1970: 1_600_000_000)
    // キャッシュの名前でない JSON と、名前は合うがディレクトリのもの: 古くても消さない
    let foreign = real.appending(path: "notes.json")
    try "{}".write(to: foreign, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: foreign.path(percentEncoded: false))
    try FileManager.default.createDirectory(at: real.appending(path: "abc123.json"), withIntermediateDirectories: true)
    let clock = Clock()
    let cache = LinkPreviewCache(directory: real, now: clock.read)
    cache.store(LinkPreviewMetadata(title: "x"), for: "https://a.example/x")
    let own = cache.fileURL(for: "https://a.example/x")
    try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: own.path(percentEncoded: false))
    cache.prune()
    #expect(FileManager.default.fileExists(atPath: foreign.path(percentEncoded: false)))
    #expect(FileManager.default.fileExists(atPath: real.appending(path: "abc123.json").path(percentEncoded: false)))
    #expect(!FileManager.default.fileExists(atPath: own.path(percentEncoded: false)), "the cache's own expired file goes")

    // symlink のディレクトリは整理しない(指す先の JSON を消さない)
    let link = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: link) }
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    let victim = real.appending(path: "deadbeef.json")
    try "{}".write(to: victim, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: victim.path(percentEncoded: false))
    LinkPreviewCache(directory: link, now: clock.read).prune()
    #expect(FileManager.default.fileExists(atPath: victim.path(percentEncoded: false)))
}

@Test func theFailureRecordsAreBounded() {
    let clock = Clock()
    let cache = LinkPreviewCache(directory: temporaryDirectory(), now: clock.read)
    for index in 0..<(LinkPreviewCache.maxFailures + 10) {
        cache.storeFailure(for: "https://a.example/\(index)")
        if index == 5 { clock.advance(LinkPreviewCache.failureLifetime + 1) }
    }
    // 上限を超えた時点で期限切れ(最初の 6 つ)を捨てる
    #expect(cache.failureCount <= LinkPreviewCache.maxFailures)
    #expect(cache.entry(for: "https://a.example/0") == nil)
    #expect(cache.entry(for: "https://a.example/\(LinkPreviewCache.maxFailures + 9)") == .failure)
}

/// 同じ時計の値で上限を超えたとき、捨てるのは最初に記録したもの(いま記録したものは残る)。
@Test func failuresAtOneClockReadingAreDroppedInTheOrderTheyWereStored() {
    let clock = Clock()
    let cache = LinkPreviewCache(directory: temporaryDirectory(), now: clock.read)
    for index in 0..<(LinkPreviewCache.maxFailures + 50) {
        cache.storeFailure(for: "https://a.example/\(index)")
        #expect(cache.entry(for: "https://a.example/\(index)") == .failure, "the record just stored stays (\(index))")
    }
    #expect(cache.failureCount == LinkPreviewCache.maxFailures)
    for index in 0..<50 {
        #expect(cache.entry(for: "https://a.example/\(index)") == nil)
    }
    #expect(cache.entry(for: "https://a.example/50") == .failure)
}
