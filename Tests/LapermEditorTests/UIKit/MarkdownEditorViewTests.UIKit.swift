#if canImport(UIKit)
import SwiftUI
import Testing
@testable import LapermEditor
@testable import LapermCore

@MainActor @Test func textViewDidChangeUpdatesBinding() {
    var text = "a"
    let binding = Binding(get: { text }, set: { text = $0 })
    let coordinator = MarkdownEditorView(text: binding).makeCoordinator()
    let textView = MarkdownTextView()
    textView.text = "changed"
    coordinator.textViewDidChange(textView)
    #expect(text == "changed")
}

@MainActor @Test func swiftUIUpdateGuardSuppressesFeedback() {
    var text = "a"
    let binding = Binding(get: { text }, set: { text = $0 })
    let coordinator = MarkdownEditorView(text: binding).makeCoordinator()
    let textView = MarkdownTextView()
    textView.text = "changed"
    coordinator.isUpdatingFromSwiftUI = true
    coordinator.textViewDidChange(textView)
    #expect(text == "a")
}

@MainActor @Test func typingUpdatesBindingThroughCoordinator() {
    // insertText 経由の入力で Coordinator に textViewDidChange が届き Binding が更新されること
    var text = ""
    let binding = Binding(get: { text }, set: { text = $0 })
    let view = MarkdownEditorView(text: binding)
    let coordinator = view.makeCoordinator()
    let textView = MarkdownTextView()
    textView.delegate = coordinator
    textView.insertText("x")
    #expect(text == "x")
}

@Test @MainActor func appliesOptionsModifiers() {
    let loader = DefaultImageLoader()
    let options = ImagePreviewOptions(
        baseURL: URL(filePath: "/docs/"), maxHeight: 200, allowsRemoteImages: true)
    let base = URL(filePath: "/docs/", directoryHint: .isDirectory)
    var openedURLs: [URL] = []
    let proxy = MarkdownEditorProxy()
    let view = MarkdownEditorView(text: .constant("hello"))
        .imagePreviewOptions(options)
        .imageLoader(loader)
        .linkOptions(LinkOptions(opensOnCommandClick: true, baseURL: base))
        .onOpenLink { openedURLs.append($0); return true }
        .foldingEnabled(false)
        .editorProxy(proxy)
    let textView = MarkdownTextView()
    view.apply(to: textView)
    #expect(textView.imagePreviewOptions == options)
    #expect(textView.imageLoader === loader)
    #expect(textView.linkOptions == LinkOptions(opensOnCommandClick: true, baseURL: base))
    #expect(textView.onOpenLink?(URL(string: "https://example.com")!) == true)
    #expect(openedURLs == [URL(string: "https://example.com")!])
    #expect(textView.isFoldingEnabled == false)
    #expect(proxy.textView === textView)
}

@MainActor @Test func outlineChangeIsDeliveredAsynchronously() async {
    let textView = MarkdownTextView()
    var received: [[OutlineItem]] = []
    let view = MarkdownEditorView(text: .constant("# A\nbody"))
        .onOutlineChange { received.append($0) }
    view.apply(to: textView)
    textView.text = "# A\nbody"
    textView.highlightAll()
    #expect(received.isEmpty)
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(received.map { $0.map(\.title) } == [["A"]])
}

@MainActor @Observable private final class ReplacedTextModel { var text = "" }

@MainActor private struct ReplacedTextHost: View {
    @Bindable var model: ReplacedTextModel
    var body: some View { MarkdownEditorView(text: $model.text) }
}

@MainActor private func findMarkdownTextView(in view: UIView) -> MarkdownTextView? {
    if let textView = view as? MarkdownTextView { return textView }
    return view.subviews.lazy.compactMap { findMarkdownTextView(in: $0) }.first
}

/// 条件が満たされるまで(最大 2 秒)SwiftUI の更新を待つ。
@MainActor private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<100 where !condition() { try? await Task.sleep(for: .milliseconds(20)) }
}

/// issue #2: アプリが本文を差し替えたあと、ユーザーが最後に入力した文字列に戻しても、ビューが追う。
@MainActor @Test func bindingReturningToTheLastTypedTextUpdatesTheView() async throws {
    let model = ReplacedTextModel()
    let hosting = UIHostingController(rootView: ReplacedTextHost(model: model))
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
    window.rootViewController = hosting
    window.makeKeyAndVisible()
    hosting.view.layoutIfNeeded()
    await waitUntil { findMarkdownTextView(in: hosting.view!) != nil }
    let textView = try #require(findMarkdownTextView(in: hosting.view!))

    textView.insertText("A")
    await waitUntil { model.text == "A" }
    #expect(model.text == "A")
    for text in ["B", "A"] {
        model.text = text
        await waitUntil {
            hosting.view.layoutIfNeeded()
            return textView.text == text
        }
        #expect(textView.text == text)
    }
    #expect(model.text == "A")
    withExtendedLifetime(window) {}
}
#endif
