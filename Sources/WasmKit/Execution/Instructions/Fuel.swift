extension Execution {
    /// Charges the fuel cost of the region beginning at this instruction.
    ///
    /// The charge is all-or-nothing: when the budget cannot cover it, the remaining fuel is left
    /// as it was, so a caller that tops the budget up can run the same code again.
    ///
    /// The counter is read straight from the store without consulting the engine's configuration,
    /// because this instruction is only ever emitted when that configuration asks for metering.
    mutating func consumeFuel(sp: Sp, immediate: Instruction.ConsumeFuelOperand) throws {
        let fuel = store.value.remainingFuel
        let (remaining, underflow) = fuel.pointee.subtractingReportingOverflow(immediate.raw)
        if _slowPath(underflow) {
            try throwOutOfFuel()
        }
        fuel.pointee = remaining
    }

    @inline(never) func throwOutOfFuel() throws -> Never {
        throw Trap(.outOfFuel)
    }

    /// The byte count a bulk operation over `count` table elements is priced at.
    ///
    /// Saturates rather than wrapping: a length whose byte count overflows 64 bits must price at
    /// everything the budget has, never a small wrapped-around amount.
    @inline(__always)
    func bytesOfElements(_ count: UInt64) -> UInt64 {
        let (bytes, overflow) = count.multipliedReportingOverflow(by: UInt64(MemoryLayout<Reference>.stride))
        return overflow ? .max : bytes
    }

    /// Refuses, without charging, a bulk memory or table operation that the budget cannot cover.
    ///
    /// Call this after the operation's bounds checks and before it mutates or allocates anything,
    /// so that an operation the budget cannot pay for does no work, and a trapping one costs only
    /// its operator. Pair it with ``chargeBytesCopied(_:)`` once the operation has succeeded.
    /// This one consults the configuration: these handlers exist whether or not the engine meters
    /// fuel, and a store given a budget on an unmetered engine must keep it untouched.
    @inline(__always)
    func requireBytesCopied(_ bytes: UInt64) throws {
        let store = self.store.value
        guard store.isFuelMetered else { return }
        if _slowPath(store.remainingFuel.pointee < bytes / 64) {
            try throwOutOfFuel()
        }
    }

    /// Charges one unit of fuel per 64 bytes moved by a bulk memory or table operation.
    ///
    /// Must follow a successful ``requireBytesCopied(_:)`` for the same size, which is what
    /// guarantees the budget covers the deduction.
    @inline(__always)
    func chargeBytesCopied(_ bytes: UInt64) {
        let store = self.store.value
        guard store.isFuelMetered else { return }
        store.remainingFuel.pointee &-= bytes / 64
    }
}
