import Foundation
import LapermWeb
import Testing

// 文字コードの宣言は `<meta>` の属性として読む: ほかの属性の値に書かれた `charset=` では決めない。
@Test func theCharsetDeclarationIsAnAttributeNotTextInAnotherAttribute() {
    func charset(_ html: String) -> String? { HTMLTextDecoder.metaCharset(in: Data(html.utf8)) }
    #expect(charset(#"<meta name="description" content="A guide to charset=ISO-8859-1"><meta charset="utf-8">"#) == "utf-8")
    #expect(charset(#"<meta name="description" content="charset=ISO-8859-1">"#) == nil)
    #expect(charset(#"<META CHARSET=Shift_JIS>"#) == "Shift_JIS")
    #expect(charset(#"<meta charset='euc-jp' />"#) == "euc-jp")
    #expect(charset(#"<meta http-equiv="Content-Type" content="text/html; charset=Shift_JIS">"#) == "Shift_JIS")
    #expect(charset(#"<meta content="text/html; charset=EUC-JP" http-equiv="content-type">"#) == "EUC-JP")
    #expect(charset(#"<!-- <meta charset="iso-8859-1"> --><meta charset="utf-8">"#) == "utf-8")
    #expect(charset(#"<meta data-note="charset=windows-1252 >" charset="utf-8">"#) == "utf-8")
    #expect(charset(#"<meta écharset="ISO-8859-1" charset="utf-8">"#) == "utf-8")
    let page = Data(#"<meta name="description" content="A guide to charset=ISO-8859-1"><meta charset="utf-8"><title>Café</title>"#.utf8)
    #expect(HTMLTextDecoder.decode(page, declaredEncoding: nil)?.contains("Café") == true)
}

@Test func undeclaredAndBrokenTextIsStillDecoded() throws {
    // 宣言が無く UTF-8 として読めなければ Shift_JIS / EUC-JP を試す
    let shiftJIS = try #require("宣言なし".data(using: .shiftJIS))
    #expect(HTMLTextDecoder.decode(shiftJIS, declaredEncoding: nil) == "宣言なし")
    let euc = try #require("文字".data(using: .japaneseEUC))
    #expect(HTMLTextDecoder.decode(euc, declaredEncoding: "EUC-JP") == "文字")
    // UTF-8 と宣言したページの不正なバイトは置換文字にする(1 バイトのためにページ全体を別の文字コードで読まない)
    #expect(HTMLTextDecoder.decode(Data("日本語".utf8) + [0xFF], declaredEncoding: "utf-8") == "日本語\u{FFFD}")
}
