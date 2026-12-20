# LapermEditor

TextKit2-based Markdown editor library for macOS (Swift 6, macOS 27+).

## Platforms

- `LapermCore` (parser / highlight model, Foundation-only) supports macOS 27+ and iOS 27+.
- `LapermWeb` (Foundation-only, public): `BoundedDownload` (size cap counted while receiving, `accept` on the headers,
  `followRedirect` per redirect: a refused one arrives at `accept` as the 3xx response), `PrivateAddressRule` (host names only,
  no DNS), `HTMLTextDecoder`, `BrowserUserAgent`. App extensions use it without pulling in the editor, so it depends on
  nothing in this package. `LapermEditor`'s `RemoteImageFetcher` is built on `BoundedDownload`.
- `LapermLinkPreview` (optional product, depends on `LapermEditor` + `LapermWeb`): `LinkPreviewService` is the standard
  `LinkPreviewProvider` (Laperm ADR 0046: `<head>` scanner, one request per URL, disk cache in the directory the host names).
  Only the service and `LinkPreviewFetchPolicy` are public. Each caller waits on its own continuation: a cancelled caller
  returns nil at once, and the fetch stops only when no caller is left. The target ships its own `PrivacyInfo.xcprivacy`
  (the cache reads file modification dates: `FileTimestamp`, `C617.1`); update it when the target starts using another
  required-reason API. `LapermEditor` must not depend on it: the editor has no default
  provider, so an app that does not link this product never requests a page.
