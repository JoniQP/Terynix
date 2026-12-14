import Foundation

// MARK: - What this file is, and isn't
//
// A real, from-scratch 8086-class 16-bit real-mode x86 interpreter:
// real registers, a real 1 MB memory space, real ModRM address decoding,
// and flag arithmetic worked out from first principles (see the ADD/SUB
// flag derivations below) rather than copied from somewhere uncheckable.
//
// Coverage is deliberately partial — see X86InstructionSet.swift for
// exactly which opcodes are implemented. Anything outside that set stops
// the CPU cleanly via `stopReason` rather than guessing or crashing.
// Real mode only: there is no protected-mode support here at all, which
// is also realistically where any real bootloader will take this CPU
// past what it can do — see the README.

struct X86Registers {
    var ax: UInt16 = 0
    var bx: UInt16 = 0
    var cx: UInt16 = 0
    var dx: UInt16 = 0
    var si: UInt16 = 0
    var di: UInt16 = 0
    var bp: UInt16 = 0
    var sp: UInt16 = 0
    var cs: UInt16 = 0
    var ds: UInt16 = 0
    var es: UInt16 = 0
    var ss: UInt16 = 0
    var ip: UInt16 = 0
    var fs: UInt16 = 0
    var gs: UInt16 = 0

    // Upper 16 bits of the 32-bit registers EAX…EDI. 16-bit code never touches them; code using the
    // 0x66 operand-size prefix reads and writes them as part of EAX…EDI. Keeping the existing 16-bit
    // fields as the low halves leaves every pre-existing instruction handler untouched — and correct:
    // a 16-bit write really does leave the upper half alone.
    var eaxHigh: UInt16 = 0
    var ecxHigh: UInt16 = 0
    var edxHigh: UInt16 = 0
    var ebxHigh: UInt16 = 0
    var espHigh: UInt16 = 0
    var ebpHigh: UInt16 = 0
    var esiHigh: UInt16 = 0
    var ediHigh: UInt16 = 0

    var eax: UInt32 {
        get { (UInt32(eaxHigh) << 16) | UInt32(ax) }
        set { eaxHigh = UInt16(truncatingIfNeeded: newValue >> 16); ax = UInt16(truncatingIfNeeded: newValue) }
    }
    var ecx: UInt32 {
        get { (UInt32(ecxHigh) << 16) | UInt32(cx) }
        set { ecxHigh = UInt16(truncatingIfNeeded: newValue >> 16); cx = UInt16(truncatingIfNeeded: newValue) }
    }
    var edx: UInt32 {
        get { (UInt32(edxHigh) << 16) | UInt32(dx) }
        set { edxHigh = UInt16(truncatingIfNeeded: newValue >> 16); dx = UInt16(truncatingIfNeeded: newValue) }
    }
    var ebx: UInt32 {
        get { (UInt32(ebxHigh) << 16) | UInt32(bx) }
        set { ebxHigh = UInt16(truncatingIfNeeded: newValue >> 16); bx = UInt16(truncatingIfNeeded: newValue) }
    }
    var esp: UInt32 {
        get { (UInt32(espHigh) << 16) | UInt32(sp) }
        set { espHigh = UInt16(truncatingIfNeeded: newValue >> 16); sp = UInt16(truncatingIfNeeded: newValue) }
    }
    var ebp: UInt32 {
        get { (UInt32(ebpHigh) << 16) | UInt32(bp) }
        set { ebpHigh = UInt16(truncatingIfNeeded: newValue >> 16); bp = UInt16(truncatingIfNeeded: newValue) }
    }
    var esi: UInt32 {
        get { (UInt32(esiHigh) << 16) | UInt32(si) }
        set { esiHigh = UInt16(truncatingIfNeeded: newValue >> 16); si = UInt16(truncatingIfNeeded: newValue) }
    }
    var edi: UInt32 {
        get { (UInt32(ediHigh) << 16) | UInt32(di) }
        set { ediHigh = UInt16(truncatingIfNeeded: newValue >> 16); di = UInt16(truncatingIfNeeded: newValue) }
    }

