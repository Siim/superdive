import Foundation

/// Rebuilds the audio engine after a device change. Bluetooth hand-offs fire two to four configuration changes in a
/// burst and briefly report a 0 Hz, 0-channel input, so a rebuild waits for the burst to settle (`debounce`) and a failed
/// one is tried again after each of `retries` before giving up.
actor EngineRestarter {
    nonisolated let debounce: Duration
    nonisolated let retries: [Duration]
    private var pending: Task<Void, Never>?
    private var generation = 0

    init(debounce: Duration = .milliseconds(250),
         retries: [Duration] = [.milliseconds(250), .milliseconds(500), .seconds(1)]) {
        self.debounce = debounce
        self.retries = retries
    }

    /// Another change: `rebuild` runs `debounce` after the last change of a burst, and again after each retry wait
    /// while it returns false. `gaveUp` runs once every try has failed. A newer change or `cancel` replaces the attempt.
    func changed(rebuild: @escaping @Sendable () async -> Bool, gaveUp: @escaping @Sendable () async -> Void) {
        generation += 1
        let id = generation
        pending?.cancel()
        let waits = [debounce] + retries
        pending = Task {
            for wait in waits {
                try? await Task.sleep(for: wait)
                guard !Task.isCancelled, self.isCurrent(id) else { return }
                if await rebuild() { return }
            }
            guard self.isCurrent(id) else { return }
            await gaveUp()
        }
    }

    func cancel() {
        generation += 1
        pending?.cancel()
        pending = nil
    }

    private func isCurrent(_ id: Int) -> Bool { id == generation }
}
