import CoreText
import SwiftUI
import XCTest
@testable import NovelReaderApp

final class ReaderTypographyTests: XCTestCase {
    func testPunctuationUsesCompactMetricsWithoutChangingSourceText() {
        let text = "　　她停下脚步，看了看书页。然后说：“Hello, world!”\n下一段。"
        let attributed = ReaderTypography.attributedParagraph(text, fonts: ReaderTypography.punctuationFonts(theme: .classic))
        XCTAssertEqual(String(attributed.characters), text)
        for index in attributed.characters.indices {
            let character = attributed.characters[index]
            if ReaderTypography.compactPunctuation.contains(character) {
                XCTAssertNotNil(attributed[index..<attributed.characters.index(after: index)].font)
            }
        }
    }

    func testCompactPunctuationMetricsAcrossBuiltInFonts() {
        for design in ReaderFontDesign.allCases {
            var theme = ReaderTheme.classic
            theme.fontDesign = design
            let width = ReaderTypography.compactPunctuation.reduce(0.0) { total, character in
                let font = ReaderTypography.punctuationFont(theme: theme, character: character)
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: String(character), attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font
                ]))
                return total + CTLineGetTypographicBounds(line, nil, nil, nil)
            }
            XCTAssertGreaterThan(width, theme.fontSize * 2)
            XCTAssertLessThan(width, theme.fontSize * 5, "Punctuation must not retain a full em of trailing whitespace: \(design)")
        }
    }

    func testDefaultChineseTypographyUsesLeftAlignmentAndDoesNotStretchShortParagraphs() throws {
        let shortParagraph = "五个字短段"
        let chapter = Chapter(index: 0, title: "第一章", url: nil, localText: shortParagraph + "\n　　自带缩进的短句。", isDownloaded: true)
        let theme = ReaderTheme.classic
        XCTAssertEqual(theme.effectiveTextAlignment, .left)

        let document = ReaderTypographyEngine.shared.document(chapter: chapter, theme: theme)
        XCTAssertEqual(document.text.string, chapter.title + "\n" + chapter.localText)

        let nsText = document.text.string as NSString
        let shortRange = nsText.range(of: shortParagraph)
        XCTAssertNotEqual(shortRange.location, NSNotFound)
        let style = try XCTUnwrap(document.text.attribute(.paragraphStyle, at: shortRange.location, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(style.alignment, .left)
        XCTAssertGreaterThan(style.firstLineHeadIndent, 0)

        let indentedRange = nsText.range(of: "　　自带缩进的短句。")
        XCTAssertNotEqual(indentedRange.location, NSNotFound)
        let indentedStyle = try XCTUnwrap(document.text.attribute(.paragraphStyle, at: indentedRange.location, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(indentedStyle.firstLineHeadIndent, 0, "Source text already carrying full-width indentation must not be double-indented")

        // Verify CoreText layout width of the 5-char paragraph stays natural (never stretched across the 350pt column).
        let columnWidth: CGFloat = 350
        let pagination = ReaderPaginator.shared.paginate(document, pageSize: CGSize(width: columnWidth, height: 600))
        let frame = try XCTUnwrap(pagination.pages.first?.frame)
        let lines = CTFrameGetLines(frame) as! [CTLine]
        let shortLine = try XCTUnwrap(lines.first { line in
            let r = CTLineGetStringRange(line)
            return r.location <= shortRange.location && (r.location + r.length) >= (shortRange.location + shortRange.length)
        })
        let renderedWidth = CTLineGetTypographicBounds(shortLine, nil, nil, nil)
        XCTAssertLessThan(renderedWidth, columnWidth * 0.65, "Short 5-character paragraph must not stretch across full line width")
    }

    func testLegacyThemeWithoutAlignmentFieldDefaultsToLeft() throws {
        var encoded = try JSONEncoder.appEncoder.encode(ReaderTheme.classic)
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        obj.removeValue(forKey: "textAlignmentRawValue")
        encoded = try JSONSerialization.data(withJSONObject: obj)
        let decoded = try JSONDecoder.appDecoder.decode(ReaderTheme.self, from: encoded)
        XCTAssertEqual(decoded.effectiveTextAlignment, .left)
    }
}

