#if canImport(AppKit)
import AppKit

/// テーマ等の公開 API で使うプラットフォーム共通のフォント型(macOS: NSFont / iOS: UIFont)。
public typealias PlatformFont = NSFont
/// テーマ等の公開 API で使うプラットフォーム共通の色型(macOS: NSColor / iOS: UIColor)。
public typealias PlatformColor = NSColor
/// 画像プレビューで使うプラットフォーム共通の画像型(macOS: NSImage / iOS: UIImage)。
public typealias PlatformImage = NSImage
#elseif canImport(UIKit)
import UIKit

/// テーマ等の公開 API で使うプラットフォーム共通のフォント型(macOS: NSFont / iOS: UIFont)。
public typealias PlatformFont = UIFont
/// テーマ等の公開 API で使うプラットフォーム共通の色型(macOS: NSColor / iOS: UIColor)。
public typealias PlatformColor = UIColor
/// 画像プレビューで使うプラットフォーム共通の画像型(macOS: NSImage / iOS: UIImage)。
public typealias PlatformImage = UIImage
#endif

/// セマンティックカラーの両 OS 対応。名前が AppKit / UIKit で異なるものだけをまとめる。
extension PlatformColor {
    #if canImport(AppKit)
    static var lapermLabel: PlatformColor { .textColor }
    static var lapermSecondaryLabel: PlatformColor { .secondaryLabelColor }
    static var lapermTertiaryLabel: PlatformColor { .tertiaryLabelColor }
    static var lapermTextBackground: PlatformColor { .textBackgroundColor }
    static var lapermSeparator: PlatformColor { .separatorColor }
    static var lapermLink: PlatformColor { .linkColor }
    #else
    static var lapermLabel: PlatformColor { .label }
    static var lapermSecondaryLabel: PlatformColor { .secondaryLabel }
    static var lapermTertiaryLabel: PlatformColor { .tertiaryLabel }
    static var lapermTextBackground: PlatformColor { .systemBackground }
    static var lapermSeparator: PlatformColor { .separator }
    static var lapermLink: PlatformColor { .link }
    #endif
}

extension PlatformFont {
    /// `traits` を足したフォント。大きさと書体は保つ。足せない性質(イタリックの無い書体など)はそのまま。
    func lapermAdding(_ traits: MarkdownTheme.FontTraits) -> PlatformFont {
        guard !traits.isEmpty else { return self }
        #if canImport(AppKit)
        var symbolic = fontDescriptor.symbolicTraits
        if traits.contains(.bold) { symbolic.insert(.bold) }
        if traits.contains(.italic) { symbolic.insert(.italic) }
        if symbolic != fontDescriptor.symbolicTraits,
           let font = NSFont(descriptor: fontDescriptor.withSymbolicTraits(symbolic), size: pointSize) {
            return font
        }
        // 記述子で作れない書体は NSFontManager で(同じ書体の中で探す)。
        var font = self
        if traits.contains(.bold) { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
        if traits.contains(.italic) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        return font
        #else
        var symbolic = fontDescriptor.symbolicTraits
        if traits.contains(.bold) { symbolic.insert(.traitBold) }
        if traits.contains(.italic) { symbolic.insert(.traitItalic) }
        guard symbolic != fontDescriptor.symbolicTraits,
              let descriptor = fontDescriptor.withSymbolicTraits(symbolic) else { return self }
        return UIFont(descriptor: descriptor, size: pointSize)
        #endif
    }
}

#if canImport(AppKit)
/// NSTextStorageDelegate の編集種別。Swift オーバーレイでの型名が AppKit / UIKit で異なる。
typealias TextStorageEditActions = NSTextStorageEditActions
#else
typealias TextStorageEditActions = NSTextStorage.EditActions
#endif
