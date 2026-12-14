# LapermEditor

A TextKit 2–based Markdown editor library for macOS and iOS, written in Swift 6.

## Features

- Live syntax highlighting driven by [swift-markdown](https://github.com/swiftlang/swift-markdown) (GFM: tables, task lists, strikethrough, autolinks)
- Incremental re-highlighting on edit
- Live Preview (`.livePreviewEnabled(true)` / `isLivePreviewEnabled`): syntax markers (heading `#`, emphasis / strikethrough / inline-code delimiters, link and image brackets, blockquote `>`) are drawn with (practically) zero width on every line except the ones the caret or selection touches; while the editor is not first responder (keyboard dismissed on iOS, another view focused on macOS) every line hides them, so an unfocused note reads like a rendered page. The text storage is never changed — copying still yields plain Markdown. Code fences and task checkboxes stay visible.
- Live Preview tables: a GFM table that starts at a line start is drawn as a grid (column alignment from the delimiter row, inline styles kept, cells wrap when the table is wider than the text) while the caret is outside it or the editor is not first responder; a click / tap on a cell puts the caret at the end of that cell and shows the Markdown source of the whole table. The same mechanism renders Front Matter as a key / value table.
- Line-number gutter with heading fold markers
- Outline (heading) folding and outline change callbacks
- Inline image preview for image references
- Link detection with click / Cmd+tap opening and hover underlines
- Find and replace inside the note with the system UI: the macOS find bar (`usesFindBar`, incremental) and the iOS find navigator (`isFindInteractionEnabled`); `showFind(replace:)` on the text view and the proxy opens it. Matches are found in the raw Markdown (hidden syntax markers included) and in folded sections, which unfold when a match inside them is selected
- Editing assistance (list continuation, indentation, task toggling)
- Block decorations: code blocks as one full-width rounded box with vertical padding (`MarkdownTheme.codeBlockVerticalPadding`; a code block that starts at the very first paragraph gets no top padding because TextKit ignores `paragraphSpacingBefore` there), blockquote bars drawn in a display-only paragraph indent (`MarkdownTheme.blockquoteIndent`, default 16 pt) so the bar keeps one x across every line and stays clear of the text, thematic-break rules, table backgrounds
- Customizable `MarkdownTheme`, including `lineSpacing` (extra points between lines, applied as the paragraph style's `lineSpacing`; TextKit 2 puts it above every line except the document's first, and block decorations keep it outside the box)
- macOS only: `TextInputInterceptor` for Vim-style key handling and `InsertionPointStyle` (block / bar cursors)

## Requirements

- Swift 6.4 toolchain / Xcode 27
- macOS 26+ or iOS 27+

## Installation

Add the package to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/k-ymmt/LapermEditor.git", branch: "main"),
],
targets: [
    .target(
        name: "MyApp",
        dependencies: [
            .product(name: "LapermEditor", package: "LapermEditor"),
        ]
    ),
]
```

Four library products are available:

| Product | Contents |
| --- | --- |
| `LapermEditor` | SwiftUI `MarkdownEditorView`, `MarkdownTextView` (NSTextView / UITextView), gutter, overlays |
| `LapermCore` | Foundation-only parser, highlight model, folding state, editing assistant |
| `LapermLinkPreview` | `LinkPreviewService`, a ready-made `LinkPreviewProvider` that fetches and caches the pages (optional) |
| `LapermWeb` | Foundation-only rules for fetching from the web: size-capped download, private-address rule, HTML text decoding |

## Usage

```swift
import LapermEditor
import SwiftUI

struct ContentView: View {
    @State private var text = "# Hello\n\nSome *Markdown*."
    @State private var outline: [OutlineItem] = []

    var body: some View {
        MarkdownEditorView(text: $text)
            .showsLineNumbers(true)
            .editorMargins(.readable)
            .foldingEnabled(true)
            .livePreviewEnabled(true)
            .editingOptions(EditingOptions(completesPairs: false))
            .onOutlineChange { outline = $0 }
            .onOpenLink { url in
                // Return true when the link has been handled.
                false
            }
            // iOS: the text view insets its own content for the keyboard (and its
            // inputAccessoryView), so stop SwiftUI from shrinking the editor as well.
            .ignoresSafeArea(.keyboard)
    }
}
```

`.headerView(height:) { ... }` puts a SwiftUI view above the text inside the scrolled content (a
note title, for example); it is aligned with the text's margins and the text starts below it.
`.headerView { ... }` (no height) sizes the header to its content instead: the content is laid out at
the header's width with its ideal height, and the text follows when that height changes (a title that
wraps onto a second line, for example).

`.attachmentStore(store)` lets the host save pasted or dropped images (and images handed to
`MarkdownEditorProxy.embedImages`): the `AttachmentStore` returns the saved file's path relative to the
document, and the editor inserts `![](path)` (one per line, one undo). Without a store, images are not
accepted. `.onDropItems(ofTypes:) { data in ... }` turns drops of the host's own pasteboard types into text
at the drop point.

### Link previews

With Live Preview on, a line that is only a bare URL becomes a card once a `LinkPreviewProvider` answers for it.
The editor itself never fetches a page: without a provider the feature is off. `LapermLinkPreview` has a standard one.

```swift
import LapermLinkPreview

// Keep one for the whole app (it shares requests and the cache between editors).
let linkPreviews = LinkPreviewService(
    cacheDirectory: .cachesDirectory.appending(path: "com.example.MyApp/LinkPreviews", directoryHint: .isDirectory))

MarkdownEditorView(text: $text)
    .livePreviewEnabled(true)
    .linkPreviewProvider(linkPreviews)
```

It reads only the `<head>` of `http(s)` HTML pages (512 KB, 10 seconds, four at a time, no cookies, a browser-like
User-Agent), and sends nothing to localhost or private addresses, redirect targets included. The rule looks at host
names only, not at what they resolve to: an internal DNS name that points into the local network is fetched. On iOS and
macOS the system asks the user before an app reaches the local network, and the package relies on that prompt rather
than resolving names itself (which would not stop a name that resolves differently a moment later). Pages are cached for
7 days, failures for an hour in memory.
`LinkPreviewFetchPolicy` changes the timeout, the size cap and the User-Agent.

The card's image is loaded by the editor's `ImageLoader`. To keep images away from private addresses as well:

```swift
import LapermWeb

DefaultImageLoader(remoteImageOptions: RemoteImageOptions { url in
    url.host().map { !PrivateAddressRule.isPrivate(host: $0) } ?? false
})
```

On iOS, `.keyboardAccessory { ... }` puts a SwiftUI view above the keyboard, and
`.adjustsContentInsetForKeyboard(false)` hands keyboard avoidance back to SwiftUI (drop the
`.ignoresSafeArea(.keyboard)` in that case).

## Example apps

`Example/Example.xcodeproj` contains `ExampleMacOS` (with a Vim-mode demo) and `ExampleiOS` schemes.

## Tests

```bash
swift test
```

iOS tests run on the simulator:

```bash
xcodebuild test -scheme LapermEditor-Package -destination 'platform=iOS Simulator,name=iPhone 17,OS=27.0'
```
