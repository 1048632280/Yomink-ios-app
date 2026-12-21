import UIKit

extension UITableView {
    // 先由数据源按记录 ID 删除并返回所在行，再同步删行、结束系统侧滑。
    func swipeDeleteConfiguration(removeRow: @escaping @MainActor () -> IndexPath?) -> UISwipeActionsConfiguration {
        let action = UIContextualAction(style: .destructive, title: NSLocalizedString("library.delete", comment: "")) { [weak self] _, _, completion in
            guard let self, let path = removeRow() else { completion(false); return }
            self.deleteRows(at: [path], with: UIAccessibility.isReduceMotionEnabled ? .none : .left)
            completion(true)
        }
        action.backgroundColor = .systemRed
        let configuration = UISwipeActionsConfiguration(actions: [action])
        configuration.performsFirstActionWithFullSwipe = true
        return configuration
    }
}
