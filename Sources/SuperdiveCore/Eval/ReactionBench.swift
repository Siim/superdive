import CoreGraphics
import Foundation

/// A freshly presented visual target for one reaction-latency benchmark sample.
public struct ReactionTargetPresentation: Sendable, Equatable {
    /// Timestamp when the target became visible on screen.
    public var appearedAt: ContinuousClock.Instant
    /// Literal visual description asked of Jev (e.g. `"the teal TARGET square"`).
    public var description: String
    /// On-screen bounds of the target in global CoreGraphics points (y down), used as a safety fence so synthetic
    /// clicks never land outside the target pad.
    public var bounds: CGRect

    public init(appearedAt: ContinuousClock.Instant, description: String, bounds: CGRect) {
        self.appearedAt = appearedAt
        self.description = description
        self.bounds = bounds
    }
}

/// Manages showing, click-verifying, and dismissing the local reaction target (e.g. `ClickPad` on macOS or a fake in tests).
public protocol ReactionTarget: Sendable {
    func presentTarget(sampleIndex: Int) async throws -> ReactionTargetPresentation
    /// Returns whether the click at `point` landed cleanly on the target.
    func didLandClick(at point: CGPoint, bounds: CGRect) async -> Bool
    func dismissTarget() async
}

/// One end-to-end sample of: new target appearance -> settled frame -> observe -> Jev box -> AX snap -> landed click.
public struct ReactionSample: Sendable, Equatable, Codable {
    public var index: Int
    public var settleMs: Double
    public var observeMs: Double
    public var jevMs: Double
    public var networkMs: Double?
    public var axSnapMs: Double
    public var clickMs: Double
    public var totalMs: Double
    public var targetFound: Bool
    public var hitTarget: Bool
    public var snappedToAX: Bool
    public var error: String?

    public init(
        index: Int,
        settleMs: Double,
        observeMs: Double,
        jevMs: Double,
        networkMs: Double? = nil,
        axSnapMs: Double,
        clickMs: Double,
        totalMs: Double,
        targetFound: Bool,
        hitTarget: Bool,
        snappedToAX: Bool = false,
        error: String? = nil
    ) {
        self.index = index
        self.settleMs = settleMs
        self.observeMs = observeMs
        self.jevMs = jevMs
        self.networkMs = networkMs
        self.axSnapMs = axSnapMs
        self.clickMs = clickMs
        self.totalMs = totalMs
        self.targetFound = targetFound
        self.hitTarget = hitTarget
        self.snappedToAX = snappedToAX
        self.error = error
    }
}

/// Aggregated statistics for the live reaction-time benchmark, recording Jev and network p50 separately.
public struct ReactionReport: Sendable, Equatable, Codable {
    public static let defaultTargetP50Ms: Double = 450.0
    /// The middle time says little when it is that of the lucky clicks: 9 of 10 must land.
    public static let requiredHitRate: Double = 0.9

    public var targetP50Ms: Double
    /// How many clicks were to be made. A run that was stopped has fewer `samples`, and doesn't meet the goal.
    public var askedSamples: Int
    public var samples: [ReactionSample]
    public var networkProbeMs: [Double]
    public var totalP50Ms: Double
    public var totalP95Ms: Double
    public var settleP50Ms: Double
    public var settleP95Ms: Double
    public var observeP50Ms: Double
    public var observeP95Ms: Double
    public var jevP50Ms: Double
    public var jevP95Ms: Double
    public var networkP50Ms: Double
    public var networkP95Ms: Double
    public var axSnapP50Ms: Double
    public var axSnapP95Ms: Double
    public var clickP50Ms: Double
    public var clickP95Ms: Double
    public var hitRate: Double
    public var meetsTarget: Bool

    public init(
        targetP50Ms: Double = defaultTargetP50Ms,
        askedSamples: Int? = nil,
        samples: [ReactionSample],
        networkProbeMs: [Double],
        totalP50Ms: Double,
        totalP95Ms: Double,
        settleP50Ms: Double,
        settleP95Ms: Double,
        observeP50Ms: Double,
        observeP95Ms: Double,
        jevP50Ms: Double,
        jevP95Ms: Double,
        networkP50Ms: Double,
        networkP95Ms: Double,
        axSnapP50Ms: Double,
        axSnapP95Ms: Double,
        clickP50Ms: Double,
        clickP95Ms: Double,
        hitRate: Double,
        meetsTarget: Bool
    ) {
        self.targetP50Ms = targetP50Ms
        self.askedSamples = askedSamples ?? samples.count
        self.samples = samples
        self.networkProbeMs = networkProbeMs
        self.totalP50Ms = totalP50Ms
        self.totalP95Ms = totalP95Ms
        self.settleP50Ms = settleP50Ms
        self.settleP95Ms = settleP95Ms
        self.observeP50Ms = observeP50Ms
        self.observeP95Ms = observeP95Ms
        self.jevP50Ms = jevP50Ms
        self.jevP95Ms = jevP95Ms
        self.networkP50Ms = networkP50Ms
        self.networkP95Ms = networkP95Ms
        self.axSnapP50Ms = axSnapP50Ms
        self.axSnapP95Ms = axSnapP95Ms
        self.clickP50Ms = clickP50Ms
        self.clickP95Ms = clickP95Ms
        self.hitRate = hitRate
        self.meetsTarget = meetsTarget
    }