    var cf = false
    var zf = false
    var sf = false
    var of = false
    var af = false
    var pf = false
    var interruptsEnabled = true
    var directionFlag = false // false = SI/DI step forward, true = backward

    var al: UInt8 {
        get { UInt8(ax & 0xFF) }
        set { ax = (ax & 0xFF00) | UInt16(newValue) }
    }
    var ah: UInt8 {
        get { UInt8(ax >> 8) }
        set { ax = (ax & 0x00FF) | (UInt16(newValue) << 8) }
    }
    var bl: UInt8 {
        get { UInt8(bx & 0xFF) }
        set { bx = (bx & 0xFF00) | UInt16(newValue) }
    }
    var bh: UInt8 {
        get { UInt8(bx >> 8) }
        set { bx = (bx & 0x00FF) | (UInt16(newValue) << 8) }
    }
    var cl: UInt8 {
        get { UInt8(cx & 0xFF) }
        set { cx = (cx & 0xFF00) | UInt16(newValue) }
    }
    var ch: UInt8 {
        get { UInt8(cx >> 8) }
        set { cx = (cx & 0x00FF) | (UInt16(newValue) << 8) }
    }
    var dl: UInt8 {
        get { UInt8(dx & 0xFF) }
        set { dx = (dx & 0xFF00) | UInt16(newValue) }
    }
    var dh: UInt8 {
        get { UInt8(dx >> 8) }
        set { dx = (dx & 0x00FF) | (UInt16(newValue) << 8) }
    }

    /// Packs the booleans above into the classic x86 FLAGS layout, for PUSHF.
    var flagsWord: UInt16 {
        var f: UInt16 = 0x0002 // bit 1 is reserved, always reads as 1
        if cf { f |= 0x0001 }
        if pf { f |= 0x0004 }
        if af { f |= 0x0010 }
        if zf { f |= 0x0040 }
        if sf { f |= 0x0080 }
        if interruptsEnabled { f |= 0x0200 }
        if directionFlag { f |= 0x0400 }
        if of { f |= 0x0800 }
        return f
    }

    mutating func setFlagsWord(_ f: UInt16) {
        cf = (f & 0x0001) != 0
        pf = (f & 0x0004) != 0
        af = (f & 0x0010) != 0
        zf = (f & 0x0040) != 0
        sf = (f & 0x0080) != 0
        interruptsEnabled = (f & 0x0200) != 0
        directionFlag = (f & 0x0400) != 0
        of = (f & 0x0800) != 0
    }
}

enum X86StopReason: Sendable, Equatable {
    case running
    case halted                                           // guest executed HLT — a clean, successful stop
    case unsupportedOpcode(UInt8, atAddress: String)
    case unsupportedGroupOpcode(UInt8, reg: UInt8, atAddress: String)
    /// `ah` is the guest's AH at the time of the call — for BIOS services the
    /// sub-function number, which is exactly what you need to know to decide
    /// what to implement next.
    case unsupportedInterrupt(UInt8, ah: UInt8, atAddress: String)
    case divideError(atAddress: String)                   // divide by zero, or a quotient too large for the destination
    /// The guest jumped to its own address (`jmp $`, `jz $`, ...). Nothing in
    /// this emulator delivers hardware interrupts, so such a loop can never end;
    /// most tiny boot sectors finish this way after printing their message.
    case infiniteLoop(atAddress: String)
    /// A two-byte (0x0F-prefixed) opcode this interpreter doesn't implement; the byte is the second one.
    case unsupportedTwoByteOpcode(UInt8, atAddress: String)
    /// An opcode used with a 0x66 (32-bit operand) or 0x67 (32-bit address) prefix whose prefixed form
    /// isn't implemented. The byte is the opcode, without its prefixes.
    case unsupportedPrefixedOpcode(UInt8, atAddress: String)
    /// LGDT / LIDT / LMSW / MOV CR0 — the guest is leaving real mode. This emulator has no protected
    /// mode, so this is the furthest a boot can go; everything before it genuinely ran.
    case protectedModeSwitch(atAddress: String)
    /// A 32-bit effective address beyond the 64 KB real-mode segment limit (real hardware faults here).
    case segmentLimitExceeded(offset: UInt32, atAddress: String)
    case diskError(String)

