import WasmParser
import _CWasmKit

/// A budget for WebAssembly execution, measured in fuel.
///
/// One unit of fuel is roughly one executed WebAssembly operator; bulk memory and table
/// operations additionally cost one unit per 64 bytes they move.
public struct Fuel: Sendable {
    /// The fuel remaining in this budget.
    public var remaining: UInt64

    /// Creates a budget with the given amount of fuel remaining.
    public init(remaining: UInt64) {
        self.remaining = remaining
    }
}

/// A container to manage WebAssembly object space.
/// > Note:
/// <https://webassembly.github.io/spec/core/exec/runtime.html#store>
public final class Store {
    var nameRegistry = NameRegistry()
    @_spi(Fuzzing)  // Consider making this public
    public var resourceLimiter: ResourceLimiter = DefaultResourceLimiter()

    /// The remaining fuel. `UInt64.max` means "unlimited".
    ///
    /// Allocated once so that the interpreter can charge it through a stable address without an
    /// exclusivity check. Unsynchronized: a `Store` is thread-confined.
    let remainingFuel: UnsafeMutablePointer<UInt64>
    /// Whether this store's engine meters fuel.
    ///
    /// Bulk memory and table handlers exist whether or not fuel is metered, so they have to ask.
    let isFuelMetered: Bool
    /// Whether a budget was ever set. Distinguishes "unlimited" from a budget that happens to
    /// hold `UInt64.max`.
    private var hasFuel: Bool = false

    /// The epoch at which guest code running on this store stops. `UInt64.max` means "never".
    ///
    /// Allocated once so that the `checkEpoch` handler reads it without an exclusivity check.
    let epochDeadline: UnsafeMutablePointer<UInt64>
    /// The engine's epoch, cached so that `checkEpoch` reaches it in one load. Owned by the
    /// engine's ticker, which the engine (and therefore this store) keeps alive.
    let epochCounter: UnsafePointer<UInt64>

    /// The remaining execution budget of this store, or `nil` when execution is unlimited.
    /// (Default: `nil`)
    ///
    /// Execution traps with an out-of-fuel trap once the budget is exhausted. The remaining fuel
    /// is left untouched by the failed charge, and the budget is cumulative across every call made
    /// on this store, so it bounds initialization and all exported function calls together.
    ///
    /// - Note: This has no effect unless the store's engine was configured with
    ///   ``EngineConfiguration/fuelMetering``. Setting a budget on an engine without fuel metering
    ///   is accepted, but nothing consumes it, so the value never decreases.
    public var fuel: Fuel? {
        get {
            hasFuel ? Fuel(remaining: remainingFuel.pointee) : nil
        }
        set {
            assign(fuel: newValue)
        }
        _modify {
            var value = hasFuel ? Fuel(remaining: remainingFuel.pointee) : nil
            defer { assign(fuel: value) }
            yield &value
        }
    }

    private func assign(fuel newValue: Fuel?) {
        hasFuel = newValue != nil
        remainingFuel.pointee = newValue?.remaining ?? .max
    }

    @available(*, unavailable)
    public var namedModuleInstances: [String: Any] {
        fatalError()
    }

    /// The allocator allocating and retaining resources for this store.
    let allocator: StoreAllocator
    /// The engine associated with this store.
    public let engine: Engine

    /// Create a new store associated with the given engine.
    public init(engine: Engine) {
        self.engine = engine
        self.allocator = StoreAllocator(funcTypeInterner: engine.funcTypeInterner)
        self.isFuelMetered = engine.configuration.fuelMetering
        let remainingFuel = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
        remainingFuel.initialize(to: .max)
        self.remainingFuel = remainingFuel
        let epochDeadline = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
        epochDeadline.initialize(to: .max)
        self.epochDeadline = epochDeadline
        self.epochCounter = UnsafePointer(engine.epochTicker.counter)
    }

    deinit {
        remainingFuel.deallocate()
        epochDeadline.deallocate()
    }

    /// Stops guest code once the engine's epoch has advanced `ticks` times from now.
    /// (Default: never)
    ///
    /// Guest code checks the epoch at function entries and loop headers, and traps at the
    /// deadline. Zero stops at the next check. A store that has reached its deadline keeps
    /// trapping until a new deadline is set.
    ///
    /// - Note: This has no effect unless the store's engine was configured with
    ///   ``EngineConfiguration/epochInterruption``.
    public func setEpochDeadline(ticksBeyondCurrent ticks: UInt64) {
        let (deadline, overflow) = wasmkit_epoch_load(epochCounter).addingReportingOverflow(ticks)
        epochDeadline.pointee = overflow ? .max : deadline
    }
}

extension Store: Equatable {
    public static func == (lhs: Store, rhs: Store) -> Bool {
        /// Use reference identity for equality comparison.
        return lhs === rhs
    }
}

/// A caller context passed to host functions
public struct Caller {
    private let instanceHandle: InternalInstance?
    /// The instance that called the host function.
    /// - Note: This property is `nil` if a `Function` backed by a host function is called directly.
    public var instance: Instance? {
        guard let instanceHandle else { return nil }
        return Instance(handle: instanceHandle, store: store)
    }

    /// The engine associated with the caller execution context.
    public var engine: Engine { store.engine }

    /// The store associated with the caller execution context.
    public let store: Store

    /// The runtime that called the host function.
    @available(*, unavailable, message: "Use `engine` instead")
    public var runtime: Runtime { fatalError() }

    init(instanceHandle: InternalInstance?, store: Store) {
        self.instanceHandle = instanceHandle
        self.store = store
    }
}

struct HostFunctionEntity {
    let type: InternedFuncType
    let implementation: (Caller, [Value]) throws -> [Value]
}

extension Store {
    @available(*, unavailable, message: "Use ``Imports/define(_:as:)`` instead. Or use ``Runtime/register(_:as:)`` as a temporary drop-in replacement.")
    public func register(_ instance: Instance, as name: String) throws {}

    /// Register the given host module in this store with the given name.
    ///
    /// - Parameters:
    ///   - hostModule: A host module to register.
    ///   - name: A name to register the given host module.
    @available(*, unavailable, message: "Use ``Imports/define(_:as:)`` instead. Or use ``Runtime/register(_:as:)`` as a temporary drop-in replacement.")
    public func register(_ hostModule: HostModule, as name: String, runtime: Any) throws {}

    @available(*, deprecated, message: "Address-based APIs has been removed; use Memory instead")
    public func memory(at address: Memory) -> Memory {
        address
    }

    @available(*, deprecated, message: "Address-based APIs has been removed; use Memory instead")
    public func withMemory<T>(at address: Memory, _ body: (Memory) throws -> T) rethrows -> T {
        try body(address)
    }
}
