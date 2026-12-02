import Foundation
import Dispatch
import Testing
import WAT

@testable import WasmKit

@Suite
struct ExecutionLimitsTests {
    /// Both dispatchers must meter identically; direct threading only exists on some platforms.
    static let threadingModels: [EngineConfiguration.ThreadingModel] = {
        var models: [EngineConfiguration.ThreadingModel] = [.token]
        if EngineConfiguration.ThreadingModel.useDirectThreadedCode {
            models.append(.direct)
        }
        return models
    }()

    private func makeInstance(
        _ wat: String,
        threadingModel: EngineConfiguration.ThreadingModel,
        fuelMetering: Bool = false,
        epochInterruption: Bool = false,
        imports: (Store) -> Imports = { _ in Imports() }
    ) throws -> (Store, Instance) {
        let module = try parseWasm(bytes: wat2wasm(wat))
        let engine = Engine(
            configuration: EngineConfiguration(
                threadingModel: threadingModel,
                features: [.referenceTypes],
                fuelMetering: fuelMetering,
                epochInterruption: epochInterruption
            )
        )
        let store = Store(engine: engine)
        return (store, try module.instantiate(store: store, imports: imports(store)))
    }

    private func call(_ instance: Instance, _ name: String, _ arguments: [Value] = []) throws -> [Value] {
        let function = try #require(instance.exports[function: name])
        return try function.invoke(arguments)
    }

    /// The fuel a successful call consumed, given a budget large enough never to run out.
    private func consumed(
        _ wat: String, _ name: String, _ arguments: [Value] = [],
        threadingModel: EngineConfiguration.ThreadingModel
    ) throws -> UInt64 {
        let (store, instance) = try makeInstance(wat, threadingModel: threadingModel, fuelMetering: true)
        store.fuel = Fuel(remaining: 1_000_000)
        _ = try call(instance, name, arguments)
        return try 1_000_000 - #require(store.fuel).remaining
    }

    // MARK: Fuel

