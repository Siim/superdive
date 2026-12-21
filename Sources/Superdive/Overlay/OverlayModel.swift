import Foundation
import Observation
import enum SuperdiveCore.AgentGesture
import struct SuperdiveCore.OnScreenTextStyle
import struct SuperdiveCore.OverlayDrawing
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
        /// False while it fades out (120 ms, or 240 ms after click confirmation).
        var shown: Bool
        /// True when the action on this target finishes (`.stepFinished`), driving a confirmation ripple.
        var confirmed: Bool = false
    }

    struct Annotation: Equatable, Sendable {
        var id: Int
        var rect: CGRect
        var label: String
        var shown: Bool
    }

    struct Drawing: Equatable, Identifiable, Sendable {
        var id: Int
        var drawing: OverlayDrawing
    }

    struct AgentCursor: Equatable, Sendable {
        var id: Int
        var point: CGPoint
        var gesture: AgentGesture
        /// False while it fades out (120 ms).
        var shown: Bool
    }

    struct Subtitle: Equatable, Sendable {
        enum Kind: String, Equatable, Sendable {
            case listening
            case reply
            case status
        }

        var id: Int
        var text: String
        var kind: Kind
        var speaking: Bool
        /// False while it fades out (120 ms).
        var shown: Bool
    }

    /// Computes the visible global CG rectangles of a background target window, excluding overlay panel window IDs.
    typealias VisibleRegionReader = @MainActor (_ target: TargetWindow, _ excludedWindowIDs: Set<UInt32>) -> [CGRect]
    /// Waits one refresh tick (10 Hz / 100 ms by default). Returns false to stop refreshing. Injectable for tests.
    typealias RefreshTick = @MainActor (_ interval: Duration) async -> Bool

    private(set) var target: Target?
    private(set) var annotation: Annotation?
    /// Ordered collection of persistent overlay drawings (shapes, arrows, paths, callouts, numbered teach circles).
    private(set) var drawings: [Drawing] = []
    /// Monotonic revision incremented on drawing list mutations, avoiding per-render `[Int]` allocations in SwiftUI animation keys.
    @ObservationIgnored private(set) var drawingsRevision: Int = 0
    /// The drawing currently hovered by the user's pointer (showing its upper-left `X` dismiss button).
    private(set) var hoveredDrawingID: Int?
    /// Current on-screen text style applied to overlay callout labels and floating subtitles.
    var textStyle = OnScreenTextStyle()
    /// Active floating Skydive-style subtitle banner, if any.
    private(set) var subtitle: Subtitle?
    /// Whether floating subtitles are shown. Disabling immediately clears any active subtitle.
    var subtitlesEnabled: Bool = true {
        didSet {
            if !subtitlesEnabled { clearSubtitle() }
        }
    }
    /// Optional global CG point (e.g. pointer or HUD position) selecting which display shows the subtitle banner.
    /// When nil, the subtitle renders on the primary display (`screens.first`).
    var subtitleScreenAnchor: CGPoint?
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

    var isEmpty: Bool { target == nil && annotation == nil && drawings.isEmpty && agentCursor == nil && subtitle == nil }

    /// Called when a foreground target, annotation or drawing is shown, so the HUD can move out of its way.
    @ObservationIgnored var onTarget: (CGRect) -> Void = { _ in }
    /// Overlay panel window IDs excluded from occlusion (the HUD is never excluded). Set by OverlayController.
    @ObservationIgnored var excludedWindowIDs: @MainActor () -> Set<UInt32> = { [] }
    @ObservationIgnored let refreshInterval: Duration

    @ObservationIgnored private let readVisibleRegion: VisibleRegionReader
    @ObservationIgnored private let waitTick: RefreshTick
    @ObservationIgnored private var nextID = 0
    @ObservationIgnored private var targetTask: Task<Void, Never>?
    @ObservationIgnored private var annotationTask: Task<Void, Never>?
    @ObservationIgnored private var drawingTimeoutTasks: [Int: Task<Void, Never>] = [:]
    /// Rendered sizes of label/text callout cards reported by SwiftUI, for exact upper-left `X` placement.
    @ObservationIgnored private(set) var measuredTextSizes: [Int: CGSize] = [:]
    @ObservationIgnored private var cursorTask: Task<Void, Never>?
    @ObservationIgnored private var subtitleTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshGeneration = 0
    /// How long a `.reply` subtitle remains visible after TTS speech finishes before fading out.
    @ObservationIgnored var postSpeechSubtitleAutoHide: Duration = OverlayModel.defaultPostSpeechAutoHide

    static let fade: Duration = .milliseconds(120)
    static let confirmFade: Duration = .milliseconds(240)
    static let defaultPostSpeechAutoHide: Duration = .milliseconds(2400)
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
            annotationTask?.cancel()
            annotationTask = nil
            if let current = annotation, current.shown, current.rect == rect, current.label == label {
                onTarget(rect)
                break
            }
            nextID += 1
            annotation = Annotation(id: nextID, rect: rect, label: label, shown: true)
            onTarget(rect)
        case .drawing(let drawing):
            _ = addDrawing(drawing)
        case .clearDrawings:
            clearDrawings()
            fadeAnnotation()
        case .stepFinished:
            confirmAndFadeTarget()
            if var cursor = agentCursor, cursor.shown, cursor.gesture == .type {
                cursor.gesture = .move
                agentCursor = cursor
            }
        case .confirmWithdrawn:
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
            // A teach point stays visible while waiting for the user ("Your turn") or once done/idle.
            if state != .done && state != .idle && state != .waiting { fadeAnnotation() }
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
        case .textStyle(let style):
            if textStyle != style { textStyle = style }
        default:
            break
        }
    }

    /// Adds a persistent drawing, scheduling its optional timeout expiration, and returns its unique ID.
    @discardableResult
    func addDrawing(_ drawing: OverlayDrawing) -> Int {
        nextID += 1
        let id = nextID
        drawingsRevision &+= 1
        drawings.append(Drawing(id: id, drawing: drawing))
        if let timeout = drawing.timeout, timeout > .zero {
            drawingTimeoutTasks[id] = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                self?.dismissDrawing(id: id)
            }
        }
        onTarget(drawing.bounds)
        return id
    }

    /// Removes only the drawing with `id` (hover `X` click or per-drawing timeout expiration).
    func dismissDrawing(id: Int) {
        drawingTimeoutTasks.removeValue(forKey: id)?.cancel()
        measuredTextSizes.removeValue(forKey: id)
        if let index = drawings.firstIndex(where: { $0.id == id }) {
            drawingsRevision &+= 1
            drawings.remove(at: index)
        }
        if hoveredDrawingID == id { hoveredDrawingID = nil }
    }

    /// Removes every persistent drawing (`clear_drawings` command or session end).
    func clearDrawings() {
        if !drawingTimeoutTasks.isEmpty {
            for task in drawingTimeoutTasks.values { task.cancel() }
            drawingTimeoutTasks.removeAll()
        }
        if !measuredTextSizes.isEmpty {
            measuredTextSizes.removeAll()
        }
        if !drawings.isEmpty {
            drawingsRevision &+= 1
            drawings.removeAll()
        }
        if hoveredDrawingID != nil { hoveredDrawingID = nil }
    }

    /// Records the measured SwiftUI card size for a drawing's text/label so hover `X` hugs its upper-left corner.
    func setMeasuredTextSize(_ size: CGSize, for drawingID: Int) {
        guard size.width > 0, size.height > 0,
              measuredTextSizes[drawingID] != size,
              drawings.contains(where: { $0.id == drawingID }) else { return }
        measuredTextSizes[drawingID] = size
    }

    /// Updates which drawing is currently hovered (nil when none). Ignores unknown IDs.
    func setHovered(drawingID: Int?) {
        guard drawingID != hoveredDrawingID else { return }
        let valid = drawingID.flatMap { id in drawings.contains(where: { $0.id == id }) ? id : nil }
        if hoveredDrawingID != valid { hoveredDrawingID = valid }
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

    /// Clears transient task highlights (`target`, `annotation`, and background cursor/venue) on HUD dismissal or a new task.
    /// Persistent `drawings` stay until dismissed, cleared by command, timed out, or the session ends.
    func clear() {
        stopRefreshLoop()
        cancelCursorTask()
        if agentCursor != nil { agentCursor = nil }
        if venue != .foreground { venue = .foreground }
        if !visibleRegion.isEmpty { visibleRegion = [] }
        fadeTarget()
        fadeAnnotation()
    }

    /// Shows or updates the floating bottom-center subtitle banner.
    /// Live `.listening` partials update in place without incrementing `id` to avoid transition flicker.
    func showSubtitle(_ text: String, kind: Subtitle.Kind, speaking: Bool = false, autoHide: Duration? = nil) {
        guard subtitlesEnabled else {
            clearSubtitle()
            return
        }
        guard !text.isEmpty else { return }
        let trimmed: String
        if text.first?.isWhitespace == true || text.first?.isNewline == true
            || text.last?.isWhitespace == true || text.last?.isNewline == true {
            trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            trimmed = text
        }
        guard !trimmed.isEmpty else { return }

        cancelSubtitleTask()

        let activeID: Int
        if kind == .listening, var current = subtitle, current.kind == .listening {
            current.text = trimmed
            current.speaking = speaking
            current.shown = true
            if subtitle != current {
                subtitle = current
            }
            activeID = current.id
        } else {
            nextID += 1
            activeID = nextID
            subtitle = Subtitle(id: activeID, text: trimmed, kind: kind, speaking: speaking, shown: true)
        }

        if let autoHide {
            scheduleSubtitleAutoHide(id: activeID, after: autoHide)
        }
    }

    /// Updates the speaking indicator on an active `.reply` subtitle.
    /// Keeps the subtitle visible while speaking and schedules auto-hide once speech finishes.
    func setSubtitleSpeaking(_ speaking: Bool) {
        guard var current = subtitle, current.kind == .reply else { return }
        current.speaking = speaking
        if speaking {
            current.shown = true
            if subtitle != current { subtitle = current }
            cancelSubtitleTask()
        } else {
            if subtitle != current { subtitle = current }
            if current.shown {
                scheduleSubtitleAutoHide(id: current.id, after: postSpeechSubtitleAutoHide)
            }
        }
    }

    /// Cancels any pending subtitle auto-hide task and clears the active subtitle.
    func clearSubtitle() {
        cancelSubtitleTask()
        if subtitle != nil { subtitle = nil }
    }

    /// Clears everything including all persistent drawings and any active subtitle (when the session ends).
    func clearAll() {
        clear()
        clearDrawings()
        clearSubtitle()
    }

    private var shouldRefreshVisibleRegion: Bool {
        venue.target != nil && ((agentCursor?.shown == true) || (target?.shown == true))
    }

    private func setVenue(_ next: Venue) {
        if venue != next { venue = next }
        switch next {
        case .background:
            refreshVisibleRegion()
            syncRefreshLoop()
        case .foreground:
            stopRefreshLoop()
            cancelCursorTask()
            if agentCursor != nil { agentCursor = nil }
            if !visibleRegion.isEmpty { visibleRegion = [] }
        }
    }

    private func showAgentCursor(at point: CGPoint, gesture: AgentGesture) {
        guard venue.target != nil else { return }
        cancelCursorTask()
        refreshVisibleRegion()
        if let current = agentCursor, current.shown, current.point == point,
           current.gesture == gesture, gesture != .press {
            syncRefreshLoop()
            return
        }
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
            guard !Task.isCancelled, let self, self.agentCursor?.id == id else { return }
            self.agentCursor = nil
            self.cursorTask = nil
            self.syncRefreshLoop()
        }
    }

    private func cancelCursorTask() {
        cursorTask?.cancel()
        cursorTask = nil
    }

    private func scheduleSubtitleAutoHide(id: Int, after delay: Duration) {
        cancelSubtitleTask()
        subtitleTask = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self, var current = self.subtitle, current.id == id else { return }
            if current.shown {
                current.shown = false
                self.subtitle = current
            }
            try? await Task.sleep(for: Self.fade)
            guard !Task.isCancelled, self.subtitle?.id == id else { return }
            self.subtitle = nil
            self.subtitleTask = nil
        }
    }

    private func cancelSubtitleTask() {
        subtitleTask?.cancel()
        subtitleTask = nil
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
        guard refreshTask != nil else { return }
        refreshGeneration += 1
        refreshTask?.cancel()
        refreshTask = nil
    }

    private func showTarget(_ rect: CGRect, label: String?) {
        cancelTargetTask()
        if let current = target, current.shown, current.rect == rect, current.label == label {
            // In background mode, the HUD counts as an occluder and stays put rather than jumping aside.
            if venue.target == nil { onTarget(rect) }
            return
        }
        nextID += 1
        target = Target(id: nextID, rect: rect, label: label, shown: true)
        // In background mode, the HUD counts as an occluder and stays put rather than jumping aside.
        if venue.target == nil { onTarget(rect) }
    }

    private func confirmAndFadeTarget() {
        guard var current = target, current.shown else { return }
        current.confirmed = true
        current.shown = false
        target = current
        syncRefreshLoop()
        let id = current.id
        cancelTargetTask()
        targetTask = Task { [weak self] in
            try? await Task.sleep(for: Self.confirmFade)
            guard !Task.isCancelled, let self, self.target?.id == id else { return }
            self.target = nil
            self.targetTask = nil
            self.syncRefreshLoop()
        }
    }

    private func fadeTarget() {
        guard var current = target, current.shown else { return }
        current.shown = false
        target = current
        syncRefreshLoop()
        let id = current.id
        cancelTargetTask()
        targetTask = Task { [weak self] in
            try? await Task.sleep(for: Self.fade + .milliseconds(40))
            guard !Task.isCancelled, let self, self.target?.id == id else { return }
            self.target = nil
            self.targetTask = nil
            self.syncRefreshLoop()
        }
    }

    private func cancelTargetTask() {
        targetTask?.cancel()
        targetTask = nil
    }

    private func fadeAnnotation() {
        guard var current = annotation, current.shown else { return }
        current.shown = false
        annotation = current
        let id = current.id
        annotationTask?.cancel()
        annotationTask = Task { [weak self] in
            try? await Task.sleep(for: Self.fade + .milliseconds(80))
            guard !Task.isCancelled, let self, self.annotation?.id == id else { return }
            self.annotation = nil
            self.annotationTask = nil
        }
    }
}