    var isStopped: Bool { self != .running }
}

final class X86CPU {
    // Not private(set): Swift's access control is file-scoped, and the
    // CPU's own logic is deliberately split across X86CPU.swift,
    // X86InstructionSet.swift, and X86BIOSServices.swift for readability,
    // all of which need to mutate registers directly. Code outside the
    // Emulation layer (the view model) only ever reads this.
    var regs = X86Registers()
    private(set) var memory: [UInt8]
    private(set) var stopReason: X86StopReason = .running
    private(set) var instructionsExecuted = 0

    /// Where the instruction currently being (or last) executed starts.
    /// Stored as plain integers: formatting a string for every executed
    /// instruction would dominate the run time once the interpreter runs
    /// thousands of instructions per UI tick, so the text is only built
    /// when somebody actually asks for it (stop reasons, the trace panel).
    private(set) var lastInstructionCS: UInt16 = 0
    private(set) var lastInstructionIP: UInt16 = 0
    var lastInstructionAddress: String {
        String(format: "%04X:%04X", UInt32(lastInstructionCS), UInt32(lastInstructionIP))
    }

    /// One entry of the rolling instruction log: address plus the first 4 raw
    /// bytes there — not a disassembly, consistent with the earlier decision
    /// not to build one (a wrong disassembly would be worse than none).
    private struct TraceRecord {
        var cs: UInt16 = 0
        var ip: UInt16 = 0
        var b0: UInt8 = 0
        var b1: UInt8 = 0
        var b2: UInt8 = 0
        var b3: UInt8 = 0
    }
    private static let traceCapacity = 200
    private var traceRing = [TraceRecord](repeating: TraceRecord(), count: X86CPU.traceCapacity)
    private var traceNext = 0
    private var traceCount = 0

    /// The most recent `limit` instructions, oldest first, as display text.
    func recentTrace(_ limit: Int) -> [String] {
        let take = min(max(limit, 0), traceCount)
        var lines: [String] = []
        lines.reserveCapacity(take)
        var index = (traceNext - take + X86CPU.traceCapacity) % X86CPU.traceCapacity
        for _ in 0..<take {
            let r = traceRing[index]
            lines.append(String(format: "%04X:%04X  %02X %02X %02X %02X",
                                UInt32(r.cs), UInt32(r.ip),
                                UInt32(r.b0), UInt32(r.b1), UInt32(r.b2), UInt32(r.b3)))
            index = (index + 1) % X86CPU.traceCapacity
        }
        return lines
    }

    /// The whole log (up to 200 entries), oldest first.
    var executionTrace: [String] { recentTrace(traceCount) }
    /// True while the guest is blocked in a genuinely-waiting `INT 16h,
    /// AH=00h` call with no key available yet — set and cleared by
    /// X86BIOSServices.swift's keyboard interrupt handler.
    var isWaitingForKey = false

    /// State behind port 0x61 reads: bit 4 toggles on every read (see performPortRead).
    var portSystemControlB: UInt8 = 0

    /// Prefix state of the instruction being executed: set by step() from the 0x66/0x67 bytes in
    /// front of the opcode and cleared at the start of every step.
    var operandSize32 = false
    var addressSize32 = false
    /// The full effective offset computed by the most recent `decodeModRM` (LEA needs all 32 bits).
    var lastEffectiveOffset: UInt32 = 0
    /// LEA computes an address without touching memory, so it may exceed the 64 KB real-mode segment
    /// limit that any real memory access with a 32-bit effective address is checked against.
    var permitOversizedEffectiveAddress = false

