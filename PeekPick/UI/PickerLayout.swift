import Foundation
import PeekPickCore

/// 卡片流该呈现成什么样，全部从会话快照算出来，纯值、可断言。
///
/// 单独抽出来是为了那条最容易破的规则：位置指示永远取「最近一张候选」的序号，
/// 滚到尾部状态卡时数字停住不动（既不跳成 13，也不清空）。这条规则留在 `body` 里，
/// 就只能上真机用眼睛验——而它恰恰是最常在改写中坏掉的一处。
struct PickerLayout: Equatable {

    /// 一页。尾部状态卡不是候选项，所以它没有序号（KTD12）。
    enum Page: Hashable {
        case candidate(Int)
        case tail
    }

    enum TailKind: Equatable {
        /// 调用方声明还有更多：可点的按钮。
        case more
        /// 否则是静态提示。
        case exhausted
    }

    let pages: [Page]
    let initialPage: Page
    let tailKind: TailKind
    let positionText: String
    let positionAccessibilityLabel: String
    let title: String?

    init(presented: SessionStore.Presented) {
        let count = presented.candidates.count
        var pages = (0..<count).map { Page.candidate($0) }
        // 列表末尾**始终**有一张状态卡（R10a）。
        pages.append(.tail)
        self.pages = pages
        self.tailKind = presented.hasMore ? .more : .exhausted
        self.title = presented.title
        self.positionText = PositionIndicator.text(
            current: presented.currentOrdinal,
            loaded: presented.loadedCount,
            hasMore: presented.hasMore
        )
        self.positionAccessibilityLabel = Self.accessibilityLabel(for: presented)

        if count == 0 {
            // 空批次不会呈现选择器，这里只是别让初始页落在不存在的下标上。
            self.initialPage = .tail
        } else if presented.isOnTailCard {
            self.initialPage = .tail
        } else {
            let index = min(max(presented.focusedIndex, 0), count - 1)
            self.initialPage = .candidate(index)
        }
    }

    private static func accessibilityLabel(for presented: SessionStore.Presented) -> String {
        guard let current = presented.currentOrdinal, presented.loadedCount > 0 else { return "" }
        if presented.hasMore {
            return "第 \(current) 项，已加载 \(presented.loadedCount) 项，还有更多"
        }
        return "第 \(current) 项，共 \(presented.loadedCount) 项"
    }
}