- `LapermEditor` (UI layer) supports macOS 27+ (AppKit) and iOS 27+ (UIKit).
  - `Sources/LapermEditor/*.swift`: shared code. `MarkdownEditorEngine` holds the highlight / folding /
    image-preview logic and talks to the view through the `MarkdownEditorHost` protocol.
    `Platform.swift` defines `PlatformFont` / `PlatformColor` / `PlatformImage` (NSFont/UIFont etc.)
    used by the public `MarkdownTheme` API.
  - `LivePreviewConcealer` (shared): Live Preview hides `HighlightPlan.concealableMarkers` (a subset of the
    `.syntaxMarker` spans, produced by `HighlightMapper`) on every paragraph the caret / selection does
    not touch, and on every paragraph while the text view is not first responder (both text views feed
    `becomeFirstResponder` / `resignFirstResponder` / window moves into `MarkdownEditorEngine.editorFocusDidChange`;
    a headless concealer defaults to "focused"). Dismissing the keyboard on iOS or clicking the sidebar on
    macOS therefore gives a pure reading view; a window merely losing key status does not. It never touches the text storage: `EditorContentStorageDelegate.textContentStorage(_:textParagraphWith:)`
    returns a display `NSTextParagraph` whose marker characters carry a 1e-6pt font (TextKit 2 ignores
    `.expansion`; the advance still scales with size, so 0.01pt left ~390pt for a 100k-character URL), a
    paragraph whose visible characters are all markers gets `minimumLineHeight` from the markers' own fonts
    (the newline's font does not count in normal line-height computation), and a hidden tab (`#\tTitle`)
    zeroes the paragraph's `defaultTabInterval`. Focus changes (only the symmetric difference of the old / new
    focused paragraphs; a first-responder change dirties only the markers inside the selection's paragraphs,
    so select-all plus focus toggles never regenerate marker-free lines), marker changes and the mode toggle
    (a full-document dirty range) are applied by
    `MarkdownEditorEngine.regenerateParagraphs`, which posts `textStorage.edited(.editedAttributes)` once per
    affected paragraph — `recordEditAction` does NOT make `NSTextContentStorage` rebuild a cached paragraph,
    and the delegate is held weakly (keep a strong reference in tests). Regeneration is deferred while IME
    marked text exists. `HighlightMapper` limits blockquote `>` markers per line to the quote depth so code
    inside a quote keeps its literal `>`. One exception to "only hide": the one-character `.listMarker` spans
    (`-` / `*` / `+`, passed as `bullets`) are replaced by "•" in the display paragraph instead of being hidden
    (same UTF-16 length, so hit testing, selection, copy and accessibility still read the storage's character;
    ordered markers, the caret's paragraph and Source mode keep the typed character; Laperm issue #5).
  - Front Matter (Laperm ADR 0016): `LapermCore/FrontMatter.swift` recognises an Obsidian-style block (line 1 is
    exactly `---`, closed by a `---` line; BOM tolerated, no `...`, no leading blank line) and reads a YAML subset
    (`key: value`, `key: [a, b]`, `key:` + `- item` lines, quotes, `#` comments; anything else becomes a raw row).
    `MarkdownParser` blanks the block (spaces, newlines kept, UTF-16 length unchanged) before handing the text to
    swift-markdown so `---` is not a Setext underline / thematic break, then adds `.frontMatter` (block),
    `.frontMatterKey` and `.syntaxMarker` (fences, NOT concealable) spans and `HighlightPlan.frontMatter`.
    `FrontMatterController` (shared) collapses the block in Live Preview into a key / value table
    (`FrontMatterTableLayout` computes rows, chips for lists, raw rows in the code font; `FrontMatterTableRenderer`
    draws; `FrontMatterTableView.AppKit/UIKit` is a non-hit-testing overlay placed from the viewport layout pass
    via `MarkdownEditorEngine.frontMatterTableEntry(for:)`): the opening `---` paragraph gets a display paragraph
    whose characters carry the 1e-6pt font and whose `paragraphSpacing` reserves the table height
    (`BlockFragmentProvider.collapsedFrontMatterReservation`), the other block paragraphs are excluded from
    enumeration (`EditorContentStorageDelegate.shouldEnumerate`, same mechanism as folding). Focus is per block:
    the block is expanded (Source look, `CodeBlockFragment` filled with `frontMatterBackgroundColor`) while the
    text view is first responder and a selection starts at or before the closing fence's line end; zero
    properties never collapse. Toggling regenerates the block with `recordEditAction` + `invalidateLayout` and the
    opening paragraph additionally with `edited(.editedAttributes)` (`recordEditAction` reuses cached paragraphs).
    A click / tap on the table (`MarkdownTextView.expandFrontMatter(atPoint:)`, from `mouseDown` / the tap
    gesture; on iOS `shouldInterceptTap` claims touches over the table so UITextView's own tap does not re-place
    the caret in the expanded layout) puts the caret at the end of that property's line. The controller computes
    a desired `Presentation` from its inputs and moves it to the presented one only when `canPresent()` is true
    (the engine returns false during IME marked text, so enumeration / reservation / display paragraph never
    disagree); an edit touching the block marks the model stale (expanded, no table clicks) until the next parse;
    the table layout is cached by (front matter, width, appearance). The text storage is never changed.
  - Block previews (shared): `BlockPreviewController<Source>` is `FrontMatterController` generalised to N blocks anywhere
    in the document (the state machine: enabled / focus / selection / width / theme inputs → desired presentation, moved
    to the presented one only while `canPresent()`; `noteEdit` shifts blocks after an edit and drops a touched one until
    the next parse; hidden-font display paragraph for the block's first paragraph with `paragraphSpacing` =
    `Layout.reservedHeight`, the other paragraphs excluded from enumeration; `exemptRanges` for the expanded blocks;
    pending dirty ranges / redraw; an edit that touches a presented block's paragraph start — insertion at it, deletion
    of the newline before it — drops the presentation even while `canPresent()` is false; the engine clears the overlay
    hit-test frames on every edit). A `BlockPreviewSource` (table / code block) supplies the block (`PreviewableBlock`),
    a position-independent `Hashable` cache key (the previous entries are looked up through it, model **and** layout are
    carried over), the cached model and `makeLayout`. Both text views draw the overlays through one
    generic `BlockPreviewOverlayView<Entry: BlockPreviewOverlayEntry>` (one non-hit-testing item view per block keyed by
    its start offset). `TablePreviewController` / `CodeBlockPreviewController` are typealiases with the block-specific
    `update(plan:storage:text:)` (candidate filter), hit tests and copy text in extensions.
  - Tables (Laperm ADR 0019): `LapermCore/MarkdownTable.swift` (`MarkdownTable` + `MarkdownTableParser`) scans the
    table range that `HighlightMapper.visitTable` already clamps (header line, delimiter line → per-column `Alignment`,
    body rows; cells split on unescaped `|`, trimmed, padded / truncated to the column count like GFM) and
    `HighlightPlan.tables` carries the result (`shifted` moves / drops them like spans). `TablePreviewController`
    (shared) is the block preview for tables: while Live Preview is on,
    every table that starts at a line start (not in a list item / quote) is collapsed unless the editor is first
    responder and the selection touches it (caret from the header line start to the last row's line end, both
    inclusive; the trailing empty line of a table-ending document counts; a selection ending right before the table
    does not). Collapsed = the header paragraph gets the hidden-font display paragraph with `paragraphSpacing` =
    `TablePreviewLayout.reservedHeight` (`BlockFragmentProvider.collapsedBlockReservation` serves Front Matter and
    tables), the delimiter / body paragraphs are excluded from enumeration, and `TablePreviewOverlayView`
    (AppKit / UIKit, one item view per table keyed by its start offset, non-hit-testing; the renderer skips rows
    outside the dirty rect) draws `TablePreviewLayout` (natural column widths; when they do not fit, columns within
    their fair share keep their width, the rest share the remainder proportionally with `minimumColumnWidth` floors
    subtracted from the others, and cells wrap; header row first) with `TablePreviewRenderer`. Expanded = the whole
    block is exempt from the line-level marker concealing (`TablePreviewController.exemptRanges`, checked by
    `EditorContentStorageDelegate` before the concealer), so an expanded table reads as Source. Cell text is
    `TablePreviewModel` (positions relative to the table start, so a moved table reuses it): the storage's attributed
    substring (fonts, strikethrough) + Theme colours from the plan's spans (macOS keeps colours in rendering
    attributes) minus the concealable markers and the `\` of `\|` (overlapping removals merged first); spans and
    markers are bucketed per table in one pass (`bucket`) and looked up per cell through `RangeIndex`. Models are
    built lazily (only for a table about to be collapsed) and reused across parses by (text, table relative to its
    start, relative spans + markers, theme generation); layouts by (model, width, appearance). Edits that touch a table
    (`MarkdownTable.isTouched(byEditBefore:)`: inside, an insertion at its first character or at its content end, the
    deletion of the newline before it, but not an insertion on the line after it; `HighlightPlan.shifted` uses the same
    rule) drop it from the model until the next parse (expanded, no clicks); later tables shift; a presented table
    whose header start is edited while `canPresent` is false is dropped from the presentation at once (a stale start
    would exclude the real header paragraph from enumeration). `HighlightMapper` corrects inline positions inside
    cells that contain `\|` (cmark-gfm reports them shifted left by one per escape in the same cell) and clamps a
    table that follows a paragraph to the header line's content start (a table in a list item never starts at a line
    start, so it stays Source). `MarkdownEditorEngine.tablePreviewEntry(for:)` places the grid at the text's left edge
    (`lineFragmentPadding`) below the hidden header line + `topMargin`; `viewportLayoutWillBegin()` clears the
    per-table frames so a stale frame of a table scrolled out of the viewport never catches a click;
    `tableCaretRange(atPoint:)` maps a click / tap to the end of the cell (`MarkdownTextView.expandTable(atPoint:)`,
    and `shouldInterceptTap` on iOS).
  - Code blocks (Laperm ADR 0020): `LapermCore/MarkdownCodeBlock.swift` carries what `HighlightMapper.visitCodeBlock`
    finds for every fenced / indented code block (`range` = the `.codeBlock` span minus the trailing newline cmark
    reports for indented blocks, `lineStart` = the physical line start before the indent, `isFenced` — decided by the
    indent columns before the start for top-level blocks: 4 or more means indented even when the first line looks like
    a fence —, `isClosed` — the closing fence must be the same character, at least as long as the opening one and
    followed by whitespace only —, `isNested` = inside a list item / quote (parent is not the Document), `language` =
    first word of the info string, `contentRange` = the content lines without fences, from the physical line start
    (nil when there is none; a trailing blank line counts as a line), `contentIndent` = the opening fence's indent
    columns / 4 for indented blocks; `contentLineRanges(in:)` and `displayRange(ofContentLine:in:)` strip that indent
    once per line, tab = next multiple of 4, a tab crossing the indent is removed whole) as `HighlightPlan.codeBlocks`
    (`shifted` uses `isTouched`, which is the table rule applied from `lineStart`). `CodeBlockPreviewController`
    collapses, while Live Preview is on, every **closed, not nested** block (a block in a list item / quote — also on a
    continuation line — and an unclosed fence stay Source) unless the editor is first responder and the selection
    touches the block's paragraphs (from `lineStart` — the indentation of an indented block counts — to the content
    end, trailing empty line of a block-ending document included). Collapsed = the first line's paragraph (the opening fence, or the first code line
    of an indented block, which starts at its line start even though `range.location` is after the indent) gets the
    hidden-font display paragraph with `paragraphSpacing` = `CodeBlockPreviewLayout.reservedHeight`, the other paragraphs
    are excluded, no `CodeBlockFragment` decoration, and `BlockPreviewOverlayView<CodeBlockPreviewEntry>` draws the box:
    full text-container width like the Source box (`x` = container origin), `codeBlockBackground` fill with the fragment's
    corner radius, a header strip (`headerHeight` 18pt) with the language label (`syntaxMarker` colour, system font at
    0.8 × the code size) and the copy button (two rounded squares; a checkmark for `copiedFeedbackDuration` 1.5 s after a
    copy) right-aligned, then the content lines (`CodeBlockPreviewModel`: language + lines with `displayOffset` /
    `lineEndOffset` relative to the block start; `copyText` joins them) laid out and hit-tested by one TextKit 1 stack
    (`CodeBlockPreviewLayout.TextLayout`, code font / colour from the Theme's `codeBlock` style, word wrap, Theme line
    spacing; `==` is identity because it is rebuilt only for a new model / width / appearance), inset left and right by
    `Appearance.textInset` = the view's `lineFragmentPadding` (fed by the engine through
    `BlockPreviewController.lineFragmentPaddingDidChange`), so the collapsed code starts at the same x as the expanded
    Source text; the label and button keep `horizontalPadding` 8pt from the right edge. Expanded = Source look,
    exempt from line-level concealing. A click / tap (`MarkdownTextView.expandCodeBlock(atPoint:)` after
    `copyCodeBlock(atPoint:)`, via `MarkdownEditorEngine.codeBlockCaretRange` / `codeBlockCopyTarget`; on iOS
    `shouldInterceptTap` claims touches over the box and the button) puts the caret at the character nearest the point
    (`caretOffset(at:)`: header / above → first line start, below → last line end, box + 4pt slack otherwise nil; the
    right half of a glyph rounds to the end of its composed character sequence, never inside a surrogate pair) or
    copies `copyText` to the pasteboard (`NSPasteboard.general` / `UIPasteboard.general`) without expanding and shows
    the checkmark (`noteCodeBlockCopied`, redraw only). No syntax highlighting inside the box (deferred).
  - Link previews (Laperm ADR 0046): `HighlightMapper.visitParagraph` adds a `LinkPreviewCandidate` to
    `HighlightPlan.linkPreviews` for every top-level paragraph (parent is the Document) that is one line whose only
    non-whitespace content is one bare `http(s)://` URL found by `appendBareURLs` (`range` = the whole line without its
    newline, `urlRange`, `destination`; `[]()`, `<URL>`, a URL in a sentence, list items, quotes, tables and a trailing `.`
    are not candidates; `shifted` / `isTouched` are the table rule). `LinkPreviewController` =
    `BlockPreviewController<LinkPreviewSource>`: the source's `makeLayout` is nil until the injected `LinkPreviewProvider`
    (`linkPreview(for:) async -> LinkPreview?`, `Sendable`; `MarkdownEditorView.linkPreviewProvider(_:)` /
    `MarkdownTextView.linkPreviewProvider`, nil = feature off) has answered, so a loading or unavailable URL stays plain
    text. `LinkPreviewStore` (engine-owned) keeps one request per written URL (first 100 candidates of a document,
    `update(destinations:)` cancels the ones that left, `provider` / option changes reset), loads the `og:image` through
    the engine's `ImageLoader` on first layout (file URLs always, http(s) only with `allowsRemoteImages`) and calls
    `onChange(destinations)` → `MarkdownEditorEngine.linkPreviewsDidLoad` → `BlockPreviewController.invalidateLayouts(where:)`
    (drops the cached layouts of those destinations only and re-presents: collapse, re-reserve or redraw; the paragraph
    regeneration waits for `mouseTrackingDidEnd` while a drag is in progress). A task cancelled before it runs never calls
    the provider. `LinkPreviewOptions.isEnabled` false = no candidates and no requests. The controller has
    `exemptsExpandedBlocks = false`: a loading / unavailable candidate is not exempt from concealing, so its URL stays a
    rendered link that opens on click (ADR 0031). `LinkPreviewLayout` (title 1 line bold, description ≤ 2 lines, site name or host 1 line, 88 pt
    aspect-fill square image on the right when loaded and the text column keeps ≥ 60 pt, width = min(container, 560),
    strings capped before layout (300 / 600 / 200 characters), `codeBlockBackground`, `link` colour, body colour at 70 % /
    50 %, drawn with `.truncatesLastVisibleLine`) and `BlockPreviewOverlayView<LinkPreviewEntry>`
    placed at the text's left edge by `linkPreviewEntry(for:)`. The whole card is a rendered link:
    `linkPreviewHit(atPoint:)` runs first in `linkHit` with the written destination, `isRendered`, edit caret at the URL's
    end — so clicks / taps open through `onOpenLink` (`opensRenderedLinksOnClick`), Cmd+click / Cmd+tap (`openLink(atPoint:)`
    checks the card first), the menu offers Open / Copy / Edit, and `shouldInterceptTap` claims the touch on iOS. Expanding = the caret touching the line (arrow keys from a neighbour,
    Edit) or an edit touching it (Backspace at the next line's start). Tests: `LinkPreviewTests.swift` (controller, store,
    layout, text view) with a `StubLinkPreviewProvider` that can hold answers; `UIKit/LinkPreviewTests.UIKit.swift`.
  - Image loading: `ImageLoader.imageURL(forDestination:baseURL:)` (default `ImageURLResolver`) turns the written destination
    into the URL `loadImage(for:)` gets; a host without image files returns its own scheme there. Only http(s) follows
    `allowsRemoteImages` (`ImagePreviewController.isRemote`). `DefaultImageLoader` fetches http(s) through `RemoteImageFetcher`
    with `RemoteImageOptions` (no cookies / credentials, 50 MB cap counted while receiving, `allowsRequest` asked for the first
    URL and every redirect target before a request is sent; the default session is shared, a host's configuration gets its own).
    `retryFailedImages()` (text view, proxy) reloads only the failed images, Link Preview card images included. Destinations
    are logged as a hash and errors as domain + code: a URL can carry a signature. Overlay frames start at
    `MarkdownEditorEngine.reservationTop(of:)`, which ignores the empty extra line TextKit 2 adds after a trailing newline
    (it lies below the reservation).
  - Typing attributes (shared): after every highlight and every selection change, `MarkdownEditorEngine.refreshTypingAttributes()`
    sets the text view's typing attributes to what `Highlighter.typingAttributes(at:in:updating:)` says the next character
    at the caret will get from the plan (body font / paragraph style, plus the styles of the spans the insertion joins:
    inside a span, or at the end of an ATX heading / a block line; never after a closing marker, after a Setext underline
    or on the line after a heading; colours too on UIKit, where they live in the storage). IME marked text is drawn with
    the typing attributes and the highlight waits for the commit, so without this `## ` + composition showed body size and
    the line after a heading composed at heading size on iOS. Left alone while marked text exists.
  - Editing assistance (`EditingAssistant`, line-based, no parser): Return continues list items and `> ` quotes (also
    `> - item`; an empty item / quote line leaves one level), Backspace at an item's content start removes the marker
    (on a quote line one `>`), Tab renumbers an ordered item to follow the previous item at the new depth, or to 1
    (CommonMark: a list not starting at 1 cannot interrupt a paragraph). The views go through
    `MarkdownEditorEngine.newlineCommand` / `indentCommand` / `deleteMarkerCommand` / `toggleCheckboxCommand`, which use
    the plan's `codeBlocks`: inside a code block Return keeps the line's indentation and nothing else applies.
  - Live Preview conceals thematic-break characters (top-level only) and Setext underlines too; `ThematicBreakFragment`
    draws the rule across the container width. A hidden Setext underline collapses its whole line (no
    `minimumLineHeight`, no line spacing; `MarkdownEditorEngine.setextUnderlines` passes them to the concealer as
    `collapsing`), and `gutterLine(for:)` gives no number to a fragment under 1pt high. `FoldingController.noteEdit` shifts the outline until the next parse
    (the parse waits for IME commits, and stale positions put gutter chevrons on the wrong line).
  - Block decorations (`BlockFragmentProvider.noteEdit`) follow edits until the next parse for the same reason: an edit
    inside a decoration (after its start, ending on its last line) grows or shrinks it by `delta` instead of dropping it,
    so the paragraph being composed keeps its code block / table box and quote bar. The edited range IME composition
    reports can run from the insertion point to the paragraph's line break, so an edit that reaches the decoration's end,
    or goes past it by exactly one line break (decoration not ending in one), still counts as inside. An insertion right
    after a decoration that ends in a line break is the next line and leaves it unchanged; an edit across its start drops it.
  - Names hosts match against the parser: `WikiLinkReference.canLink(target:heading:isEmbed:)` (runs the real parser on the
    link, so completion candidates never drift from it) and `Sequence<OutlineItem>.first(named:)` /
    `MarkdownEditorProxy.scrollToHeading(named:)` (current outline only; waiting for another document's outline is the host's
    job, the editor cannot tell which document a request is for).
  - Header view (shared API, platform hosting): `.headerView(height:_:)` on `MarkdownEditorView` (or
    `MarkdownTextView.headerView` / `headerHeight`) puts a SwiftUI view above the text *inside the scrolled
    content* (Laperm shows the note title there, Obsidian-style). The text view hosts it (`NSHostingView` /
    `UIHostingController` with `sizingOptions = []`, kept on the coordinator and reused on updates), pushes the
    text down by the fixed height (`textContainerInset.height` on AppKit — symmetric, so the same space appears
    below the text — and `textContainerInset.top` on UIKit, restored to the UITextView default when removed)
    and places the header at the text container's horizontal position (margins + `lineFragmentPadding`) in
    `layout()` / `layoutSubviews()`. On UIKit `gestureRecognizerShouldBegin` refuses the text view's own
    recognizers (caret placement, edit tap, hover) over the header so its controls receive the touch; the scroll
    pan and pinch still begin there. On UIKit the host is set through `headerViewController`, which the text view
    adds as a child of the nearest view controller while it is in a window (SwiftUI `@FocusState` / keyboard focus
    needs the view-controller hierarchy) and detaches when it leaves the window or is replaced. On AppKit the
    text view returns the header in `accessibilityChildren()` (an AXTextArea hides its subviews otherwise), so
    XCUITest and assistive technologies can reach its controls. Programmatic `@FocusState` focus inside the
    AppKit host does not work (a click does). The header does not inherit the SwiftUI environment of the host view.
    `.headerView(_:)` (no height) wraps the content in `AutoHeightHeader` (a `VStack` of the content at its ideal
    height via `fixedSize(horizontal: false, vertical: true)`, measured with `onGeometryChange`) and writes the
    measured height to `MarkdownTextView.headerHeight`, so a wrapping title grows the header; in that mode the editor
    view owns `headerHeight`. `headerHeight.didSet` also calls `layoutHeader()` directly because the measurement can
    arrive from inside the header's own layout pass, where a `needsLayout` set on AppKit is dropped, and on AppKit
    re-lays out the viewport on the next run loop (line numbers, images and the Front Matter table were collected
    against the old `textContainerOrigin`).
  - Embed (Laperm ADR 0045, `AttachmentStore.swift`): the host saves images, the editor inserts the reference.
    `MarkdownTextView.attachmentStore` (weak; `.attachmentStore(_:)` on the SwiftUI view) is an `AttachmentStore`
    (`store(_ source: ImageAttachmentSource) async -> String?`: data + the original file name when there is one + the UTType
    identifier in, the path relative to the document's folder out, nil = not saved, nothing inserted; `canInsert()` — default
    true — is asked after every source is stored and a false means the host moved to another document: nothing is inserted). While it is set, an image
    paste (`paste(_:)` before the URL linkify), an image drop (`performDragOperation` on AppKit, `UITextDropDelegate` with
    `dropPerformer = .delegate` on UIKit) and `embedImages(_:at:)` / `MarkdownEditorProxy.embedImages` run `ImageEmbedder`: every
    source goes through the store, the returned paths become `MarkdownLinkSyntax.imageEmbeds` (`![](path)`, `<…>` around a path
    with whitespace / parentheses / `<` `>`, one image per line) and are inserted with one `perform(EditCommand)` at the
    caret (paste; the start of the selection at completion, never replacing text selected meanwhile) or the drop location
    (clamped to the document) — one undo removes them all
    and never touches the saved files. `ImageSourceReader` picks what to embed: image data first (PNG kept, other raw
    clipboard data converted to PNG with no name), then image file URLs (name and format kept), text never; an
    `NSItemProvider` with a `suggestedName` is a user's file (Photos / Files drags) and keeps the format its name says
    (`imageType(forNamed:among:)`), and a file-URL-only provider counts as an image only when its suggested name has an image
    extension (a PDF URL stays a normal paste). `MarkdownLinkSyntax` writes `&` as `&amp;` (entity references are decoded once,
    `\&` is not an escape in a destination) and wraps a path with a backslash in `<…>` with the backslash escaped. On AppKit
    `readablePasteboardTypes` adds PNG / TIFF / file URLs while a store is set (drag registration follows), on UIKit
    `canPerformAction(paste:)` answers true for an image-only pasteboard. `droppedItemHandler` (`.onDropItems(ofTypes:_:)`) is the
    second drop hook: the host's own pasteboard types (Laperm's sidebar rows) become text at the drop point.
  - `Sources/LapermEditor/AppKit/`: `MarkdownTextView: NSTextView`, ruler gutter, overlays, and the
    macOS-only `TextInputInterceptor` (Vim) / `InsertionPointStyle` APIs. `focus()` / `MarkdownEditorProxy.focus()`
    (macOS) makes the text view first responder, or, while it is not in a window yet, once it is: SwiftUI creates the
    view before it inserts it, and a host's notification (the first highlight) can arrive in between. The deferred
    request runs on the next main-queue turn after `viewDidMoveToWindow` (not inside the insertion) and only once.
  - `EditorMargins` (shared): horizontal margins as a pure `horizontalInsets(viewWidth:gutterWidth:fontSize:)`
    rule (minimum per side + maximum text width in ems, centered, rounded up to whole points so the
    minimum holds and the maximum is not exceeded; non-finite values count as no margin). The AppKit
    view applies `symmetricHorizontalInset` (the smaller side, so a margin wider than half the view
    still leaves a positive container width) via `textContainerInset` from `setFrameSize`; the UIKit
    view folds the gutter width into `textContainerInset.left` and recomputes in `layoutSubviews`
    before `super` (UITextView sizes the container from the inset in that pass). Toggling
    `showsLineNumbers` on a wide view leaves the insets unchanged, so the UIKit view re-runs the
    viewport layout on the next pass to refill the gutter.
    A host may stretch the UIKit view under the bars of the screen and set
    `contentInsetAdjustmentBehavior = .always`: UITextView then sizes the container from the width the
    bars leave free (`adjustedContentInset` left and right), so the margins, the header and the gutter's
    place are measured in that width (`unobscuredWidth`), and `adjustedContentInsetDidChange` asks for
    a new layout.
  - `Sources/LapermEditor/UIKit/`: `MarkdownTextView: UITextView`, gutter as a viewport-pinned subview
    (text is inset via `textContainerInset.left`), overlays. Links open via the long-press edit menu
    ("Open Link", localized in `Resources/Localizable.xcstrings`) or Cmd+tap; Cmd+hover underlines
    on iPad pointer. No input interceptor / insertion point style on iOS.
    The text view adds its own `contentInset.bottom` for a docked keyboard (including the
    `inputAccessoryView`; floating / split keyboards and keyboards on another screen are ignored)
    from the keyboard frame notifications, on top of whatever inset the host set, so SwiftUI hosts
    apply `.ignoresSafeArea(.keyboard)` to the editor instead of letting it shrink;
    `adjustsContentInsetForKeyboard = false` (or the `.adjustsContentInsetForKeyboard(false)`
    modifier) opts out. A view added while the keyboard is up catches up from a per-screen cache.
    The frame is converted from the coordinate space of the screen the notification names
    (`notification.object`); the window's screen is read through `windowScene` (`window.screen` only for a
    scene-less window, as in the tests), never `UIScreen.main`.
    When the new inset would hide the caret, the reveal scroll sets `contentOffset` inside the same
    keyboard animation block as the inset (never `scrollRangeToVisible`, whose own timer-driven
    animation lags the keyboard and re-lays out every frame); while that animation runs,
    `viewportBounds(for:)` and the gutter frame add the traversed range so the departing text and
    line numbers stay rendered. The visible area subtracts the whole post-keyboard
    `adjustedContentInset.bottom` (host inset + safe area + keyboard). A caret more than one view
    height away is jumped to without animation instead of laying out everything in between.
  - Platform-specific files carry a `.AppKit.swift` / `.UIKit.swift` suffix because Xcode rejects
    two source files with the same basename in one target.
