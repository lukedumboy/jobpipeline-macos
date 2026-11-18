import AppKit
import SwiftUI

struct PersistentSplitView<Master: View, Detail: View>: NSViewControllerRepresentable {
    let persistenceKey: String
    let master: Master
    let detail: Detail
    let masterMinimumWidth: CGFloat
    let detailMinimumWidth: CGFloat
    let detailMaximumWidth: CGFloat?
    let defaultMasterFraction: CGFloat
    let defaultDetailWidth: CGFloat?

    init(
        persistenceKey: String,
        masterMinimumWidth: CGFloat,
        detailMinimumWidth: CGFloat,
        detailMaximumWidth: CGFloat? = nil,
        defaultMasterFraction: CGFloat = 0.72,
        defaultDetailWidth: CGFloat? = nil,
        @ViewBuilder master: () -> Master,
        @ViewBuilder detail: () -> Detail
    ) {
        self.persistenceKey = persistenceKey
        self.masterMinimumWidth = masterMinimumWidth
        self.detailMinimumWidth = detailMinimumWidth
        self.detailMaximumWidth = detailMaximumWidth
        self.defaultMasterFraction = defaultMasterFraction
        self.defaultDetailWidth = defaultDetailWidth
        self.master = master()
        self.detail = detail()
    }

    func makeNSViewController(context: Context) -> PersistentSplitViewController {
        PersistentSplitViewController(
            persistenceKey: persistenceKey,
            masterMinimumWidth: masterMinimumWidth,
            detailMinimumWidth: detailMinimumWidth,
            detailMaximumWidth: detailMaximumWidth,
            defaultMasterFraction: defaultMasterFraction,
            defaultDetailWidth: defaultDetailWidth,
            master: AnyView(master),
            detail: AnyView(detail)
        )
    }

    func updateNSViewController(_ controller: PersistentSplitViewController, context: Context) {
        controller.update(master: AnyView(master), detail: AnyView(detail))
    }
}

final class PersistentSplitViewController: NSViewController, NSSplitViewDelegate {
    private let splitView = DividerTrackingSplitView()
    private let masterHostingController: NSHostingController<AnyView>
    private let detailHostingController: NSHostingController<AnyView>
    private let masterMinimumWidth: CGFloat
    private let detailMinimumWidth: CGFloat
    private let detailMaximumWidth: CGFloat?
    private let defaultMasterFraction: CGFloat
    private let defaultDetailWidth: CGFloat?
    private let masterFractionDefaultsKey: String
    private var restoredInitialPosition = false
    private var lastLaidOutAvailableWidth: CGFloat?

    init(
        persistenceKey: String,
        masterMinimumWidth: CGFloat,
        detailMinimumWidth: CGFloat,
        detailMaximumWidth: CGFloat?,
        defaultMasterFraction: CGFloat,
        defaultDetailWidth: CGFloat?,
        master: AnyView,
        detail: AnyView
    ) {
        self.masterMinimumWidth = masterMinimumWidth
        self.detailMinimumWidth = detailMinimumWidth
        self.detailMaximumWidth = detailMaximumWidth
        self.defaultMasterFraction = defaultMasterFraction
        self.defaultDetailWidth = defaultDetailWidth
        self.masterFractionDefaultsKey = "\(persistenceKey).masterFraction"
        masterHostingController = NSHostingController(rootView: master)
        detailHostingController = NSHostingController(rootView: detail)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.delegate = self
        splitView.onDividerDragEnded = { [weak self] in self?.persistMasterFraction() }
        splitView.addArrangedSubview(masterHostingController.view)
        splitView.addArrangedSubview(detailHostingController.view)
        addChild(masterHostingController)
        addChild(detailHostingController)
        view = splitView
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        restoreMasterPositionIfNeeded()
    }

    func update(master: AnyView, detail: AnyView) {
        masterHostingController.rootView = master
        detailHostingController.rootView = detail
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        let range = legalMasterWidthRange(for: availableWidth)
        return min(max(proposedMinimumPosition, range.lowerBound), range.upperBound)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        let range = legalMasterWidthRange(for: availableWidth)
        return max(min(proposedMaximumPosition, range.upperBound), range.lowerBound)
    }

    private func restoreMasterPositionIfNeeded() {
        let availableWidth = self.availableWidth
        guard !restoredInitialPosition || lastLaidOutAvailableWidth != availableWidth else { return }

        let savedFraction = UserDefaults.standard.object(forKey: masterFractionDefaultsKey) as? Double
        let masterWidth = constrainedMasterWidth(for: availableWidth, savedFraction: savedFraction.map { CGFloat($0) })
        restoredInitialPosition = true
        lastLaidOutAvailableWidth = availableWidth
        splitView.setPosition(masterWidth, ofDividerAt: 0)
    }

    private func persistMasterFraction() {
        let availableWidth = self.availableWidth
        guard availableWidth >= masterMinimumWidth + detailMinimumWidth else { return }
        let fraction = max(0, min(1, splitView.arrangedSubviews[0].frame.width / availableWidth))
        UserDefaults.standard.set(Double(fraction), forKey: masterFractionDefaultsKey)
        lastLaidOutAvailableWidth = availableWidth
    }

    private var availableWidth: CGFloat {
        max(0, splitView.bounds.width - splitView.dividerThickness)
    }

    private func constrainedMasterWidth(for availableWidth: CGFloat, savedFraction: CGFloat?) -> CGFloat {
        let proposed: CGFloat
        if let savedFraction, savedFraction.isFinite {
            proposed = availableWidth * max(0, min(1, savedFraction))
        } else if let defaultDetailWidth {
            proposed = availableWidth - defaultDetailWidth
        } else {
            proposed = availableWidth * max(0, min(1, defaultMasterFraction))
        }
        let range = legalMasterWidthRange(for: availableWidth)
        return min(max(proposed, range.lowerBound), range.upperBound)
    }

    private func legalMasterWidthRange(for availableWidth: CGFloat) -> ClosedRange<CGFloat> {
        let width = max(0, availableWidth)
        let requiredWidth = masterMinimumWidth + detailMinimumWidth
        guard width >= requiredWidth else {
            // Below both minima, preserve a deterministic proportion rather than
            // returning contradictory min/max constraints to NSSplitView.
            let master = requiredWidth > 0 ? width * (masterMinimumWidth / requiredWidth) : width / 2
            return master ... master
        }

        let lowerBound: CGFloat
        if let detailMaximumWidth {
            lowerBound = max(masterMinimumWidth, width - max(detailMinimumWidth, detailMaximumWidth))
        } else {
            // Existing callers without a maximum retain their previous behavior.
            lowerBound = masterMinimumWidth
        }
        let upperBound = width - detailMinimumWidth
        return lowerBound ... upperBound
    }
}

private final class DividerTrackingSplitView: NSSplitView {
    var onDividerDragEnded: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let dividerFrame = NSRect(
            x: arrangedSubviews.first?.frame.maxX ?? 0,
            y: bounds.minY,
            width: dividerThickness,
            height: bounds.height
        ).insetBy(dx: -3, dy: -3)
        let startedOnDivider = dividerFrame.contains(point)
        super.mouseDown(with: event)
        if startedOnDivider { onDividerDragEnded?() }
    }
}
