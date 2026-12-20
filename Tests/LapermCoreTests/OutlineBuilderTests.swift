import Foundation
import Testing
@testable import LapermCore

private func outline(for text: String) -> [OutlineItem] {
    OutlineBuilder.build(from: MarkdownParser().highlightPlan(for: text), text: text)
}

@Test func buildsFlatOutlineWithLevelsAndTitles() {
    let items = outline(for: "# One\ntext\n## Two\n### Three\n")
    #expect(items.map(\.level) == [1, 2, 3])
    #expect(items.map(\.title) == ["One", "Two", "Three"])
}

@Test func sectionRangeExtendsToNextSameOrHigherLevelHeading() {
    // "# A\n" (0-3) "body\n" (4-8) "## B\n" (9-13) "b2\n" (14-16) "# C\n" (17-20) "tail" (21-24)
    let text = "# A\nbody\n## B\nb2\n# C\ntail"
    let items = outline(for: text)
    #expect(items.count == 3)
    // A のセクションは C の行頭(17)の直前まで(## B を包含)
    #expect(items[0].sectionRange == NSRange(location: 0, length: 17))
    // B のセクションは同位以上の次見出し C の行頭まで
    #expect(items[1].sectionRange == NSRange(location: 9, length: 8))
    // 末尾セクションは文書末尾まで
    #expect(items[2].sectionRange == NSRange(location: 17, length: 8))
}

@Test func bodyRangeExcludesHeadingLine() {
    let text = "# A\nbody\n## B\nb2\n# C\ntail"
    let items = outline(for: text)
    // A の本体は "body\n## B\nb2\n"(4〜16)
    #expect(items[0].bodyRange == NSRange(location: 4, length: 13))
    // C の本体は "tail"(21〜24)
    #expect(items[2].bodyRange == NSRange(location: 21, length: 4))
}

@Test func headingWithoutBodyHasEmptyBodyRange() {
    let items = outline(for: "# A\n# B\nbody")
    #expect(items[0].bodyRange.length == 0)
    #expect(items[1].bodyRange == NSRange(location: 8, length: 4))
}

@Test func setextHeadingBodyStartsAfterUnderline() {
    // "Title\n" (0-5) "=====\n" (6-11) "body" (12-15)
    let items = outline(for: "Title\n=====\nbody")
    #expect(items.count == 1)
    #expect(items[0].level == 1)
    #expect(items[0].title == "Title")
    #expect(items[0].bodyRange == NSRange(location: 12, length: 4))
}

@Test func stripsClosingHashesFromTitle() {
    let items = outline(for: "## Two ##\n")
    #expect(items.first?.title == "Two")
}

@Test func emptyDocumentYieldsEmptyOutline() {
    #expect(outline(for: "").isEmpty)
    #expect(outline(for: "plain text only").isEmpty)
}

@Test func crlfSetextTitleExcludesLineBreak() {
    let items = outline(for: "Title\r\n=====\r\nbody\r\n")
    #expect(items.map(\.title) == ["Title"])
}

@Test func headingsAreFoundByNameLikeAWikiLinkNamesThem() {
    let text = "# One\n## Two *words*\n# Cafe\u{301}\n## two words\n"
    let outline = OutlineBuilder.build(from: MarkdownParser().highlightPlan(for: text), text: text)
    #expect(outline.first(named: "TWO  `words` ")?.headingLocation == 6, "the first match in document order")
    #expect(outline.first(named: "Two words")?.title == "two words", "an exact name wins over one with markers")
    #expect(outline.first(named: "caf\u{E9}")?.title == "Cafe\u{301}")
    #expect(outline.first(named: "missing") == nil)
    #expect(outline.first(named: " * ") == nil)
}

@Test func displayTitleLeavesOutTheMarkersLivePreviewHides() {
    let text = """
    ## Heading **bold** and *italic*
    # `code` and ~~gone~~ ###
    ## See [the docs](https://example.com) and [[Note|alias]] or [[Other#Part]]
    Setext *title*
    ===
    ## #tag stays

    """
    let items = outline(for: text)
    #expect(items.map(\.displayTitle) == [
        "Heading bold and italic",
        "code and gone",
        "See the docs and alias or Other#Part",
        "Setext title",
        "#tag stays",
    ])
    // `title` は書かれたまま(`[[Note#見出し]]` の照合、Link Index の見出しの名前に使う)。
    #expect(items[0].title == "Heading **bold** and *italic*")
    #expect(items[3].title == "Setext *title*")
}

@Test func displayTitleKeepsWhatLivePreviewShows() {
    let items = outline(for: "# 2 * 3 = 6 \\*literal\\*\n# _\n")
    #expect(items[0].displayTitle == items[0].title, "a lone `*` and escaped markers are text: \(items[0].displayTitle)")
    #expect(items[1].displayTitle == "_")
}

@Test func displayTitleDefaultsToTheTitle() {
    let item = OutlineItem(level: 1, title: "A **b**", headingRange: NSRange(location: 0, length: 9),
                           sectionRange: NSRange(location: 0, length: 9), bodyRange: NSRange(location: 9, length: 0))
    #expect(item.displayTitle == "A **b**")
}

@Test func titlesKeepTheirInnerSpacesAndDropIdeographicSpacesAtTheEnds() {
    let items = outline(for: "# 見出し\u{3000}その2\u{3000}\n## a  **b** ##\n")
    #expect(items.map(\.title) == ["見出し\u{3000}その2", "a  **b**"])
    #expect(items.map(\.displayTitle) == ["見出し\u{3000}その2", "a  b"])
}
