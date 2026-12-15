import MergeTetherRemote
import SwiftUI
import UniformTypeIdentifiers

struct BoardCardDrag {
    static let type = UTType(exportedAs: "com.vaporpw.mergetether.board-card", conformingTo: .data)

    let entry: MRBoardManualOrder.Entry
    let accountRevision: UInt64

    struct Neighbors {
        var up: MRAutomationScope.Target?
        var down: MRAutomationScope.Target?
    }

    /// Only expose moves between cards the user can actually see in the same section.
    static func neighbors(in entries: [MRBoardManualOrder.Entry]) -> [MRAutomationScope.Target: Neighbors] {
        var last: [MRBoardManualOrder.Entry.MoveGroup: MRAutomationScope.Target] = [:]
        var result: [MRAutomationScope.Target: Neighbors] = [:]
        for entry in entries {
            if let previous = last.updateValue(entry.target, forKey: entry.moveGroup) {
                result[previous, default: .init()].down = entry.target
                result[entry.target, default: .init()].up = previous
            }
        }
        return result
    }

    func destination(beside anchor: MRAutomationScope.Target, insertion: BoardOrderInsertion,
                     in entries: [MRBoardManualOrder.Entry]) -> MRAutomationScope.Target? {
        guard entries.first(where: { $0.target == entry.target })?.moveGroup == entry.moveGroup else { return nil }
        let group = entries.filter { $0.moveGroup == entry.moveGroup }.map(\.target)
        return insertion.destination(moving: entry.target, beside: anchor, in: group)
    }
}

struct BoardCardMoveButtons: View {
    let drag: BoardCardDrag
    let neighbors: BoardCardDrag.Neighbors
    let monitor: TodoMonitorService

    var body: some View {
        if let up = neighbors.up {
            Button { move(up, insertion: .before) } label: {
                Label(.BoardActivity.moveCardUp, systemImage: "arrow.up")
            }
        }
        if let down = neighbors.down {
            Button { move(down, insertion: .after) } label: {
                Label(.BoardActivity.moveCardDown, systemImage: "arrow.down")
            }
        }
    }

    private func move(_ anchor: MRAutomationScope.Target, insertion: BoardOrderInsertion) {
        guard let destination = drag.destination(beside: anchor, insertion: insertion,
            in: monitor.connectedBoard.manualOrderEntries), destination == anchor else { return }
        _ = monitor.moveBoardCard(drag.entry.target, to: destination, accountRevision: drag.accountRevision)
    }
}
