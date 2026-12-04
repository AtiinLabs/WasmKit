import _CWasmKit

/// Advances an engine's epoch, from any thread.
///
/// Get one from ``Engine/epochTicker`` and send it to whichever thread should stop guest code,
/// such as a timer. Calling ``increment()`` is the only thing it does, so it can be shared without
/// sharing the engine. A ticker can outlive its engine, and incrementing it then does nothing
/// observable.
///
/// ```swift
/// let ticker = engine.epochTicker
/// Thread.detachNewThread {
///     while true {
///         Thread.sleep(forTimeInterval: 0.01)
///         ticker.increment()
///     }
/// }
/// ```
public final class EpochTicker: @unchecked Sendable {  // The counter is only accessed atomically.
    /// The epoch. Stores cache its address, so it is allocated once and never moves.
    let counter: UnsafeMutablePointer<UInt64>

    init() {
        counter = .allocate(capacity: 1)
        counter.initialize(to: 0)
    }

    deinit {
        counter.deallocate()
    }

    /// Advances the epoch by one tick.
    ///
    /// A tick is whatever the embedder makes it, typically a timer firing. Guest code at or past
    /// its store's deadline stops at its next check with a trap. The check does not synchronize
    /// with the increment, so a running guest notices the new epoch shortly after, not at once.
    public func increment() {
        wasmkit_epoch_increment(counter)
    }
}
