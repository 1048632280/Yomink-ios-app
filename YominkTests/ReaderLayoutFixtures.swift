import UIKit
@testable import Yomink

// 固定边距只供分页和交互测试使用，生产布局由阅读设置生成。
extension ReaderLayout {
    static let phone = ReaderLayout(
        topMargin: 50,
        bottomMargin: 30,
        leftMargin: 20,
        rightMargin: 20,
        lineSpacing: 10,
        paragraphSpacing: 14,
        wordSpacing: 0,
        headIndent: 2,
        fontSize: 20,
        fontWeight: 0,
        titleFontWeight: 3,
        titleFontSizeOffset: 1,
        titleLineSpacing: 10,
        titleParagraphSpacing: 14,
        titleWordSpacing: 0,
        widgetTitleTop: 20,
        widgetTitleLeft: 20,
        widgetBottom: 13,
        widgetLeft: 20,
        widgetRight: 20
    )
}