    let biosServices: X86BIOSServices

    init(biosServices: X86BIOSServices) {
        self.memory = [UInt8](repeating: 0, count: 0x10_0000) // 1 MB real-mode address space
        self.biosServices = biosServices
        installBIOSArea() // interrupt vector table, BIOS data area, ROM stubs — see X86BIOSServices.swift
    }

    /// Queues a keypress for the next `INT 16h` call to see — the only
    /// way keys reach the guest, called from the session screen's
    /// on-screen key buttons.
    func pressKey(_ key: KeyEvent) {
        biosServices.pressKey(key)
    }

    /// Copies bytes straight into memory at a physical address — used once,
    /// to load the boot code at its BIOS load address before execution starts.
    func loadBytes(_ bytes: [UInt8], atPhysicalAddress address: Int) {
        for (i, b) in bytes.enumerated() where address + i < memory.count {
            memory[address + i] = b
        }
    }

    // MARK: - Addressing

    func physicalAddress(segment: UInt16, offset: UInt16) -> Int {
        (Int(segment) << 4) + Int(offset)
    }

    func readMem8(_ address: Int) -> UInt8 {
        guard memory.indices.contains(address) else { return 0 }
        return memory[address]
    }
    func readMem16(_ address: Int) -> UInt16 {
        UInt16(readMem8(address)) | (UInt16(readMem8(address + 1)) << 8)
    }
    func writeMem8(_ address: Int, _ value: UInt8) {
        guard memory.indices.contains(address) else { return }
        memory[address] = value
    }
    func writeMem16(_ address: Int, _ value: UInt16) {
        writeMem8(address, UInt8(value & 0xFF))
        writeMem8(address + 1, UInt8(value >> 8))
    }

    func fetch8() -> UInt8 {
        let addr = physicalAddress(segment: regs.cs, offset: regs.ip)
        let b = readMem8(addr)
        regs.ip = regs.ip &+ 1
        return b
    }
    func fetch16() -> UInt16 {
        let lo = fetch8()
        let hi = fetch8()
        return UInt16(lo) | (UInt16(hi) << 8)
    }
    func fetchSigned8() -> Int8 {
        Int8(bitPattern: fetch8())
    }

    func pushWord(_ value: UInt16) {
        regs.sp = regs.sp &- 2
        writeMem16(physicalAddress(segment: regs.ss, offset: regs.sp), value)
    }
    func popWord() -> UInt16 {
        let value = readMem16(physicalAddress(segment: regs.ss, offset: regs.sp))
        regs.sp = regs.sp &+ 2
        return value
    }

    // MARK: - Operands

    /// A decoded ModRM operand. The memory case carries both the resolved
    /// physical address (for actual reads/writes) and the raw 16-bit
    /// effective offset before segment combination (needed by LEA, which
    /// wants the offset itself, not a dereferenceable address).
    enum Operand {
        case register(Int)
        case memory(address: Int, offset: UInt16)
    }

