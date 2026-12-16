import Foundation
import Observation
import enum SuperdiveCore.AgentGesture
import enum SuperdiveCore.Outcome
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.PilotState
import struct SuperdiveCore.TargetWindow
import enum SuperdiveCore.Venue
import enum SuperdiveMac.VisibleArea

/// What the overlay draws, in global CG points. Driven by Pilot events.
@MainActor
@Observable
final class OverlayModel {
    struct Target: Equatable, Sendable {
        var id: Int
        var rect: CGRect
        var label: String?
        /// False while it fades out (120 ms).
        var shown: Bool
    }

    struct Annotation: Equatable, Sendable {
        var id: Int
        var rect: CGRect
        var label: String
        var shown: Bool
    }

    struct AgentCursor: Equatable, Sendable {
        var id: Int
        var point: CGPoint
        var gesture: AgentGesture
        /// False while it fades out (120 ms).
        var shown: Bool
    }

    /// Computes the visible global CG rectangles of a background target window, excluding overlay panel window IDs.
    typealias VisibleRegionReader = @MainActor (_ target: TargetWindow, _ excludedWindowIDs: Set<UInt32>) -> [CGRect]
    /// Waits one refresh tick (10 Hz / 100 ms by default). Returns false to stop refreshing. Injectable for tests.
    typealias RefreshTick = @MainActor (_ interval: Duration) async -> Bool

    private(set) var target: Target?
    private(set) var annotation: Annotation?
    private(set) var venue: Venue = .foreground
    private(set) var agentCursor: AgentCursor?
    /// Visible global CG rectangles of the background target window. Empty when foreground or fully covered.
    private(set) var visibleRegion: [CGRect] = []

    /// Non-nil in background mode: the overlay clips the agent cursor and target outline strictly to these global rects.
    /// Nil in foreground mode (no clipping).
    var clipRegion: [CGRect]? {
        venue.target == nil ? nil : visibleRegion
    }

    /// True when the background agent cursor is active and at least part of its target window is visible.
    var showsAgentCursor: Bool {
        guard agentCursor != nil else { return false }
        return clipRegion.map { !$0.isEmpty } ?? true
    }

    var isEmpty: Bool { target == nil && annotation == nil && agentCursor == nil }

    /// Called when a foreground target or annotation is shown, so the HUD can move out of its way.
    @ObservationIgnored var onTarget: (CGRect) -> Void = { _ in }
    /// Overlay panel window IDs excluded from occlusion (the HUD is never excluded). Set by OverlayController.
    @ObservationIgnored var excludedWindowIDs: @MainActor () -> Set<UInt32> = { [] }
    @ObservationIgnored let refreshInterval: Duration

    @ObservationIgnored private let readVisibleRegion: VisibleRegionReader
    @ObservationIgnored private let waitTick: RefreshTick
    @ObservationIgnored private var nextID = 0
    @ObservationIgnored private var targetTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var annotationTask: Task<Void, Never>?
    @ObservationIgnored private var cursorTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshGeneration = 0

    static let fade: Duration = .milliseconds(120)
    /// 10 Hz refresh while a background overlay element is shown, so dragging a covering window updates within 100 ms.
    static let defaultRefreshInterval: Duration = .milliseconds(100)

    init(
        refreshInterval: Duration = OverlayModel.defaultRefreshInterval,
        readVisibleRegion: @escaping VisibleRegionReader = { target, excluded in
            VisibleArea.region(of: target.windowID, excluded: excluded)
        },
        waitTick: @escaping RefreshTick = { interval in
            do {
                try await Task.sleep(for: interval)
                return !Task.isCancelled
            } catch {
                return false
            }
        }
    ) {
        self.refreshInterval = refreshInterval
        self.readVisibleRegion = readVisibleRegion
        self.waitTick = waitTick
    }

    func apply(_ event: PilotEvent) {
        switch event {
        case .venue(let next):
            setVenue(next)
        case .agentCursor(let point, let gesture):
            showAgentCursor(at: point, gesture: gesture)
        case .target(let rect, let label):
            if venue.target != nil { refreshVisibleRegion() }
            showTarget(rect, label: label)
            syncRefreshLoop()
        case .annotation(let rect, let label):
            nextID += 1
            annotationTask?.cancel()
            annotation = Annotation(id: nextID, rect: rect, label: label, shown: true)
            onTarget(rect)
        case .stepFinished:
            fadeTarget()
            if var cursor = agentCursor, cursor.shown, cursor.gesture == .type {
                cursor.gesture = .move
                agentCursor = cursor
            }
        case .step:
            fadeTarget()
            fadeAnnotation()
        case .state(let state):
            fadeTarget()
            // A point that ends the task stays until the HUD is dismissed or the next task starts.
            if state != .done && state != .idle { fadeAnnotation() }
            switch state {
            case .routing, .paused, .done, .failed, .stopped, .idle:
                fadeAgentCursor()
            case .planning, .acting, .waiting, .confirming:
                break
            }
        case .outcome(let outcome):
            fadeTarget()
            fadeAgentCursor()
            switch outcome {
            case .failed, .stopped:
                fadeAnnotation()
            case .done:
                break
            }
        default:
            break
        }
    }