    @Test(arguments: threadingModels)
    func fuelStopsInfiniteLoop(model: EngineConfiguration.ThreadingModel) throws {
        let (store, instance) = try makeInstance(
            #"(module (func (export "spin") (loop (br 0))))"#, threadingModel: model, fuelMetering: true)
        store.fuel = Fuel(remaining: 1000)
        let trap = try #require(throws: Trap.self) { try call(instance, "spin") }
        #expect(trap.isOutOfFuel)
        #expect(!trap.isEpochDeadlineReached)
        #expect(!trap.isCallStackExhausted)
    }

    @Test(arguments: threadingModels)
    func fuelStopsUnboundedRecursion(model: EngineConfiguration.ThreadingModel) throws {
        let (store, instance) = try makeInstance(
            #"(module (func $r (export "recurse") (call $r)))"#, threadingModel: model, fuelMetering: true)
        store.fuel = Fuel(remaining: 100)
        let trap = try #require(throws: Trap.self) { try call(instance, "recurse") }
        #expect(trap.isOutOfFuel)
    }

    @Test(arguments: threadingModels)
    func regionsAreChargedOncePerExecution(model: EngineConfiguration.ThreadingModel) throws {
        // i32.const, i32.const, i32.add
        #expect(
            try consumed(
                #"(module (func (export "f") (result i32) (i32.add (i32.const 1) (i32.const 2))))"#, "f",
                threadingModel: model) == 3)
        // Per iteration: local.get, i32.const, i32.sub, local.tee, br_if
        let loop = #"""
            (module (func (export "loop") (param i32)
              (loop (br_if 0 (local.tee 0 (i32.sub (local.get 0) (i32.const 1)))))))
            """#
        #expect(try consumed(loop, "loop", [.i32(3)], threadingModel: model) == 15)
        // The condition belongs to the function region (local.get, if); each arm to itself.
        let branch = #"""
            (module (func (export "f") (param i32) (result i32)
              (if (result i32) (local.get 0)
                (then (i32.const 1))
                (else (i32.add (i32.const 2) (i32.const 3))))))
            """#
        #expect(try consumed(branch, "f", [.i32(1)], threadingModel: model) == 3)
        #expect(try consumed(branch, "f", [.i32(0)], threadingModel: model) == 5)
    }

    @Test(arguments: threadingModels)
    func budgetIsCumulativeAcrossCallsAndSurvivesAFailedCharge(model: EngineConfiguration.ThreadingModel) throws {
        let (store, instance) = try makeInstance(
            #"(module (func (export "f") (result i32) (i32.add (i32.const 1) (i32.const 2))))"#,
            threadingModel: model, fuelMetering: true)
        store.fuel = Fuel(remaining: 7)
        _ = try call(instance, "f")
        _ = try call(instance, "f")
        #expect(store.fuel?.remaining == 1)
        let trap = try #require(throws: Trap.self) { try call(instance, "f") }
        #expect(trap.isOutOfFuel)
        // A charge that cannot be paid leaves the budget untouched, so topping it up resumes.
        #expect(store.fuel?.remaining == 1)
        store.fuel = Fuel(remaining: 10)
        _ = try call(instance, "f")
        #expect(store.fuel?.remaining == 7)
    }

    @Test(arguments: threadingModels)
    func startFunctionSharesTheBudget(model: EngineConfiguration.ThreadingModel) throws {
        let module = try parseWasm(bytes: wat2wasm(#"(module (func $s (loop (br 0))) (start $s))"#))
        let engine = Engine(configuration: EngineConfiguration(threadingModel: model, fuelMetering: true))
        let store = Store(engine: engine)
        store.fuel = Fuel(remaining: 1000)
        let trap = try #require(throws: Trap.self) { try module.instantiate(store: store) }
        #expect(trap.isOutOfFuel)
    }

    @Test(arguments: threadingModels)
    func bulkOperationsAreChargedByTheirSize(model: EngineConfiguration.ThreadingModel) throws {
        // Four operators, plus one unit per 64 bytes moved.
        let memory = #"""
            (module (memory 1)
              (func (export "fill") (memory.fill (i32.const 0) (i32.const 1) (i32.const 65536)))
              (func (export "copy") (memory.copy (i32.const 0) (i32.const 0) (i32.const 65536))))
            """#
        #expect(try consumed(memory, "fill", threadingModel: model) == 4 + 65536 / 64)
        #expect(try consumed(memory, "copy", threadingModel: model) == 4 + 65536 / 64)

        let table = #"""
            (module (table 10 funcref)
              (func (export "fill") (table.fill (i32.const 0) (ref.null func) (i32.const 10))))
            """#
        let tableBytes = UInt64(10 * MemoryLayout<Reference>.stride)
        #expect(try consumed(table, "fill", threadingModel: model) == 4 + tableBytes / 64)

        // i32.const, memory.grow, then the new page.
        let grow = #"""
            (module (memory 1 2) (func (export "grow") (result i32) (memory.grow (i32.const 1))))
            """#
        #expect(try consumed(grow, "grow", threadingModel: model) == 2 + 65536 / 64)
        // A refused growth did no work and costs only its operators.
        let refused = #"""
            (module (memory 1 1) (func (export "grow") (result i32) (memory.grow (i32.const 1))))
            """#
        #expect(try consumed(refused, "grow", threadingModel: model) == 2)
    }

    @Test(arguments: threadingModels)
    func bulkOperationCannotOutrunTheBudget(model: EngineConfiguration.ThreadingModel) throws {
        let (store, instance) = try makeInstance(
            #"""
            (module (memory 1)
              (func (export "fill") (memory.fill (i32.const 0) (i32.const 1) (i32.const 65536))))
            """#, threadingModel: model, fuelMetering: true)
        store.fuel = Fuel(remaining: 100)
        let trap = try #require(throws: Trap.self) { try call(instance, "fill") }
        #expect(trap.isOutOfFuel)
    }

    /// One bulk operation, priced by hand: its operators plus one unit per 64 bytes it moves.
    struct BulkCase: Sendable, CustomTestStringConvertible {
        let name: String
        /// Body of the exported `run` function.
        let body: String
        /// Operators in `body` that generate code, one unit each.
        let operators: UInt64
        /// Bytes the operation is priced at.
        let bytes: UInt64
        var testDescription: String { name }
    }

    static let elementStride = UInt64(MemoryLayout<Reference>.stride)

    static let bulkCases: [BulkCase] = [
        BulkCase(
            name: "memory.copy", body: "(memory.copy (i32.const 4096) (i32.const 0) (i32.const 8192))",
            operators: 4, bytes: 8192),
        BulkCase(
            name: "memory.init", body: "(memory.init $d (i32.const 4096) (i32.const 0) (i32.const 128))",
            operators: 4, bytes: 128),
        BulkCase(
            name: "memory.fill", body: "(memory.fill (i32.const 4096) (i32.const 7) (i32.const 8192))",
            operators: 4, bytes: 8192),
        BulkCase(
            name: "table.copy", body: "(table.copy (i32.const 32) (i32.const 0) (i32.const 32))",
            operators: 4, bytes: 32 * elementStride),
        BulkCase(
            name: "table.init", body: "(table.init $e (i32.const 32) (i32.const 0) (i32.const 32))",
            operators: 4, bytes: 32 * elementStride),
        BulkCase(
            name: "table.fill", body: "(table.fill (i32.const 32) (ref.func $f) (i32.const 32))",
            operators: 4, bytes: 32 * elementStride),
        // The table declares no maximum, so only the budget stands between the guest and the allocation.
        BulkCase(
            name: "table.grow", body: "(drop (table.grow (ref.func $f) (i32.const 1000)))",
            operators: 3, bytes: 1000 * elementStride),
        BulkCase(
            name: "memory.grow", body: "(drop (memory.grow (i32.const 4)))",
            operators: 2, bytes: 4 * 65536),
    ]

    /// A module whose single bulk operation has something to move and somewhere to move it:
    /// memory with a 0xAA prefix and a passive 0xBB segment, and a 64-entry table whose first half
    /// is populated, with a passive segment of 32 functions.
    static func bulkWAT(body: String) -> String {
        let functions = String(repeating: " $f", count: 32)
        return """
            (module
              (memory (export "mem") 1 8)
              (table (export "tab") 64 funcref)
              (data (i32.const 0) "\(String(repeating: "\\aa", count: 8192))")
              (data $d "\(String(repeating: "\\bb", count: 128))")
              (elem (i32.const 0) func\(functions))
              (elem $e func\(functions))
              (func $f)
              (func (export "run") \(body)))
            """
    }

    @Test(arguments: threadingModels, bulkCases)
    func bulkOperationTheBudgetCannotCoverDoesNoWork(model: EngineConfiguration.ThreadingModel, bulk: BulkCase) throws {
        let wat = Self.bulkWAT(body: bulk.body)
        let total = bulk.operators + bulk.bytes / 64
        #expect(try consumed(wat, "run", threadingModel: model) == total)

        let (store, instance) = try makeInstance(wat, threadingModel: model, fuelMetering: true)
        let memory = try #require(instance.exports[memory: "mem"])
        let table = try #require(instance.exports[table: "tab"])
        func snapshot() -> (memory: [UInt8], table: [Reference]) {
            (memory.data, (0..<table.handle.elements.count).map { table[$0] })
        }
        let before = snapshot()

        // One unit short: the operators run, the bulk operation is refused before it starts.
        store.fuel = Fuel(remaining: total - 1)
        let trap = try #require(throws: Trap.self) { try call(instance, "run") }
        #expect(trap.isOutOfFuel)
        let refused = snapshot()
        #expect(refused.memory == before.memory)
        #expect(refused.table == before.table)
        #expect(store.fuel?.remaining == total - 1 - bulk.operators)

        // With exactly enough the same call does its work, so the refusal above was the budget's doing.
        store.fuel = Fuel(remaining: total)
        _ = try call(instance, "run")
        let done = snapshot()
        #expect(done.memory != before.memory || done.table != before.table)
        #expect(store.fuel?.remaining == 0)
    }

    @Test(arguments: threadingModels)
    func refusedGrowthIsFreeEvenWithoutSpareFuel(model: EngineConfiguration.ThreadingModel) throws {
        let (store, instance) = try makeInstance(
            #"""
            (module (memory 1 1) (table 1 2 funcref)
              (func (export "memory") (result i32) (memory.grow (i32.const 1)))
              (func (export "table") (result i32) (table.grow (ref.null func) (i32.const 5))))
            """#, threadingModel: model, fuelMetering: true)
        store.fuel = Fuel(remaining: 2)
        #expect(try call(instance, "memory") == [.i32(UInt32.max)])
        #expect(store.fuel?.remaining == 0)
        store.fuel = Fuel(remaining: 3)
        #expect(try call(instance, "table") == [.i32(UInt32.max)])
        #expect(store.fuel?.remaining == 0)
    }

    @Test(arguments: threadingModels)
    func unmeteredEngineNeverTouchesTheBudget(model: EngineConfiguration.ThreadingModel) throws {
        let (store, instance) = try makeInstance(
            #"""
            (module (memory 1)
              (func (export "work") (param i32) (result i32)
                (memory.fill (i32.const 0) (i32.const 1) (i32.const 65536))
                (loop (br_if 0 (local.tee 0 (i32.sub (local.get 0) (i32.const 1)))))
                (local.get 0)))
            """#, threadingModel: model)
        store.fuel = Fuel(remaining: 5)
        #expect(try call(instance, "work", [.i32(1000)]) == [.i32(0)])
        #expect(store.fuel?.remaining == 5)
    }

    @Test(arguments: threadingModels)
    func storeWithoutBudgetIsUnlimited(model: EngineConfiguration.ThreadingModel) throws {
        let (store, instance) = try makeInstance(
            #"(module (func (export "f") (result i32) (i32.const 1)))"#, threadingModel: model, fuelMetering: true)
        #expect(store.fuel == nil)
        #expect(try call(instance, "f") == [.i32(1)])
        #expect(store.fuel == nil)
    }

    // MARK: Epoch

    @Test(arguments: threadingModels)
    func epochDeadlineStopsAtNextCheckWhenZero(model: EngineConfiguration.ThreadingModel) throws {
        let (store, instance) = try makeInstance(
            #"(module (func (export "spin") (loop (br 0))))"#, threadingModel: model, epochInterruption: true)
        store.setEpochDeadline(ticksBeyondCurrent: 0)
        let trap = try #require(throws: Trap.self) { try call(instance, "spin") }
        #expect(trap.isEpochDeadlineReached)
        #expect(!trap.isOutOfFuel)
    }

    @Test(arguments: threadingModels)
    func oneTickBeforeCallCancelsImmediately(model: EngineConfiguration.ThreadingModel) throws {
        let (store, instance) = try makeInstance(
            #"(module (func (export "f") (result i32) (i32.const 1)))"#, threadingModel: model, epochInterruption: true)
        store.setEpochDeadline(ticksBeyondCurrent: 1)
        // Short of the deadline the guest runs.
        #expect(try call(instance, "f") == [.i32(1)])
        store.engine.epochTicker.increment()
        let trap = try #require(throws: Trap.self) { try call(instance, "f") }
        #expect(trap.isEpochDeadlineReached)
        // Reaching the deadline is sticky until a new one is set.
        #expect(throws: Trap.self) { try call(instance, "f") }
        store.setEpochDeadline(ticksBeyondCurrent: 1)
        #expect(try call(instance, "f") == [.i32(1)])
    }

    @Test(arguments: threadingModels)
    func tickerOnAnotherThreadStopsRunningGuest(model: EngineConfiguration.ThreadingModel) throws {
        let (store, instance) = try makeInstance(
            #"(module (func (export "spin") (loop (br 0))))"#, threadingModel: model, epochInterruption: true)
        store.setEpochDeadline(ticksBeyondCurrent: 1)
        let ticker = store.engine.epochTicker
        DispatchQueue.global().async { ticker.increment() }
        let trap = try #require(throws: Trap.self) { try call(instance, "spin") }
        #expect(trap.isEpochDeadlineReached)
    }

    @Test(arguments: threadingModels)
    func epochChecksGuardRecursion(model: EngineConfiguration.ThreadingModel) throws {
        let (store, instance) = try makeInstance(
            #"(module (func $r (export "recurse") (call $r)))"#, threadingModel: model, epochInterruption: true)
        store.setEpochDeadline(ticksBeyondCurrent: 0)
        let trap = try #require(throws: Trap.self) { try call(instance, "recurse") }
        #expect(trap.isEpochDeadlineReached)
    }

    @Test(arguments: threadingModels)
    func epochWithoutInterruptionIsIgnored(model: EngineConfiguration.ThreadingModel) throws {
        let (store, instance) = try makeInstance(
            #"(module (func (export "f") (result i32) (i32.const 1)))"#, threadingModel: model)
        store.setEpochDeadline(ticksBeyondCurrent: 0)
        store.engine.epochTicker.increment()
        #expect(try call(instance, "f") == [.i32(1)])
    }

    @Test(arguments: threadingModels)
    func fuelAndEpochCanBeCombined(model: EngineConfiguration.ThreadingModel) throws {
        let (store, instance) = try makeInstance(
            #"(module (func (export "spin") (loop (br 0))))"#, threadingModel: model,
            fuelMetering: true, epochInterruption: true)
        store.fuel = Fuel(remaining: 1000)
        let fuelTrap = try #require(throws: Trap.self) { try call(instance, "spin") }
        #expect(fuelTrap.isOutOfFuel)
        store.fuel = Fuel(remaining: .max)
        store.setEpochDeadline(ticksBeyondCurrent: 0)
        let epochTrap = try #require(throws: Trap.self) { try call(instance, "spin") }
        #expect(epochTrap.isEpochDeadlineReached)
    }

    /// Functions that never stop, each calling `hook` once per round: a self tail call, an indirect
    /// recursion, an indirect tail call, and a plain loop.
    static let spinningModule = #"""
        (module
          (import "env" "hook" (func $hook))
          (type $t (func))
          (table 2 funcref)
          (elem (i32.const 0) func $callIndirect $tailIndirect)
          (func $tailSelf (export "tailSelf") (call $hook) (return_call $tailSelf))
          (func $callIndirect (export "callIndirect") (call $hook) (call_indirect (type $t) (i32.const 0)))
          (func $tailIndirect (export "tailIndirect") (call $hook) (return_call_indirect (type $t) (i32.const 1)))
          (func (export "loop") (loop (call $hook) (br 0))))
        """#

    static let spinners = ["tailSelf", "callIndirect", "tailIndirect"]

    /// Counts calls to the host `hook` function, and runs `action` with the new count and the
    /// engine's ticker.
    final class Hook: @unchecked Sendable {  // Guarded by the lock.
        private let lock = NSLock()
        private var count = 0
        private let action: @Sendable (Int, EpochTicker) -> Void

        init(action: @escaping @Sendable (Int, EpochTicker) -> Void = { _, _ in }) {
            self.action = action
        }

        var calls: Int {
            lock.withLock { count }
        }

        func imports(_ store: Store) -> Imports {
            let ticker = store.engine.epochTicker
            let function = Function(store: store, parameters: []) { _, _ in
                let count = self.lock.withLock { () -> Int in
                    self.count += 1
                    return self.count
                }
                self.action(count, ticker)
                return []
            }
            return ["env": ["hook": function]]
        }
    }

    @Test(arguments: threadingModels, spinners)
    func fuelStopsCallsThatNeverReturn(model: EngineConfiguration.ThreadingModel, spinner: String) throws {
        let hook = Hook()
        let (store, instance) = try makeInstance(
            Self.spinningModule, threadingModel: model, fuelMetering: true, imports: hook.imports)
        store.fuel = Fuel(remaining: 1000)
        let trap = try #require(throws: Trap.self) { try call(instance, spinner) }
        #expect(trap.isOutOfFuel)
        #expect(!trap.isCallStackExhausted)
        #expect(hook.calls > 1)
    }

    @Test(arguments: threadingModels, spinners)
    func epochStopsCallsThatNeverReturn(model: EngineConfiguration.ThreadingModel, spinner: String) throws {
        // The tick lands inside the third round, so it is the check on entering the fourth that
        // must stop the guest, not the one at the first entry.
        let hook = Hook { count, ticker in
            if count == 3 { ticker.increment() }
        }
        let (store, instance) = try makeInstance(
            Self.spinningModule, threadingModel: model, epochInterruption: true, imports: hook.imports)
        store.setEpochDeadline(ticksBeyondCurrent: 1)
        let trap = try #require(throws: Trap.self) { try call(instance, spinner) }
        #expect(trap.isEpochDeadlineReached)
        #expect(hook.calls == 3)
    }

    @Test(arguments: threadingModels)
    func tickAfterGuestEntersLoopStopsIt(model: EngineConfiguration.ThreadingModel) throws {
        // The guest tells the ticking thread when it is inside its loop, so the tick provably
        // arrives while the guest is running rather than before it started.
        let entered = DispatchSemaphore(value: 0)
        let hook = Hook { _, _ in entered.signal() }
        let (store, instance) = try makeInstance(
            Self.spinningModule, threadingModel: model, epochInterruption: true, imports: hook.imports)
        store.setEpochDeadline(ticksBeyondCurrent: 1)
        let ticker = store.engine.epochTicker
        let ticked = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            // A bounded wait only so that a broken guest fails the test instead of hanging it.
            if entered.wait(timeout: .now() + 60) == .success {
                ticker.increment()
            }
            ticked.signal()
        }
        let trap = try #require(throws: Trap.self) { try call(instance, "loop") }
        #expect(trap.isEpochDeadlineReached)
        #expect(hook.calls >= 1)
        ticked.wait()
    }

    @Test(arguments: threadingModels)
    func epochDeadlineSaturatesInsteadOfWrapping(model: EngineConfiguration.ThreadingModel) throws {
        let (store, instance) = try makeInstance(
            #"(module (func (export "f") (result i32) (i32.const 1)))"#, threadingModel: model, epochInterruption: true)
        store.engine.epochTicker.increment()
        // One tick has passed, so this sum overflows; wrapped it would be a deadline already behind us.
        store.setEpochDeadline(ticksBeyondCurrent: .max)
        #expect(store.epochDeadline.pointee == UInt64.max)
        #expect(try call(instance, "f") == [.i32(1)])
        // The largest sum that still fits is taken as is.
        store.setEpochDeadline(ticksBeyondCurrent: .max - 1)
        #expect(store.epochDeadline.pointee == UInt64.max)
        store.setEpochDeadline(ticksBeyondCurrent: .max - 2)
        #expect(store.epochDeadline.pointee == UInt64.max - 1)
        #expect(try call(instance, "f") == [.i32(1)])
    }

    // MARK: Classification

    @Test(arguments: threadingModels)
    func callStackExhaustionIsClassified(model: EngineConfiguration.ThreadingModel) throws {
        let (_, instance) = try makeInstance(
            #"(module (func $r (export "recurse") (call $r)))"#, threadingModel: model)
        let trap = try #require(throws: Trap.self) { try call(instance, "recurse") }
        #expect(trap.isCallStackExhausted)
        #expect(!trap.isOutOfFuel)
        #expect(!trap.isEpochDeadlineReached)
    }

    @Test(arguments: threadingModels)
    func otherTrapsAreNotBudgetTraps(model: EngineConfiguration.ThreadingModel) throws {
        let (_, instance) = try makeInstance(
            #"(module (func (export "f") (unreachable)))"#, threadingModel: model,
            fuelMetering: true, epochInterruption: true)
        let trap = try #require(throws: Trap.self) { try call(instance, "f") }
        #expect(!trap.isOutOfFuel)
        #expect(!trap.isEpochDeadlineReached)
        #expect(!trap.isCallStackExhausted)
    }
}
