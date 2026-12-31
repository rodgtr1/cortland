import Cocoa
import CortlandCore

/// The sidebar's Queue panel: the focused pane's repository, and a line at the
/// bottom when others need you.
@MainActor
final class QueueSidebarViewController: NSViewController {
    let here: QueuePanelViewController
    private let overview: QueueOverviewModel
    /// The line was clicked.
    var onOpenPage: (() -> Void)?

    private let line = QueueActionButton("") {}
    private let bottom = NSStackView()
    private var themeObserver: ThemeObserver?
    /// The last root known, and the folder it's for: kept while it can't be read.
    private var known = (folder: "", root: "")

    init(model: QueuePanelModel, overview: QueueOverviewModel) {
        here = QueuePanelViewController(model: model)
        self.overview = overview
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        line.onClick = { [weak self] in self?.onOpenPage?() }
        line.isBordered = false
        line.alignment = .left
        line.identifier = NSUserInterfaceItemIdentifier("queueOthers")
        line.toolTip = "Open Queue in tab"
        bottom.orientation = .vertical
        bottom.alignment = .leading
        bottom.spacing = 8
        bottom.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
        let rule = QueueDivider()
        bottom.setViews([rule, line], in: .top)

        // One under the other: the panel has what the line leaves.
        let stack = NSStackView(views: [here.view, bottom])
        stack.orientation = .vertical
        stack.distribution = .fill
        stack.spacing = 0
        here.view.setContentHuggingPriority(.defaultLow, for: .vertical)
        for v in [here.view, bottom] { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([
            rule.widthAnchor.constraint(equalTo: bottom.widthAnchor),
            line.leadingAnchor.constraint(equalTo: bottom.leadingAnchor, constant: 12),
        ])
        view = stack
        themeObserver = ThemeObserver { [weak self] in self?.sayOthers() }
        sayOthers()
    }

    /// How many need you in the others; 0 until it's known which one this is.
    private var elsewhere: Int {
        let model = here.model
        if !model.root.isEmpty, !model.isSwitching { known = (model.directory, model.root) }
        guard overview.loaded, model.loaded else { return 0 }
        let folder = Verify.cleanPath(model.directory)
        let root = !model.root.isEmpty ? model.root : known.folder == model.directory ? known.root : ""
        let mine = overview.repos.first {
            let its = Verify.cleanPath($0.root)
            return root.isEmpty ? folder == its || folder.hasPrefix(its + "/") : its == Verify.cleanPath(root)
        }
        return max(0, overview.needsYou - (mine?.needsYou ?? 0))
    }

    /// This repository or the others changed.
    func sayOthers() {
        guard isViewLoaded else { return }
        let count = elsewhere
        bottom.isHidden = count == 0
        line.title = count == 1 ? "1 needs you in another repo" : "\(count) need you in other repos"
        line.attributedTitle = NSAttributedString(string: line.title, attributes: [
            .font: SidebarText.font(12, weight: .medium), .foregroundColor: AppTheme.accent,
        ])
    }
}
