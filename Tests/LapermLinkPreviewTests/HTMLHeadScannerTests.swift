import Foundation
import Testing
@testable import LapermLinkPreview

// `<head>` のスキャナ(ADR 0046): タグと属性を舐め、`<title>` と `<meta>` を拾い、`<body>` で止める。

@Test func theScannerReadsTitleDescriptionAndOpenGraphFromTheHead() throws {
    let html = """
    <!DOCTYPE html>
    <html lang="ja"><head>
    <meta charset="utf-8">
    <!-- <title>Not this</title> <meta property="og:title" content="commented out"> -->
    <script>document.title = "<title>scripted</title>"; var s = "<meta property='og:title' content='no'>";</script>
    <style>.x::before { content: "<title>styled</title>" }</style>
    <TITLE>
      A &amp; B &#8212; the   page
    </TITLE>
    <meta name="description" content="Plain &quot;description&quot;" />
    <meta property="og:title" content="OG &lt;title&gt;">
    <meta property="og:description" content='OG description'>
    <meta property="og:site_name" content="Site">
    <meta property=og:image content=https://img.example/a.png>
    <meta content="dup" property="og:title">
    <meta name="OG:Type" content="article">
    </head>
    <body><title>body title</title><meta property="og:title" content="body"></body></html>
    """
    let head = HTMLHeadScanner.scan(html)
    #expect(head.title == "A & B — the page")
    #expect(head.metaDescription == "Plain \"description\"")
    #expect(head.openGraph == [
        "og:title": "OG <title>", "og:description": "OG description", "og:site_name": "Site",
        "og:image": "https://img.example/a.png", "og:type": "article",
    ])
    let metadata = try #require(LinkPreviewMetadata.make(head: head, finalURL: URL(string: "https://www.example.com/post")!))
    #expect(metadata == LinkPreviewMetadata(
        title: "OG <title>", description: "OG description", siteName: "Site", imageURL: URL(string: "https://img.example/a.png")))
}

@Test func fallbacksAreTitleThenMetaDescriptionThenTheFinalHostAndNoImage() throws {
    let head = HTMLHeadScanner.scan("<html><head><title>Only a title</title><meta name=\"description\" content=\"Meta\"></head><body>x</body></html>")
    let metadata = try #require(LinkPreviewMetadata.make(head: head, finalURL: URL(string: "https://www.example.com/post?q=1#frag")!))
    #expect(metadata == LinkPreviewMetadata(title: "Only a title", description: "Meta", siteName: "www.example.com", imageURL: nil))
    // タイトルが無い(空も)= ページの情報は無い
    #expect(LinkPreviewMetadata.make(head: HTMLHeadScanner.scan("<head><title>  </title></head>"), finalURL: URL(string: "https://a.example")!) == nil)
    #expect(LinkPreviewMetadata.make(head: HTMLHeadScanner.scan("<head><meta name=\"description\" content=\"d\"></head>"), finalURL: URL(string: "https://a.example")!) == nil)
    // 相対の og:image は最終 URL で解決、http(s) 以外は捨てる
    let relative = HTMLHeadScanner.scan("<head><title>T</title><meta property=\"og:image\" content=\"/img/a.png\"></head>")
    #expect(LinkPreviewMetadata.make(head: relative, finalURL: URL(string: "https://a.example/posts/1")!)?.imageURL == URL(string: "https://a.example/img/a.png"))
    let dataImage = HTMLHeadScanner.scan("<head><title>T</title><meta property=\"og:image\" content=\"data:image/png;base64,AAAA\"></head>")
    #expect(LinkPreviewMetadata.make(head: dataImage, finalURL: URL(string: "https://a.example")!)?.imageURL == nil)
    // プライベートなアドレスの og:image は捨てる(エディタの ImageLoader はこの規則を知らない)
    let privateImage = HTMLHeadScanner.scan("<head><title>T</title><meta property=\"og:image\" content=\"https://127.0.0.1/admin.png\"></head>")
    #expect(LinkPreviewMetadata.make(head: privateImage, finalURL: URL(string: "https://a.example")!)?.imageURL == nil)
    // `</head>` が無くても `<body>` で止まる、`<head>` の無い断片も読める、壊れた HTML で落ちない
    // (`<title>` の中身はブラウザと同じく `</title>` まで生のテキスト、閉じ引用符の無い属性は末尾まで)
    #expect(HTMLHeadScanner.scan("<title>T<body><title>B</title>").title == "T<body><title>B")
    #expect(HTMLHeadScanner.scan("<title>T</title><body><title>B</title>").title == "T")
    #expect(HTMLHeadScanner.scan("<meta property=\"og:title\" content=\"x").openGraph["og:title"] == "x")
    #expect(HTMLHeadScanner.scan("<meta property=\"og:title\" content=\"x\"").openGraph["og:title"] == "x")
    #expect(HTMLHeadScanner.scan("<!-- unterminated <title>T</title>").title == nil)
    #expect(HTMLHeadScanner.scan("<script>never closed <title>T</title>").title == nil)
    #expect(HTMLHeadScanner.scan("").title == nil)
    // `<titlebar>` のような別のタグは `<title>` ではない
    #expect(HTMLHeadScanner.scan("<titlebar>x</titlebar><metadata content=\"m\" name=\"description\">").title == nil)
}