    /// Recomputes `visibleRegion` for the current background target window now.
    func refreshVisibleRegion() {
        guard let target = venue.target else {
            if !visibleRegion.isEmpty { visibleRegion = [] }
            return
        }
        let updated = readVisibleRegion(target, excludedWindowIDs())
        if updated != visibleRegion {
            visibleRegion = updated
        }
    }

    /// Clears everything at once (dismissal, a new task).
    func clear() {
        stopRefreshLoop()
        cancelCursorTask()
        agentCursor = nil
        venue = .foreground
        visibleRegion = []
        fadeTarget()
        fadeAnnotation()
    }

    private var shouldRefreshVisibleRegion: Bool {
        venue.target != nil && ((agentCursor?.shown == true) || (target?.shown == true))
    }

    private func setVenue(_ next: Venue) {
        venue = next
        switch next {
        case .background:
            refreshVisibleRegion()
            syncRefreshLoop()
        case .foreground:
            stopRefreshLoop()
            cancelCursorTask()
            agentCursor = nil
            visibleRegion = []
        }
    }

    private func showAgentCursor(at point: CGPoint, gesture: AgentGesture) {
        guard venue.target != nil else { return }
        cancelCursorTask()
        refreshVisibleRegion()
        nextID += 1
        agentCursor = AgentCursor(id: nextID, point: point, gesture: gesture, shown: true)
        syncRefreshLoop()
    }

    private func fadeAgentCursor() {
        guard var current = agentCursor, current.shown else {
            syncRefreshLoop()
            return
        }
        current.shown = false
        agentCursor = current
        syncRefreshLoop()
        let id = current.id
        cancelCursorTask()
        cursorTask = Task { [weak self] in
            try? await Task.sleep(for: Self.fade + .milliseconds(40))
            guard !Task.isCancelled, self?.agentCursor?.id == id else { return }
            self?.agentCursor = nil
            self?.syncRefreshLoop()
        }
    }

    private func cancelCursorTask() {
        cursorTask?.cancel()
        cursorTask = nil
    }

    private func syncRefreshLoop() {
        if shouldRefreshVisibleRegion {
            guard refreshTask == nil else { return }
            refreshGeneration += 1
            let generation = refreshGeneration
            refreshTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    let keepGoing = await self.waitTick(self.refreshInterval)
                    guard keepGoing, !Task.isCancelled else { break }
                    guard self.shouldRefreshVisibleRegion else { break }
                    self.refreshVisibleRegion()
                }
                if self?.refreshGeneration == generation {
                    self?.refreshTask = nil
                }
            }
        } else {
            stopRefreshLoop()
        }
    }

    private func stopRefreshLoop() {
        refreshGeneration += 1
        refreshTask?.cancel()
        refreshTask = nil
    }

    private func showTarget(_ rect: CGRect, label: String?) {
        cancelTargetTasks()
        nextID += 1
        target = Target(id: nextID, rect: rect, label: label, shown: true)
        // In background mode, the HUD counts as an occluder and stays put rather than jumping aside.
        if venue.target == nil { onTarget(rect) }
    }

    private func fadeTarget() {
        guard var current = target, current.shown else { return }
        current.shown = false
        target = current
        syncRefreshLoop()
        let id = current.id
        targetTasks.append(Task { [weak self] in
            try? await Task.sleep(for: Self.fade + .milliseconds(40))
            guard !Task.isCancelled, self?.target?.id == id else { return }
            self?.target = nil
            self?.syncRefreshLoop()
        })
    }

    private func cancelTargetTasks() {
        for task in targetTasks { task.cancel() }
        targetTasks.removeAll()
    }

    private func fadeAnnotation() {
        guard var current = annotation, current.shown else { return }
        current.shown = false
        annotation = current
        let id = current.id
        annotationTask = Task { [weak self] in
            try? await Task.sleep(for: Self.fade + .milliseconds(80))
            guard !Task.isCancelled, self?.annotation?.id == id else { return }
            self?.annotation = nil
        }
    }
}
