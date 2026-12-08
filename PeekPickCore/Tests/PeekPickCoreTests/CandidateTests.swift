import Testing
@testable import PeekPickCore

@Suite("候选分类")
struct CandidateClassificationTests {

    @Test("含空白的字符串一律判文本，原文逐字节保留")
    func whitespaceMeansText() {
        let raw = "这是一段  普通文本\n第二行"
        let candidate = CandidateBatch.build(rawItems: [raw], titles: ["标题"]).first!
        #expect(candidate.isText)
        #expect(candidate.rawValue == raw)
        #expect(candidate.title == "标题")
    }

    @Test("合法 https URL 判为远程图片")
    func httpsIsRemoteImage() {
        let candidate = CandidateBatch.build(rawItems: ["https://example.com/a.jpg"]).first!
        #expect(candidate.remoteURL?.absoluteString == "https://example.com/a.jpg")
        #expect(candidate.isText == false)
    }

    @Test("本地文件路径按纯文本呈现，不读本地内容（AE4）")
    func fileURLIsText() {
        let candidate = CandidateBatch.build(rawItems: ["file:///tmp/IMG_0001.JPG"]).first!
        #expect(candidate.isText)
        #expect(candidate.rawValue == "file:///tmp/IMG_0001.JPG")
    }

    @Test("带 userinfo 的 URL 判文本")
    func userinfoRejected() {
        let candidate = CandidateBatch.build(rawItems: ["https://user:pass@example.com/a.jpg"]).first!
        #expect(candidate.isText)
    }

    @Test(
        "回环地址的各种写法都判文本",
        arguments: [
            "http://127.0.0.1/a.jpg",
            "http://127.1/a.jpg",
            "http://0177.0.0.1/a.jpg",
            "http://0x7f.0.0.1/a.jpg",
            "http://2130706433/a.jpg",
            "http://localhost/a.jpg",
            "http://localhost./a.jpg",
            "http://[::1]/a.jpg",
            "http://[::ffff:127.0.0.1]/a.jpg",
            // 同一地址的合法压缩写法：漏掉它们，回环判定就只认字面量。
            "http://[0::1]/a.jpg",
            "http://[00::1]/a.jpg",
            "http://[::0:1]/a.jpg",
            "http://[0:0:0:0:0:0:0:1]/a.jpg",
            "http://[0000:0000:0000:0000:0000:0000:0000:0001]/a.jpg",
            "http://[::ffff:7f00:1]/a.jpg",
            // 点分尾巴的写法：`::0.0.0.1` 就是 `::1`，拿「IPv4 0.0.0.1 不是回环」去判会放行。
            "http://[::0.0.0.1]/a.jpg",
            "http://[0:0:0:0:0:0:0.0.0.1]/a.jpg",
            "http://[::0.0.0.1]:8080/a.jpg",
            "http://[::127.0.0.1]/a.jpg",
            "http://[0:0:0:0:0:ffff:127.0.0.1]/a.jpg",
        ]
    )
    func loopbackVariantsRejected(raw: String) {
        let candidate = CandidateBatch.build(rawItems: [raw]).first!
        #expect(candidate.isText, "应当被安全策略拦下：\(raw)")
    }

    @Test("链路本地地址判文本")
    func linkLocalRejected() {
        for raw in ["http://169.254.1.1/a.jpg", "http://[fe80::1]/a.jpg"] {
            #expect(CandidateBatch.build(rawItems: [raw]).first!.isText, "应当被拦下：\(raw)")
        }
    }

    @Test("私有网段不拦——用户自己的局域网壁纸服务要靠它")
    func privateRangesAllowed() {
        for raw in ["http://192.168.1.10/x", "http://10.0.0.5/x", "http://172.16.3.4/x"] {
            let candidate = CandidateBatch.build(rawItems: [raw]).first!
            #expect(candidate.remoteURL != nil, "不该被拦：\(raw)")
        }
    }

    @Test("非 http/https 协议判文本")
    func unsupportedSchemeIsText() {
        for raw in ["ftp://example.com/a.jpg", "javascript:alert(1)", "data:image/png;base64,AAA"] {
            #expect(CandidateBatch.build(rawItems: [raw]).first!.isText, "应当判文本：\(raw)")
        }
    }
}

@Suite("名称与透传标识的对位")
struct CandidateMetadataTests {

    @Test("12 项候选项、5 个名称 → 前 5 张有名称，其余无（AE1）")
    func titlesAlignByPosition() {
        let items = (1...12).map { "https://example.com/\($0).jpg" }
        let titles = (1...5).map { "第\($0)张" }
        let candidates = CandidateBatch.build(rawItems: items, titles: titles)
        #expect(candidates.prefix(5).allSatisfy { $0.title != nil })
        #expect(candidates.dropFirst(5).allSatisfy { $0.title == nil })
    }