    /// Computes stage-by-stage p50/p95, separate Jev & network p50/p95, hit rate, and whether p50 < `targetP50Ms` with
    /// enough of the clicks landed (`requiredHitRate`).
    public static func summarize(
        samples: [ReactionSample],
        networkProbes: [Double] = [],
        targetP50Ms: Double = defaultTargetP50Ms,
        asked: Int? = nil
    ) -> ReactionReport {
        let landed = samples.filter(\.hitTarget)
        let timed = landed.isEmpty ? samples.filter(\.targetFound) : landed
        let allNetwork = networkProbes.isEmpty ? samples.compactMap(\.networkMs) : networkProbes

        let totalP50 = EvalStats.percentile(timed.map(\.totalMs), 0.50)
        let totalP95 = EvalStats.percentile(timed.map(\.totalMs), 0.95)
        let settleP50 = EvalStats.percentile(timed.map(\.settleMs), 0.50)
        let settleP95 = EvalStats.percentile(timed.map(\.settleMs), 0.95)
        let observeP50 = EvalStats.percentile(timed.map(\.observeMs), 0.50)
        let observeP95 = EvalStats.percentile(timed.map(\.observeMs), 0.95)
        let jevP50 = EvalStats.percentile(samples.filter(\.targetFound).map(\.jevMs), 0.50)
        let jevP95 = EvalStats.percentile(samples.filter(\.targetFound).map(\.jevMs), 0.95)
        let netP50 = EvalStats.percentile(allNetwork, 0.50)
        let netP95 = EvalStats.percentile(allNetwork, 0.95)
        let axP50 = EvalStats.percentile(timed.map(\.axSnapMs), 0.50)
        let axP95 = EvalStats.percentile(timed.map(\.axSnapMs), 0.95)
        let clickP50 = EvalStats.percentile(landed.map(\.clickMs), 0.50)
        let clickP95 = EvalStats.percentile(landed.map(\.clickMs), 0.95)

        let hitRate = samples.isEmpty ? 0 : Double(landed.count) / Double(samples.count)
        let meetsTarget = !landed.isEmpty && samples.count >= asked ?? samples.count && hitRate >= requiredHitRate
            && totalP50 < targetP50Ms

        return ReactionReport(
            targetP50Ms: targetP50Ms,
            askedSamples: asked,
            samples: samples,
            networkProbeMs: allNetwork,
            totalP50Ms: totalP50,
            totalP95Ms: totalP95,
            settleP50Ms: settleP50,
            settleP95Ms: settleP95,
            observeP50Ms: observeP50,
            observeP95Ms: observeP95,
            jevP50Ms: jevP50,
            jevP95Ms: jevP95,
            networkP50Ms: netP50,
            networkP95Ms: netP95,
            axSnapP50Ms: axP50,
            axSnapP95Ms: axP95,
            clickP50Ms: clickP50,
            clickP95Ms: clickP95,
            hitRate: hitRate,
            meetsTarget: meetsTarget
        )
    }
}

/// Reaction latency benchmark: new target appearance -> settled frame -> Jev box -> AX snap -> landed click.
public enum ReactionBench {
    public struct Config: Sendable, Equatable {
        public var samples: Int
        public var targetP50Ms: Double
        public var settleTimeout: Duration
        public var visibleThreshold: Double
        public var interSampleDelay: Duration

        public init(
            samples: Int = 10,
            targetP50Ms: Double = ReactionReport.defaultTargetP50Ms,
            settleTimeout: Duration = .milliseconds(400),
            visibleThreshold: Double = 0.6,
            interSampleDelay: Duration = .milliseconds(80)
        ) {
            self.samples = max(1, samples)
            self.targetP50Ms = targetP50Ms
            self.settleTimeout = settleTimeout
            self.visibleThreshold = visibleThreshold
            self.interSampleDelay = interSampleDelay
        }
    }

