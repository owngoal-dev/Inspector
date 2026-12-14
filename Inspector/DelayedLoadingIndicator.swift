import Foundation

final class DelayedLoadingIndicator {
    typealias Schedule = (_ delay: TimeInterval, _ action: @escaping () -> Void) -> () -> Void
    private enum Stage { case idle, waiting, showing, settled }

    var onChange: () -> Void = {}
    var isVisible: Bool { stage == .showing || stage == .settled }
    var holdsContent: Bool { stage == .showing }

    private let gracePeriod, minimumVisibleTime: TimeInterval
    private let schedule: Schedule
    private var stage = Stage.idle
    private var cancelPending: (() -> Void)?

    init(gracePeriod: TimeInterval = 0.75, minimumVisibleTime: TimeInterval = 0.5, schedule: @escaping Schedule = DelayedLoadingIndicator.onMainQueue) {
        self.gracePeriod = gracePeriod
        self.minimumVisibleTime = minimumVisibleTime
        self.schedule = schedule
    }

    deinit { cancelPending?() }

    @discardableResult
    func update(isLoading: Bool) -> Bool {
        if !isLoading {
            cancelPending?()
            cancelPending = nil
            stage = .idle
        } else if stage == .idle {
            stage = .waiting
            cancelPending = schedule(gracePeriod) { [weak self] in
                guard let self, stage == .waiting else { return }
                stage = .showing
                cancelPending = schedule(minimumVisibleTime) { [weak self] in
                    guard let self, stage == .showing else { return }
                    stage = .settled
                    cancelPending = nil
                    onChange()
                }
                onChange()
            }
        }
        return isVisible
    }

    static let onMainQueue: Schedule = { delay, action in
        let work = DispatchWorkItem(block: action)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        return work.cancel
    }
}