- Tests: `Tests/LapermEditorTests/*.swift` are macOS (`#if os(macOS)`); `Tests/LapermEditorTests/UIKit/` are iOS
  (`#if canImport(UIKit)`). Run iOS tests with:
  `xcodebuild test -scheme LapermEditor-Package -destination 'platform=iOS Simulator,name=iPhone 17,OS=27.0'`
- Example apps: `ExampleMacOS` and `ExampleiOS` schemes in `Example/Example.xcodeproj`.

## Verification

- **iOS GUI verification uses XCUITest on the simulator**: `ExampleiOSUITests` launches `ExampleiOS`,
  synthesizes taps / typing / long-press, asserts on the text view's value, and saves screenshots
  to `$LAPERM_SCREENSHOT_DIR` (read them to confirm rendering). Run with:
  `TEST_RUNNER_LAPERM_SCREENSHOT_DIR=/path/to/dir xcodebuild test -project Example/Example.xcodeproj -scheme ExampleiOS -destination 'platform=iOS Simulator,name=iPhone 17,OS=27.0'`
  The app writes uncaught ObjC exceptions to `$LAPERM_CRASH_LOG` when that env var is set (the UI test sets it).
- **macOS GUI verification MUST use computer use**: launch the real app, drive it with synthesized keyboard/mouse input, and confirm results with screenshots. Follow the project skill `verifying-macos-gui` (`.claude/skills/verifying-macos-gui/SKILL.md`). Unit tests and a successful build alone do NOT count as end-to-end verification for user-visible behavior.