    public static func run(
        config: Config = Config(),
        eyes: any Eyes,
        reflexes: any Reflexes,
        accessibility: any Accessibility,
        hands: any Hands,
        target: any ReactionTarget,
        networkProbe: (@Sendable () async -> Double?)? = nil
    ) async -> ReactionReport {
        var samples: [ReactionSample] = []
        var networkProbes: [Double] = []
        samples.reserveCapacity(config.samples)

        for index in 0..<config.samples {
            if Task.isCancelled { break }
            let networkMs = await networkProbe?()
            if let networkMs, networkMs.isFinite, networkMs >= 0 {
                networkProbes.append(networkMs)
            }

            let sample = await runSample(
                index: index,
                networkMs: networkMs,
                config: config,
                eyes: eyes,
                reflexes: reflexes,
                accessibility: accessibility,
                hands: hands,
                target: target
            )
            samples.append(sample)
            await target.dismissTarget()

            if index + 1 < config.samples, config.interSampleDelay > .zero {
                try? await Task.sleep(for: config.interSampleDelay)
            }
        }

        return ReactionReport.summarize(
            samples: samples,
            networkProbes: networkProbes,
            targetP50Ms: config.targetP50Ms,
            asked: config.samples
        )
    }

    private static func runSample(
        index: Int,
        networkMs: Double?,
        config: Config,
        eyes: any Eyes,
        reflexes: any Reflexes,
        accessibility: any Accessibility,
        hands: any Hands,
        target: any ReactionTarget
    ) async -> ReactionSample {
        let presented: ReactionTargetPresentation
        do {
            presented = try await target.presentTarget(sampleIndex: index)
        } catch {
            return ReactionSample(
                index: index, settleMs: 0, observeMs: 0, jevMs: 0, networkMs: networkMs,
                axSnapMs: 0, clickMs: 0, totalMs: 0, targetFound: false, hitTarget: false,
                error: "target failed to appear: \(error)"
            )
        }

        let t0 = presented.appearedAt
        do {
            try await eyes.settle(after: t0, timeout: config.settleTimeout)
            let tSettled = ContinuousClock.now
            let observation = try await eyes.observe(after: t0, detail: .look)
            let tObserved = ContinuousClock.now

            let verdict = try await reflexes.verdict(
                ReflexAsk(target: presented.description, screen: true, count: false),
                in: observation
            )
            let tJev = ContinuousClock.now

            let settleMs = t0.duration(to: tSettled).milliseconds
            let observeMs = tSettled.duration(to: tObserved).milliseconds
            let jevMs = tObserved.duration(to: tJev).milliseconds

            guard let box = verdict.target, (verdict.targetVisible ?? 0) >= config.visibleThreshold else {
                return ReactionSample(
                    index: index,
                    settleMs: settleMs,
                    observeMs: observeMs,
                    jevMs: jevMs,
                    networkMs: networkMs,
                    axSnapMs: 0,
                    clickMs: 0,
                    totalMs: t0.duration(to: tJev).milliseconds,
                    targetFound: false,
                    hitTarget: false,
                    error: "target not visible (p=\(EvalStats.format(verdict.targetVisible ?? 0, decimals: 2)))"
                )
            }

            let rect = Grounding.rect(of: box, in: observation.frame)
            var point = rect.center
            var snappedToAX = false
            if let element = await accessibility.actionableElement(at: point),
               Grounding.accepts(element, for: rect, display: observation.frame.displayFrame) {
                point = element.frame.center
                snappedToAX = true
            }
            let tSnapped = ContinuousClock.now
            let axSnapMs = tJev.duration(to: tSnapped).milliseconds

            // Safety fence: never click outside the target pad bounds.
            let fence = presented.bounds.insetBy(dx: -4, dy: -4)
            guard fence.contains(point) else {
                return ReactionSample(
                    index: index,
                    settleMs: settleMs,
                    observeMs: observeMs,
                    jevMs: jevMs,
                    networkMs: networkMs,
                    axSnapMs: axSnapMs,
                    clickMs: 0,
                    totalMs: t0.duration(to: tSnapped).milliseconds,
                    targetFound: true,
                    hitTarget: false,
                    snappedToAX: snappedToAX,
                    error: "grounded point (\(EvalStats.format(point.x, decimals: 0)), \(EvalStats.format(point.y, decimals: 0))) outside target bounds"
                )
            }

            try await hands.perform(.click(at: point, button: .left, count: 1))
            let tClicked = ContinuousClock.now
            let clickMs = tSnapped.duration(to: tClicked).milliseconds
            let totalMs = t0.duration(to: tClicked).milliseconds
            let landed = await target.didLandClick(at: point, bounds: presented.bounds)

            return ReactionSample(
                index: index,
                settleMs: settleMs,
                observeMs: observeMs,
                jevMs: jevMs,
                networkMs: networkMs,
                axSnapMs: axSnapMs,
                clickMs: clickMs,
                totalMs: totalMs,
                targetFound: true,
                hitTarget: landed,
                snappedToAX: snappedToAX,
                error: landed ? nil : "click did not register on target pad"
            )
        } catch {
            return ReactionSample(
                index: index, settleMs: 0, observeMs: 0, jevMs: 0, networkMs: networkMs,
                axSnapMs: 0, clickMs: 0, totalMs: t0.duration(to: .now).milliseconds,
                targetFound: false, hitTarget: false, error: "\(error)"
            )
        }
    }
}
