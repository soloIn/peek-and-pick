import Foundation
import Testing

import PeekPickCore

@testable import PeekPick

@Suite("日志门面", .serialized)
struct LoggingTests {

    @Test("URL 只留 scheme://host，路径与查询串都不留")
    func addressRedactsPathAndQuery() {
        let url = URL(string: "https://cdn.example.com/a/b/c.jpg?signature=SECRET&expires=1")!
        let address = PickerLog.address(url)
        #expect(address == "https://cdn.example.com")
        #expect(!address.contains("SECRET"))
        #expect(!address.contains("c.jpg"))
    }

    @Test("带端口时保留端口——同一个主机不同端口是两个服务")
    func addressKeepsPort() {
        let url = URL(string: "http://192.168.1.10:8080/wallpaper/1.jpg")!
        #expect(PickerLog.address(url) == "http://192.168.1.10:8080")
    }

    @Test("没有地址或没有主机 → 明确的占位，不是空串")
    func addressFallback() {
        #expect(PickerLog.address(nil) == "(无地址)")
        let opaque = URL(string: "file:///tmp/a.jpg")!
        #expect(PickerLog.address(opaque) == "(无地址)")
    }

    @Test("会话标识只留前 8 位")
    func shortIDKeepsPrefix() {
        #expect(PickerLog.shortID("0123456789abcdef") == "01234567")
        #expect(PickerLog.shortID("") == "(无)")
    }

    @Test("里程碑行必须带出前台/后台——这是判断接管有没有发生的主要依据")
    func milestoneCarriesMode() {
        #expect(PickerLog.milestone("intent installed", isForeground: true) == "intent installed mode=foreground")
        #expect(PickerLog.milestone("intent installed", isForeground: false) == "intent installed mode=background")
    }

    @Test(
        "收口原因都以稳定的字符串进日志，不留裸 Swift 描述",
        arguments: PickCancelReason.allCases
    )
    func settlementDescriptionCarriesReason(reason: PickCancelReason) {
        let text = PickerLog.describe(.cancelled(reason))
        #expect(text.contains(reason.rawValue))
    }

    @Test("选中与需要下一批各有自己的里程碑")
    func outcomeDescriptions() {
        let selection = PickedSelection(
            content: "https://example.com/2.jpg",
            sessionOrdinal: 2,
            batchOrdinal: 2,
            passthroughID: "id-2"
        )
        #expect(PickerLog.describe(.picked(selection)) == "settle picked ordinal=2")
        #expect(PickerLog.describe(.needsMore(sessionID: "abc")) == "settle needsMore")
    }

    @Test("失败分类的名称可以直接进日志")
    func failureDescriptions() {
        #expect(PickerLog.describe(ImageFetchFailure.notFound) == "notFound")
        #expect(PickerLog.describe(.httpStatus(503)) == "httpStatus 503")
        #expect(PickerLog.describe(.transport(.offline)) == "transport offline")
        #expect(PickerLog.describe(.insecureConnectionBlocked) == "insecureConnectionBlocked")
    }

    @Test("四个分类互不相同，改名不会撞车")
    func categoriesAreDistinct() {
        let raws = LogCategory.allCases.map(\.rawValue)
        #expect(Set(raws).count == raws.count)
        #expect(raws.count == 4)
    }
}