    /// Decodes a ModRM byte, consuming any displacement bytes it implies.
    /// Addressing-mode table and the mod=00/rm=110 direct-address special
    /// case follow the standard 8086 ModRM encoding exactly; segment
    /// defaults to SS only for the BP-based forms, DS otherwise, matching
    /// real hardware.
    func decodeModRM(segmentOverride: UInt16?) -> (reg: Int, rm: Operand) {
        let modrm = fetch8()
        let mod = (modrm >> 6) & 0x3
        let reg = Int((modrm >> 3) & 0x7)
        let rmField = Int(modrm & 0x7)

        if mod == 0b11 {
            return (reg, .register(rmField))
        }

        if addressSize32 { // 0x67 prefix: 32-bit registers, optional SIB byte (X86Instructions32.swift)
            return (reg, decodeMemoryOperand32(mod: mod, rmField: rmField, segmentOverride: segmentOverride))
        }

        var usesBP = false
        var effectiveOffset: UInt16

        switch rmField {
        case 0: effectiveOffset = regs.bx &+ regs.si
        case 1: effectiveOffset = regs.bx &+ regs.di
        case 2: effectiveOffset = regs.bp &+ regs.si; usesBP = true
        case 3: effectiveOffset = regs.bp &+ regs.di; usesBP = true
        case 4: effectiveOffset = regs.si
        case 5: effectiveOffset = regs.di
        case 6:
            if mod == 0b00 {
                effectiveOffset = fetch16() // direct address, no base register
            } else {
                effectiveOffset = regs.bp
                usesBP = true
            }
        default: // 7
            effectiveOffset = regs.bx
        }

        switch mod {
        case 0b01:
            let disp = Int16(fetchSigned8())
            effectiveOffset = effectiveOffset &+ UInt16(bitPattern: disp)
        case 0b10:
            let disp = Int16(bitPattern: fetch16())
            effectiveOffset = effectiveOffset &+ UInt16(bitPattern: disp)
        default:
            break
        }

        lastEffectiveOffset = UInt32(effectiveOffset)
        let segment = segmentOverride ?? (usesBP ? regs.ss : regs.ds)
        let address = physicalAddress(segment: segment, offset: effectiveOffset)
        return (reg, .memory(address: address, offset: effectiveOffset))
    }

    func readRegister(_ index: Int, isByte: Bool) -> UInt16 {
        if isByte {
            switch index {
            case 0: return UInt16(regs.al)
            case 1: return UInt16(regs.cl)
            case 2: return UInt16(regs.dl)
            case 3: return UInt16(regs.bl)
            case 4: return UInt16(regs.ah)
            case 5: return UInt16(regs.ch)
            case 6: return UInt16(regs.dh)
            default: return UInt16(regs.bh)
            }
        }
        switch index {
        case 0: return regs.ax
        case 1: return regs.cx
        case 2: return regs.dx
        case 3: return regs.bx
        case 4: return regs.sp
        case 5: return regs.bp
        case 6: return regs.si
        default: return regs.di
        }
    }

    func writeRegister(_ index: Int, isByte: Bool, value: UInt16) {
        if isByte {
            let b = UInt8(value & 0xFF)
            switch index {
            case 0: regs.al = b
            case 1: regs.cl = b
            case 2: regs.dl = b
            case 3: regs.bl = b
            case 4: regs.ah = b
            case 5: regs.ch = b
            case 6: regs.dh = b
            default: regs.bh = b
            }
            return
        }
        switch index {
        case 0: regs.ax = value
        case 1: regs.cx = value
        case 2: regs.dx = value
        case 3: regs.bx = value
        case 4: regs.sp = value
        case 5: regs.bp = value
        case 6: regs.si = value
        default: regs.di = value
        }
    }

    func readOperand(_ op: Operand, isByte: Bool) -> UInt16 {
        switch op {
        case .register(let idx): return readRegister(idx, isByte: isByte)
        case .memory(let addr, _): return isByte ? UInt16(readMem8(addr)) : readMem16(addr)
        }
    }

    func writeOperand(_ op: Operand, isByte: Bool, value: UInt16) {
        switch op {
        case .register(let idx): writeRegister(idx, isByte: isByte, value: value)
        case .memory(let addr, _):
            if isByte { writeMem8(addr, UInt8(value & 0xFF)) } else { writeMem16(addr, value) }
        }
    }

    /// Segment register by ModRM index: 0 ES, 1 CS, 2 SS, 3 DS, 4 FS, 5 GS. Indexes 6 and 7 do not
    /// exist; callers reject them before getting here. (Masking the index with `& 3`, as this code once
    /// did, turned `mov fs, ax` into a silent write to ES.)
    func segmentRegister(_ index: Int) -> UInt16 {
        switch index {
        case 0: return regs.es
        case 1: return regs.cs
        case 2: return regs.ss
        case 3: return regs.ds
        case 4: return regs.fs
        default: return regs.gs
        }
    }
    func setSegmentRegister(_ index: Int, _ value: UInt16) {
        switch index {
        case 0: regs.es = value
        case 1: regs.cs = value
        case 2: regs.ss = value
        case 3: regs.ds = value
        case 4: regs.fs = value
        default: regs.gs = value
        }
    }