    @Test("空白名称与缺失名称同义，且都不回退成 URL 尾段")
    func blankTitleIsNoTitle() {
        let items = ["https://example.com/photo-of-a-cat.jpg"]
        let blank = CandidateBatch.build(rawItems: items, titles: ["   "]).first!
        let missing = CandidateBatch.build(rawItems: items).first!
        #expect(blank.title == nil)
        #expect(missing.title == nil)
        #expect(blank.title != "photo-of-a-cat.jpg")
    }

    @Test("名称列表比候选项长时，多余名称被忽略")
    func extraTitlesIgnored() {
        let candidates = CandidateBatch.build(
            rawItems: ["a 文本"],
            titles: ["甲", "乙", "丙"]
        )
        #expect(candidates.count == 1)
        #expect(candidates[0].title == "甲")
    }

    @Test("透传标识缺失时回退为候选项原文")
    func passthroughFallsBackToRaw() {
        let items = ["https://example.com/1.jpg", "https://example.com/2.jpg", "https://example.com/3.jpg"]
        let candidates = CandidateBatch.build(rawItems: items, passthroughIDs: ["id-1", "id-2"])
        #expect(candidates[0].passthroughID == "id-1")
        #expect(candidates[1].passthroughID == "id-2")
        #expect(candidates[2].passthroughID == "https://example.com/3.jpg")
    }

    @Test("空白透传标识同样回退")
    func blankPassthroughFallsBack() {
        let candidates = CandidateBatch.build(rawItems: ["原文"], passthroughIDs: ["  "])
        #expect(candidates[0].passthroughID == "原文")
    }

    @Test("缓存标识按位置装配，短的那部分留空而不是顶上别的字段")
    func cacheIdentitiesAlignByPosition() {
        let items = ["https://example.com/1.jpg", "https://example.com/2.jpg", "https://example.com/3.jpg"]
        let candidates = CandidateBatch.build(rawItems: items, cacheIdentities: ["c1", "c2"])
        #expect(candidates[0].cacheIdentity == "c1")
        #expect(candidates[1].cacheIdentity == "c2")
        // 缺的那条不回退成地址、也不借用透传标识：长度不齐要整批拒绝（R15），
        // 这里只负责如实留空，让下一步看得见它缺。
        #expect(candidates[2].cacheIdentity == nil)
    }

    @Test("重编序号之后缓存标识不丢")
    func rebasingKeepsCacheIdentity() {
        let candidate = CandidateBatch.build(
            rawItems: ["https://example.com/1.jpg"],
            titles: ["壁纸"],
            passthroughIDs: ["id-1"],
            cacheIdentities: ["c1"]
        ).first!
        let rebased = candidate.rebased(to: 13)
        #expect(rebased.id == 13)
        #expect(rebased.cacheIdentity == "c1")
        #expect(rebased.passthroughID == "id-1")
        #expect(rebased.title == "壁纸")
    }
}

@Suite("位置与朗读标签")
struct PositionTests {

    @Test("12 项、批次起点 5、选中下标 7 → 全会话 8、批次内 3")
    func bothOrdinalsWhenInCurrentBatch() {
        #expect(CandidatePosition.sessionOrdinal(forIndex: 7) == 8)
        #expect(CandidatePosition.batchOrdinal(forIndex: 7, batchStart: 5) == 3)
    }

    @Test("选中下标 2 → 全会话 3、批次内为空")
    func batchOrdinalNilForEarlierBatch() {
        #expect(CandidatePosition.sessionOrdinal(forIndex: 2) == 3)
        #expect(CandidatePosition.batchOrdinal(forIndex: 2, batchStart: 5) == nil)
    }

    @Test("批次起点自身是批次内第 1 项")
    func batchStartIsFirst() {
        #expect(CandidatePosition.batchOrdinal(forIndex: 5, batchStart: 5) == 1)
    }

    @Test("朗读标签随总数变化：第 3 项共 12 项（R15）")
    func accessibilityLabelCarriesPositionAndTotal() {
        let candidate = CandidateBatch.build(rawItems: ["https://example.com/x.jpg"], titles: ["壁纸"]).first!
        let label = candidate.accessibilityLabel(position: 3, total: 12)
        #expect(label.contains("壁纸"))
        #expect(label.contains("3"))
        #expect(label.contains("12"))
    }

    @Test("无名称的文本候选，标签给开头一段而不是整段原文")
    func textLabelUsesSnippet() {
        let raw = String(repeating: "很长的一段文字", count: 40)
        let candidate = CandidateBatch.build(rawItems: [raw]).first!
        let label = candidate.accessibilityLabel(position: 1, total: 1)
        #expect(label.count < raw.count)
        #expect(label.contains("…"))
    }

    @Test("位置指示只报已经数得出来的部分，不预告还有更多")
    func indicatorOmitsMoreHint() {
        #expect(PositionIndicator.text(current: 1, loaded: 12) == "1 / 12")
        #expect(PositionIndicator.text(current: nil, loaded: 0) == "")
    }
}
