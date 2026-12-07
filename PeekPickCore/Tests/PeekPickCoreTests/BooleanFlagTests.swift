import Testing
@testable import PeekPickCore

@Suite("布尔标记的文本解析")
struct BooleanFlagTests {

    @Test("缺席、空串与纯空白都按没有下一批处理（参数未填）")
    func absentMeansFalse() {
        #expect(!BooleanFlag.parse(nil))
        #expect(!BooleanFlag.parse(""))
        #expect(!BooleanFlag.parse("   \n\t"))
    }

    @Test(
        "Shortcuts 布尔转文本、数字、中英文词都认",
        arguments: [
            ("true", true), ("TRUE", true), (" True ", true),
            ("1", true), ("yes", true), ("on", true), ("是", true), ("真", true),
            ("false", false), ("FALSE", false), ("0", false),
            ("no", false), ("off", false), ("否", false), ("假", false), ("无", false),
        ]
    )
    func recognizedSpellings(raw: String, expected: Bool) {
        #expect(BooleanFlag.parse(raw) == expected)
    }

    /// 这条钉的是失败方向的不对称：认不出就关掉，唯一的续加载入口会从末尾那张卡上消失，
    /// 用户无法自救；认成开，只是多一个点了会走 `needsMore` 的按钮，调用方下一轮能纠正。
    @Test("认不出的非空写法按「还有」处理")
    func unknownNonEmptyMeansTrue() {
        #expect(BooleanFlag.parse("maybe"))
        #expect(BooleanFlag.parse("待定"))
        // 绑进来的可能是剩余批次数这类数字。
        #expect(BooleanFlag.parse("3"))
    }
}