    // MARK: - Flag arithmetic
    //
    // Derived from first principles rather than transcribed, and checked
    // against worked examples:
    //   ADD 0x7F+0x01 (8-bit): result 0x80, OF must be true (127+1 signed-
    //     overflows to -128). (a^result)&(b^result)&signBit:
    //     (0x7F^0x80)&(0x01^0x80) = 0xFF & 0x81 = 0x81; &0x80 = 0x80 ≠ 0. ✓.
    //   SUB 0x80-0x01 (8-bit): result 0x7F, OF must be true (-128-1
    //     overflows to +127). (a^b)&(a^result)&signBit:
    //     (0x80^0x01)&(0x80^0x7F) = 0x81&0xFF = 0x81; &0x80 ≠ 0. ✓.
    //   SUB 0x01-0x02: CF must be true (borrow). a<b → 1<2 → true. ✓.

    /// Sets SF, ZF and PF from an 8-bit result — what the BCD adjust
    /// instructions (DAA/DAS/AAM/AAD) do with their AL result.
    func setSZP(_ value: UInt8) {
        regs.sf = (value & 0x80) != 0
        regs.zf = value == 0
        regs.pf = parity(value)
    }

    func parity(_ byte: UInt8) -> Bool {
        byte.nonzeroBitCount % 2 == 0
    }

    /// `a + b + carryIn`. `carryIn` (0 or 1) is passed separately instead of
    /// being folded into `b`: folding changes `b`'s sign bit and low nibble
    /// whenever b is 0x7F/0x7FFF or ends in 0xF, which made OF and AF wrong for
    /// ADC (found by comparing against a real x86 core — see Tools/).
    @discardableResult
    func applyAdd(_ a: UInt32, _ b: UInt32, carryIn: UInt32 = 0, isByte: Bool) -> UInt16 {
        let mask: UInt32 = isByte ? 0xFF : 0xFFFF
        let signBit: UInt32 = isByte ? 0x80 : 0x8000
        let sum = a + b + carryIn
        let result = sum & mask
        regs.cf = sum > mask
        regs.zf = result == 0
        regs.sf = (result & signBit) != 0
        regs.of = (((a ^ result) & (b ^ result)) & signBit) != 0
        regs.af = ((a & 0xF) + (b & 0xF) + carryIn) > 0xF
        regs.pf = parity(UInt8(result & 0xFF))
        return UInt16(result)
    }

    /// `a - b - borrowIn`, same reasoning as `applyAdd` for SBB.
    @discardableResult
    func applySub(_ a: UInt32, _ b: UInt32, borrowIn: UInt32 = 0, isByte: Bool) -> UInt16 {
        let mask: UInt32 = isByte ? 0xFF : 0xFFFF
        let signBit: UInt32 = isByte ? 0x80 : 0x8000
        let result = (a &- b &- borrowIn) & mask
        regs.cf = a < b + borrowIn
        regs.zf = result == 0
        regs.sf = (result & signBit) != 0
        regs.of = (((a ^ b) & (a ^ result)) & signBit) != 0
        regs.af = (a & 0xF) < ((b & 0xF) + borrowIn)
        regs.pf = parity(UInt8(result & 0xFF))
        return UInt16(result)
    }

    @discardableResult
    func applyLogic(_ result: UInt32, isByte: Bool) -> UInt16 {
        let mask: UInt32 = isByte ? 0xFF : 0xFFFF
        let signBit: UInt32 = isByte ? 0x80 : 0x8000
        let r = result & mask
        regs.cf = false
        regs.of = false
        regs.zf = r == 0
        regs.sf = (r & signBit) != 0
        regs.pf = parity(UInt8(r & 0xFF))
        return UInt16(r)
    }

