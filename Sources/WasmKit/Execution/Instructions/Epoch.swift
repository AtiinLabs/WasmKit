import _CWasmKit

extension Execution {
    /// Compares the engine's epoch with the store's deadline.
    ///
    /// Reads the store without consulting the engine's configuration, because this instruction
    /// is only ever emitted when that configuration asks for epoch interruption.
    mutating func checkEpoch(sp: Sp) throws {
        let store = self.store.value
        if _slowPath(wasmkit_epoch_load(store.epochCounter) >= store.epochDeadline.pointee) {
            try throwEpochDeadlineReached()
        }
    }

    @inline(never) func throwEpochDeadlineReached() throws -> Never {
        throw Trap(.epochDeadlineReached)
    }
}