@Test func attributeValuesAreDecodedOnceAndTheTitleOnce() {
    let head = HTMLHeadScanner.scan("<title>Writing &amp;amp; in HTML</title><meta property=\"og:title\" content=\"Writing &amp;amp; in HTML\"><meta property=\"og:image\" content=\"https://img.example/a?x=1&amp;amp;y=2\">")
    #expect(head.title == "Writing &amp; in HTML")
    #expect(head.openGraph["og:title"] == "Writing &amp; in HTML")
    #expect(head.openGraph["og:image"] == "https://img.example/a?x=1&amp;y=2")
}

@Test func entityDecodingStaysLinearOnManyAmpersands() {
    // `&` だらけの文字列(512 KB の中に収まる)でも `;` を遠くまで探さない: 二乗なら数秒、線形なら一瞬
    let hostile = String(repeating: "&", count: 100_000) + "x;"
    let start = ContinuousClock.now
    #expect(HTMLHeadScanner.decodingEntities(hostile) == hostile)
    #expect(ContinuousClock.now - start < .seconds(1))
}

@Test func quotedAttributesOfOtherTagsAndCDATAAreNotReadAsTags() {
    let html = "<head><link rel=\"x\" data-label=\"<title>fake</title>\"><base href='<meta property=\"og:title\" content=\"fake\">'>"
        + "<![CDATA[ <title>cdata</title> ]]><?xml <title>pi</title> ?><!DOCTYPE html <title>decl</title>>"
        + "<title data-label=\">\">Real</title><meta property=\"og:title\" content=\"OG\"></head><body></body>"
    let head = HTMLHeadScanner.scan(html)
    #expect(head.title == "Real")
    #expect(head.openGraph["og:title"] == "OG")
}

@Test func numericReferencesFollowTheHTMLReplacementRules() {
    #expect(HTMLHeadScanner.decodingEntities("&#0;|&#x110000;|&#xD800;|&#x80;|&#x9F;|&#x81;|&#x41;") == "\u{FFFD}|\u{FFFD}|\u{FFFD}|€|Ÿ|\u{81}|A")
    #expect(HTMLHeadScanner.scan("<title>&#0;</title>").title == "\u{FFFD}")
    let capped = LinkPreviewMetadata.make(head: HTMLHead(title: String(repeating: "t", count: 5_000), metaDescription: String(repeating: "d", count: 5_000)), finalURL: URL(string: "https://a.example")!)
    #expect(capped?.title.count == LinkPreviewMetadata.maxTitleLength)
    #expect(capped?.description?.count == LinkPreviewMetadata.maxDescriptionLength)
}

@Test func entitiesAreDecodedAndUnknownOnesAreKept() {
    #expect(HTMLHeadScanner.decodingEntities("a &amp; b &lt;c&gt; &quot;d&quot; &#39;e&#39; &apos;f&apos; &#x1F600; &nbsp;g") == "a & b <c> \"d\" 'e' 'f' 😀 \u{00A0}g")
    #expect(HTMLHeadScanner.decodingEntities("&unknown; & &#; &#xZZ; &amp") == "&unknown; & &#; &#xZZ; &amp")
    #expect(HTMLHeadScanner.decodingEntities("no entities") == "no entities")
    #expect(HTMLHeadScanner.normalized("  a \n\t b  ") == "a b")
    #expect(HTMLHeadScanner.normalized(" \n ") == nil)
}

@Test func aScriptEndsOnlyAtItsOwnEndTag() {
    let head = HTMLHeadScanner.scan("""
    <script>const s = "</script-demo><meta property='og:title' content='Example'>";</script >
    <meta property="og:title" content="Actual">
    """)
    #expect(head.openGraph["og:title"] == "Actual")
}