    func stepDirection() -> UInt16 {
        regs.directionFlag ? UInt16(bitPattern: -1) : 1
    }

    func currentAddressString() -> String {
        String(format: "%04X:%04X", regs.cs, regs.ip)
    }

    private func recordTraceEntry() {
        let addr = physicalAddress(segment: regs.cs, offset: regs.ip)
        traceRing[traceNext] = TraceRecord(cs: regs.cs, ip: regs.ip,
                                           b0: readMem8(addr), b1: readMem8(addr + 1),
                                           b2: readMem8(addr + 2), b3: readMem8(addr + 3))
        traceNext = (traceNext + 1) % X86CPU.traceCapacity
        if traceCount < X86CPU.traceCapacity { traceCount += 1 }
    }

    /// Opcodes that can jump back to their own first byte. Only these are
    /// checked for the endless-loop stop, so ordinary instructions pay nothing.
    private static func canJumpToItself(_ opcode: UInt8) -> Bool {
        switch opcode {
        case 0xEB, 0xE9, 0xEA, 0xE3, 0x70...0x7F, 0x0F: return true // 0x0F: Jcc near (0F 8x)
        default: return false
        }
    }

    func stop(_ reason: X86StopReason) {
        guard !stopReason.isStopped else { return } // first stop reason wins
        stopReason = reason
    }

    // MARK: - Fetch/execute loop

    /// Executes exactly one instruction, including any prefix bytes
    /// ahead of it. No-op once `stopReason` is anything but `.running`.
    func step() {
        guard !stopReason.isStopped else { return }
        // A guest blocked in INT 16h re-executes the same INT every step until a
        // key arrives; logging and counting those retries would flood the trace
        // and inflate the instruction count.
        if !isWaitingForKey { recordTraceEntry() }

        // Where the instruction starts — prefix bytes included, like the trace entry above. Stop reasons
        // report this address.
        lastInstructionCS = regs.cs
        lastInstructionIP = regs.ip

        var segmentOverride: UInt16?
        var repPrefix: UInt8?
        operandSize32 = false
        addressSize32 = false

        prefixLoop: while true {
            let probe = readMem8(physicalAddress(segment: regs.cs, offset: regs.ip))
            switch probe {
            case 0x26: segmentOverride = regs.es; regs.ip = regs.ip &+ 1
            case 0x2E: segmentOverride = regs.cs; regs.ip = regs.ip &+ 1
            case 0x36: segmentOverride = regs.ss; regs.ip = regs.ip &+ 1
            case 0x3E: segmentOverride = regs.ds; regs.ip = regs.ip &+ 1
            case 0x64: segmentOverride = regs.fs; regs.ip = regs.ip &+ 1
            case 0x65: segmentOverride = regs.gs; regs.ip = regs.ip &+ 1
            case 0x66: operandSize32 = true; regs.ip = regs.ip &+ 1
            case 0x67: addressSize32 = true; regs.ip = regs.ip &+ 1
            case 0xF2, 0xF3: repPrefix = probe; regs.ip = regs.ip &+ 1
            case 0xF0: regs.ip = regs.ip &+ 1 // LOCK — accepted, meaningless on a single-core interpreter
            default: break prefixLoop
            }
        }

        let opcodeIP = regs.ip // the opcode byte itself: where a jump-to-self lands
        let opcode = fetch8()
        execute(opcode: opcode, segmentOverride: segmentOverride, repPrefix: repPrefix)

        if !stopReason.isStopped && !isWaitingForKey {
            instructionsExecuted += 1
            // BIOS tick counter (0040:006C): advances once per 16384 instructions
            // (~18 Hz at the typical pace) so polling loops see time pass.
            if instructionsExecuted & 0x3FFF == 0 { advanceBIOSTickCount() }
            if regs.ip == opcodeIP && regs.cs == lastInstructionCS
                && X86CPU.canJumpToItself(opcode) {
                stop(.infiniteLoop(atAddress: lastInstructionAddress))
            }
        }
    }
}
