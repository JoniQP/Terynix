import Foundation

// MARK: - 32-bit operands and addresses in real mode (the 0x66 and 0x67 prefixes)
//
// In 16-bit real mode the default operand size is 16 bits; a 0x66 prefix switches that one instruction
// to 32 bits (EAX…EDI, 32-bit immediates, 4-byte stack slots), and a 0x67 prefix switches its memory
// operand to 32-bit addressing (32-bit registers, optional SIB byte). 386-era bootloaders — ISOLINUX
// above all — are written this way throughout.
//
// This file holds the 32-bit forms as a separate executor so that the verified 16-bit code is untouched:
// `execute` routes an instruction here only when it carries a 0x66 prefix AND the opcode is one the
// prefix actually changes (`isOperandSizeSensitive`). Anything sensitive that is not implemented here is
// reported (`.unsupportedPrefixedOpcode`), never run as its 16-bit self.
//
// The flag arithmetic is checked against a real x86 core — see Tools/ and
// VirtualPCTests/X86GoldenVectorTests.swift.

extension X86CPU {

    // MARK: - 32-bit registers, memory and stack

    func readRegister32(_ index: Int) -> UInt32 {
        switch index {
        case 0: return regs.eax
        case 1: return regs.ecx
        case 2: return regs.edx
        case 3: return regs.ebx
        case 4: return regs.esp
        case 5: return regs.ebp
        case 6: return regs.esi
        default: return regs.edi
        }
    }

    func writeRegister32(_ index: Int, _ value: UInt32) {
        switch index {
        case 0: regs.eax = value
        case 1: regs.ecx = value
        case 2: regs.edx = value
        case 3: regs.ebx = value
        case 4: regs.esp = value
        case 5: regs.ebp = value
        case 6: regs.esi = value
        default: regs.edi = value
        }
    }

    func readMem32(_ address: Int) -> UInt32 {
        UInt32(readMem16(address)) | (UInt32(readMem16(address + 2)) << 16)
    }

    func writeMem32(_ address: Int, _ value: UInt32) {
        writeMem16(address, UInt16(truncatingIfNeeded: value))
        writeMem16(address + 2, UInt16(truncatingIfNeeded: value >> 16))
    }

    func fetch32() -> UInt32 {
        let low = UInt32(fetch16())
        let high = UInt32(fetch16())
        return low | (high << 16)
    }

    func readOperand32(_ operand: Operand) -> UInt32 {
        switch operand {
        case .register(let index): return readRegister32(index)
        case .memory(let address, _): return readMem32(address)
        }
    }

    func writeOperand32(_ operand: Operand, _ value: UInt32) {
        switch operand {
        case .register(let index): writeRegister32(index, value)
        case .memory(let address, _): writeMem32(address, value)
        }
    }

    /// The stack is 16-bit in real mode (SS has no "big" bit), so a 4-byte push moves SP, not ESP.
    func pushDWord(_ value: UInt32) {
        regs.sp = regs.sp &- 4
        writeMem32(physicalAddress(segment: regs.ss, offset: regs.sp), value)
    }

    func popDWord() -> UInt32 {
        let value = readMem32(physicalAddress(segment: regs.ss, offset: regs.sp))
        regs.sp = regs.sp &+ 4
        return value
    }

    // MARK: - 32-bit addressing (0x67): ModRM with 32-bit registers and an optional SIB byte

    /// Decodes the memory operand of a ModRM byte under 32-bit addressing. The effective offset must still
    /// fit the 64 KB real-mode segment limit (real hardware faults otherwise); an offset beyond it stops the
    /// run, unless the instruction is LEA, which does not access memory.
    func decodeMemoryOperand32(mod: UInt8, rmField: Int, segmentOverride: UInt16?) -> Operand {
        var usesStackSegment = false
        var effective: UInt32

        if rmField == 4 {
            let sib = fetch8()
            let scale = UInt32(1) << UInt32((sib >> 6) & 0x3)
            let indexField = Int((sib >> 3) & 0x7)
            let baseField = Int(sib & 0x7)
            var indexValue: UInt32 = 0
            if indexField != 4 { // index field 100b means "no index"
                indexValue = readRegister32(indexField)
            }
            let baseValue: UInt32
            if baseField == 5 && mod == 0 {
                baseValue = fetch32() // no base register: a 32-bit displacement follows the SIB byte
            } else {
                baseValue = readRegister32(baseField)
                if baseField == 4 || baseField == 5 { usesStackSegment = true }
            }
            effective = baseValue &+ (indexValue &* scale)
        } else if rmField == 5 && mod == 0 {
            effective = fetch32() // direct 32-bit address
        } else {
            effective = readRegister32(rmField)
            if rmField == 5 { usesStackSegment = true }
        }

        if mod == 1 {
            effective = effective &+ UInt32(bitPattern: Int32(fetchSigned8()))
        } else if mod == 2 {
            effective = effective &+ fetch32()
        }

        lastEffectiveOffset = effective
        if effective > 0xFFFF && !permitOversizedEffectiveAddress {
            stop(.segmentLimitExceeded(offset: effective, atAddress: lastInstructionAddress))
            return .memory(address: -1, offset: 0) // out of range: reads give 0, writes are dropped
        }
        let low = UInt16(truncatingIfNeeded: effective)
        let segment = segmentOverride ?? (usesStackSegment ? regs.ss : regs.ds)
        return .memory(address: physicalAddress(segment: segment, offset: low), offset: low)
    }

    /// With a 0x67 prefix: LOOP/LOOPE/LOOPNE count in ECX and JECXZ tests ECX. The string instructions,
    /// XLAT and the direct-offset MOVs would use ESI/EDI/EBX/a 32-bit offset — reported, not guessed.
    /// Returns true when the opcode was handled (or the run was stopped).
    func executeAddressSizeForm(opcode: UInt8) -> Bool {
        switch opcode {
        case 0xE0, 0xE1, 0xE2:
            let displacement = fetchSigned8()
            regs.ecx = regs.ecx &- 1
            var taken = regs.ecx != 0
            if opcode == 0xE1 { taken = taken && regs.zf }
            if opcode == 0xE0 { taken = taken && !regs.zf }
            if taken { regs.ip = regs.ip &+ UInt16(bitPattern: Int16(displacement)) }
            return true
        case 0xE3:
            let displacement = fetchSigned8()
            if regs.ecx == 0 { regs.ip = regs.ip &+ UInt16(bitPattern: Int16(displacement)) }
            return true
        case 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0xAA, 0xAB, 0xAC, 0xAD, 0xAE, 0xAF,
             0xD7, 0x6C, 0x6D, 0x6E, 0x6F:
            stop(.unsupportedPrefixedOpcode(opcode, atAddress: lastInstructionAddress))
            return true
        default:
            return false
        }
    }

    // MARK: - 32-bit flag arithmetic

    @discardableResult
    func applyAdd32(_ a: UInt32, _ b: UInt32, carryIn: UInt64 = 0) -> UInt32 {
        let sum = UInt64(a) + UInt64(b) + carryIn
        let result = UInt32(truncatingIfNeeded: sum)
        regs.cf = sum > 0xFFFF_FFFF
        regs.zf = result == 0
        regs.sf = (result & 0x8000_0000) != 0
        regs.of = (((a ^ result) & (b ^ result)) & 0x8000_0000) != 0
        regs.af = (UInt64(a & 0xF) + UInt64(b & 0xF) + carryIn) > 0xF
        regs.pf = parity(UInt8(result & 0xFF))
        return result
    }

    @discardableResult
    func applySub32(_ a: UInt32, _ b: UInt32, borrowIn: UInt64 = 0) -> UInt32 {
        let result = a &- b &- UInt32(borrowIn)
        regs.cf = UInt64(a) < (UInt64(b) + borrowIn)
        regs.zf = result == 0
        regs.sf = (result & 0x8000_0000) != 0
        regs.of = (((a ^ b) & (a ^ result)) & 0x8000_0000) != 0
        regs.af = UInt64(a & 0xF) < (UInt64(b & 0xF) + borrowIn)
        regs.pf = parity(UInt8(result & 0xFF))
        return result
    }

    @discardableResult
    func applyLogic32(_ result: UInt32) -> UInt32 {
        regs.cf = false
        regs.of = false
        regs.zf = result == 0
        regs.sf = (result & 0x8000_0000) != 0
        regs.pf = parity(UInt8(result & 0xFF))
        return result
    }

    func performArithGroup32(_ op: ArithGroupOp, _ a: UInt32, _ b: UInt32) -> UInt32 {
        switch op {
        case .add: return applyAdd32(a, b)
        case .or: return applyLogic32(a | b)
        case .adc: return applyAdd32(a, b, carryIn: regs.cf ? 1 : 0)
        case .sbb: return applySub32(a, b, borrowIn: regs.cf ? 1 : 0)
        case .and: return applyLogic32(a & b)
        case .sub: return applySub32(a, b)
        case .xor: return applyLogic32(a ^ b)
        case .cmp: return applySub32(a, b)
        }
    }

    /// ROL/ROR/RCL/RCR (group 0-3). Same rules as the 16-bit version: only CF — and OF for single-bit
    /// rotates — change; ZF/SF/PF/AF stay untouched.
    func performRotate32(group: Int, value: UInt32, amount: UInt8) -> UInt32 {
        guard amount > 0 else { return value }
        var v = value
        var cf = regs.cf
        for _ in 0..<amount {
            switch group {
            case 0: // ROL
                let top = (v & 0x8000_0000) != 0
                v = (v << 1) | (top ? 1 : 0)
                cf = top
            case 1: // ROR
                let bottom = (v & 1) != 0
                v = (v >> 1) | (bottom ? 0x8000_0000 : 0)
                cf = bottom
            case 2: // RCL
                let newCF = (v & 0x8000_0000) != 0
                v = (v << 1) | (cf ? 1 : 0)
                cf = newCF
            default: // 3: RCR
                let newCF = (v & 1) != 0
                v = (v >> 1) | (cf ? 0x8000_0000 : 0)
                cf = newCF
            }
        }
        regs.cf = cf
        if amount == 1 {
            if group == 0 || group == 2 {
                regs.of = ((v & 0x8000_0000) != 0) != cf
            } else {
                regs.of = ((v & 0x8000_0000) != 0) != ((v & 0x4000_0000) != 0)
            }
        }
        return v
    }

    /// SHL/SAL/SHR/SAR (groups 4-7). OF is defined only for single-bit shifts.
    func performShift32(group: Int, value: UInt32, amount: UInt8) -> UInt32 {
        guard amount > 0 else { return value }
        var v = value
        var cf = regs.cf
        switch group {
        case 4, 6: // SHL / SAL
            for _ in 0..<amount {
                cf = (v & 0x8000_0000) != 0
                v = v << 1
            }
        case 5: // SHR
            for _ in 0..<amount {
                cf = (v & 1) != 0
                v = v >> 1
            }
        default: // 7: SAR
            let signSet = (value & 0x8000_0000) != 0
            for _ in 0..<amount {
                cf = (v & 1) != 0
                v = v >> 1
                if signSet { v |= 0x8000_0000 }
            }
        }
        regs.cf = cf
        regs.zf = v == 0
        regs.sf = (v & 0x8000_0000) != 0
        regs.pf = parity(UInt8(v & 0xFF))
        if amount == 1 {
            switch group {
            case 4, 6: regs.of = ((v & 0x8000_0000) != 0) != cf
            case 5: regs.of = (value & 0x8000_0000) != 0
            default: regs.of = false
            }
        }
        return v
    }

    // MARK: - 32-bit multiply and divide (EDX:EAX)

    func performMul32(_ value: UInt32) {
        let product = UInt64(regs.eax) * UInt64(value)
        regs.eax = UInt32(truncatingIfNeeded: product)
        regs.edx = UInt32(truncatingIfNeeded: product >> 32)
        let highIsZero = regs.edx == 0
        regs.cf = !highIsZero
        regs.of = !highIsZero
    }

    func performImul32(_ value: UInt32) {
        let product = Int64(Int32(bitPattern: regs.eax)) * Int64(Int32(bitPattern: value))
        regs.eax = UInt32(truncatingIfNeeded: product)
        regs.edx = UInt32(truncatingIfNeeded: product >> 32)
        let fits = product >= Int64(Int32.min) && product <= Int64(Int32.max)
        regs.cf = !fits
        regs.of = !fits
    }

    /// Division by zero and a quotient too large for EAX both raise the divide error (#DE).
    func performDiv32(_ value: UInt32) {
        guard value != 0 else {
            stop(.divideError(atAddress: lastInstructionAddress)); return
        }
        let dividend = (UInt64(regs.edx) << 32) | UInt64(regs.eax)
        let quotient = dividend / UInt64(value)
        guard quotient <= 0xFFFF_FFFF else {
            stop(.divideError(atAddress: lastInstructionAddress)); return
        }
        regs.eax = UInt32(truncatingIfNeeded: quotient)
        regs.edx = UInt32(truncatingIfNeeded: dividend % UInt64(value))
    }

    /// The one signed division that overflows even Int64 (Int64.min / -1) is caught by
    /// `dividedReportingOverflow`; a quotient outside Int32 raises the divide error, as on hardware.
    func performIdiv32(_ value: UInt32) {
        guard value != 0 else {
            stop(.divideError(atAddress: lastInstructionAddress)); return
        }
        let dividend = Int64(bitPattern: (UInt64(regs.edx) << 32) | UInt64(regs.eax))
        let divisor = Int64(Int32(bitPattern: value))
        let (quotient, overflow) = dividend.dividedReportingOverflow(by: divisor)
        guard !overflow, quotient >= Int64(Int32.min), quotient <= Int64(Int32.max) else {
            stop(.divideError(atAddress: lastInstructionAddress)); return
        }
        let remainder = dividend % divisor
        regs.eax = UInt32(bitPattern: Int32(truncatingIfNeeded: quotient))
        regs.edx = UInt32(bitPattern: Int32(truncatingIfNeeded: remainder))
    }

    // MARK: - Which opcodes a 0x66 prefix changes

    /// True for opcodes whose behavior depends on the operand size. For every other opcode (byte
    /// operations, jumps, INT, ...) the prefix has no effect and the ordinary 16-bit code runs.
    func isOperandSizeSensitive(_ opcode: UInt8) -> Bool {
        let low3 = opcode & 0x07
        if opcode < 0x40 && low3 <= 5 {
            return low3 == 1 || low3 == 3 || low3 == 5 // the word/dword forms of ADD…CMP
        }
        switch opcode {
        case 0x06, 0x07, 0x0E, 0x16, 0x17, 0x1E, 0x1F: return true // PUSH/POP segment
        case 0x40...0x61: return true                              // INC/DEC/PUSH/POP r, PUSHA/POPA
        case 0x68...0x6B: return true                              // PUSH imm, IMUL r, r/m, imm
        case 0x81, 0x83, 0x85, 0x87, 0x89, 0x8B, 0x8C, 0x8D, 0x8F: return true
        case 0x91...0x9A: return true                              // XCHG AX,r / CWDE / CDQ / far CALL
        case 0x9C, 0x9D: return true                               // PUSHF / POPF
        case 0xA1, 0xA3, 0xA5, 0xA7, 0xA9, 0xAB, 0xAD, 0xAF: return true
        case 0xB8...0xBF: return true                              // MOV r, imm
        case 0xC1, 0xC2, 0xC3, 0xC4, 0xC5, 0xC7, 0xC8, 0xC9, 0xCA, 0xCB, 0xCF: return true
        case 0xD1, 0xD3: return true
        case 0xE5, 0xE7, 0xE8, 0xE9, 0xEA, 0xED, 0xEF: return true
        case 0xF7, 0xFF: return true
        default: return false
        }
    }

    // MARK: - The 32-bit forms

    /// Executes one 0x66-prefixed instruction. Returns false if this opcode has no 32-bit form here (the
    /// caller then stops the run with `.unsupportedPrefixedOpcode`).
    func execute32(opcode: UInt8, segmentOverride: UInt16?, repPrefix: UInt8?) -> Bool {
        // ADD/OR/ADC/SBB/AND/SUB/XOR/CMP: r/m32,r32 (form 1), r32,r/m32 (form 3), EAX,imm32 (form 5)
        if opcode < 0x40 && (opcode & 0x07) <= 5,
           let index = arithGroupIndex(forBlockBase: opcode & 0xF8),
           let group = ArithGroupOp(rawValue: index) {
            switch opcode & 0x07 {
            case 1:
                let (reg, rm) = decodeModRM(segmentOverride: segmentOverride)
                let result = performArithGroup32(group, readOperand32(rm), readRegister32(reg))
                if group != .cmp { writeOperand32(rm, result) }
            case 3:
                let (reg, rm) = decodeModRM(segmentOverride: segmentOverride)
                let result = performArithGroup32(group, readRegister32(reg), readOperand32(rm))
                if group != .cmp { writeRegister32(reg, result) }
            case 5:
                let immediate = fetch32()
                let result = performArithGroup32(group, regs.eax, immediate)
                if group != .cmp { regs.eax = result }
            default:
                return false
            }
            return true
        }

        switch opcode {

        // PUSH/POP of a segment register: a 4-byte slot, the selector zero-extended
        case 0x06: pushDWord(UInt32(regs.es))
        case 0x0E: pushDWord(UInt32(regs.cs))
        case 0x16: pushDWord(UInt32(regs.ss))
        case 0x1E: pushDWord(UInt32(regs.ds))
        case 0x07: regs.es = UInt16(truncatingIfNeeded: popDWord())
        case 0x17: regs.ss = UInt16(truncatingIfNeeded: popDWord())
        case 0x1F: regs.ds = UInt16(truncatingIfNeeded: popDWord())

        // INC/DEC r32 (CF is preserved)
        case 0x40...0x47:
            let index = Int(opcode - 0x40)
            let savedCF = regs.cf
            writeRegister32(index, applyAdd32(readRegister32(index), 1))
            regs.cf = savedCF
        case 0x48...0x4F:
            let index = Int(opcode - 0x48)
            let savedCF = regs.cf
            writeRegister32(index, applySub32(readRegister32(index), 1))
            regs.cf = savedCF

        // PUSH/POP r32, PUSHAD/POPAD
        case 0x50...0x57:
            pushDWord(readRegister32(Int(opcode - 0x50)))
        case 0x58...0x5F:
            writeRegister32(Int(opcode - 0x58), popDWord())
        case 0x60:
            let originalESP = regs.esp
            pushDWord(regs.eax)
            pushDWord(regs.ecx)
            pushDWord(regs.edx)
            pushDWord(regs.ebx)
            pushDWord(originalESP)
            pushDWord(regs.ebp)
            pushDWord(regs.esi)
            pushDWord(regs.edi)
        case 0x61:
            regs.edi = popDWord()
            regs.esi = popDWord()
            regs.ebp = popDWord()
            _ = popDWord() // the stacked ESP image is discarded, never reloaded
            regs.ebx = popDWord()
            regs.edx = popDWord()
            regs.ecx = popDWord()
            regs.eax = popDWord()

        // PUSH imm32 / imm8 (sign-extended to 32 bits)
        case 0x68: pushDWord(fetch32())
        case 0x6A: pushDWord(UInt32(bitPattern: Int32(fetchSigned8())))

        // IMUL r32, r/m32, imm32 (0x69) / imm8 sign-extended (0x6B)
        case 0x69, 0x6B:
            let (reg, rm) = decodeModRM(segmentOverride: segmentOverride)
            let immediate: Int64 = (opcode == 0x69) ? Int64(Int32(bitPattern: fetch32())) : Int64(fetchSigned8())
            let source = Int64(Int32(bitPattern: readOperand32(rm)))
            let product = source * immediate // |product| <= 2^62, cannot overflow Int64
            writeRegister32(reg, UInt32(truncatingIfNeeded: product))
            let fits = product >= Int64(Int32.min) && product <= Int64(Int32.max)
            regs.cf = !fits
            regs.of = !fits

        // Immediate group on r/m32
        case 0x81, 0x83:
            let (regField, rm) = decodeModRM(segmentOverride: segmentOverride)
            guard let group = ArithGroupOp(rawValue: regField) else {
                stop(.unsupportedGroupOpcode(opcode, reg: UInt8(regField), atAddress: lastInstructionAddress)); return true
            }
            let immediate: UInt32 = (opcode == 0x81) ? fetch32() : UInt32(bitPattern: Int32(fetchSigned8()))
            let result = performArithGroup32(group, readOperand32(rm), immediate)
            if group != .cmp { writeOperand32(rm, result) }

        // TEST / XCHG / MOV
        case 0x85:
            let (reg, rm) = decodeModRM(segmentOverride: segmentOverride)
            applyLogic32(readOperand32(rm) & readRegister32(reg))
        case 0x87:
            let (reg, rm) = decodeModRM(segmentOverride: segmentOverride)
            let fromOperand = readOperand32(rm)
            let fromRegister = readRegister32(reg)
            writeOperand32(rm, fromRegister)
            writeRegister32(reg, fromOperand)
        case 0x89:
            let (reg, rm) = decodeModRM(segmentOverride: segmentOverride)
            writeOperand32(rm, readRegister32(reg))
        case 0x8B:
            let (reg, rm) = decodeModRM(segmentOverride: segmentOverride)
            writeRegister32(reg, readOperand32(rm))
        case 0x8C: // MOV r/m32, Sreg: a register gets the selector zero-extended, memory only 16 bits
            let (reg, rm) = decodeModRM(segmentOverride: segmentOverride)
            guard reg <= 5 else {
                stop(.unsupportedGroupOpcode(opcode, reg: UInt8(reg), atAddress: lastInstructionAddress)); return true
            }
            switch rm {
            case .register(let index): writeRegister32(index, UInt32(segmentRegister(reg)))
            case .memory(let address, _): writeMem16(address, segmentRegister(reg))
            }
        case 0x8D: // LEA r32, m: the full effective offset (zero-extended 16-bit one under 16-bit addressing)
            permitOversizedEffectiveAddress = true
            let (reg, rm) = decodeModRM(segmentOverride: segmentOverride)
            permitOversizedEffectiveAddress = false
            if case .memory = rm {
                writeRegister32(reg, lastEffectiveOffset)
            }
        case 0x8F: // POP r/m32
            let (regField, rm) = decodeModRM(segmentOverride: segmentOverride)
            guard regField == 0 else {
                stop(.unsupportedGroupOpcode(opcode, reg: UInt8(regField), atAddress: lastInstructionAddress)); return true
            }
            writeOperand32(rm, popDWord())

        // XCHG EAX, r32 / CWDE / CDQ
        case 0x91...0x97:
            let index = Int(opcode - 0x90)
            let other = readRegister32(index)
            writeRegister32(index, regs.eax)
            regs.eax = other
        case 0x98: regs.eax = UInt32(bitPattern: Int32(Int16(bitPattern: regs.ax)))
        case 0x99: regs.edx = (regs.eax & 0x8000_0000) != 0 ? 0xFFFF_FFFF : 0

        // PUSHFD / POPFD (the upper EFLAGS bits — VM, RF, … — do not exist in real mode here)
        case 0x9C: pushDWord(UInt32(regs.flagsWord))
        case 0x9D: regs.setFlagsWord(UInt16(truncatingIfNeeded: popDWord()))

        // MOV EAX,[moffs16] / MOV [moffs16],EAX
        case 0xA1:
            let offset = fetch16()
            regs.eax = readMem32(physicalAddress(segment: segmentOverride ?? regs.ds, offset: offset))
        case 0xA3:
            let offset = fetch16()
            writeMem32(physicalAddress(segment: segmentOverride ?? regs.ds, offset: offset), regs.eax)

        // String instructions with 4-byte elements (16-bit addressing: SI/DI/CX)
        case 0xA5:
            executeRepLoop(repPrefix: repPrefix, checkZF: false) {
                let src = self.physicalAddress(segment: segmentOverride ?? self.regs.ds, offset: self.regs.si)
                let dst = self.physicalAddress(segment: self.regs.es, offset: self.regs.di)
                self.writeMem32(dst, self.readMem32(src))
                let d = self.stepDirection() &* 4
                self.regs.si = self.regs.si &+ d
                self.regs.di = self.regs.di &+ d
            }
        case 0xA7:
            executeRepLoop(repPrefix: repPrefix, checkZF: true) {
                let src = self.physicalAddress(segment: segmentOverride ?? self.regs.ds, offset: self.regs.si)
                let dst = self.physicalAddress(segment: self.regs.es, offset: self.regs.di)
                self.applySub32(self.readMem32(src), self.readMem32(dst))
                let d = self.stepDirection() &* 4
                self.regs.si = self.regs.si &+ d
                self.regs.di = self.regs.di &+ d
            }
        case 0xA9:
            applyLogic32(regs.eax & fetch32())
        case 0xAB:
            executeRepLoop(repPrefix: repPrefix, checkZF: false) {
                let dst = self.physicalAddress(segment: self.regs.es, offset: self.regs.di)
                self.writeMem32(dst, self.regs.eax)
                self.regs.di = self.regs.di &+ (self.stepDirection() &* 4)
            }
        case 0xAD:
            executeRepLoop(repPrefix: repPrefix, checkZF: false) {
                let src = self.physicalAddress(segment: segmentOverride ?? self.regs.ds, offset: self.regs.si)
                self.regs.eax = self.readMem32(src)
                self.regs.si = self.regs.si &+ (self.stepDirection() &* 4)
            }
        case 0xAF:
            executeRepLoop(repPrefix: repPrefix, checkZF: true) {
                let addr = self.physicalAddress(segment: self.regs.es, offset: self.regs.di)
                self.applySub32(self.regs.eax, self.readMem32(addr))
                self.regs.di = self.regs.di &+ (self.stepDirection() &* 4)
            }

        // MOV r32, imm32
        case 0xB8...0xBF:
            writeRegister32(Int(opcode - 0xB8), fetch32())

        // Shifts and rotates on r/m32: by imm8, by 1, by CL
        case 0xC1, 0xD1, 0xD3:
            let (regField, rm) = decodeModRM(segmentOverride: segmentOverride)
            let amount: UInt8
            switch opcode {
            case 0xC1: amount = fetch8() & 0x1F // the immediate follows any displacement bytes
            case 0xD3: amount = regs.cl & 0x1F
            default: amount = 1
            }
            let value = readOperand32(rm)
            if regField < 4 {
                writeOperand32(rm, performRotate32(group: regField, value: value, amount: amount))
            } else {
                writeOperand32(rm, performShift32(group: regField, value: value, amount: amount))
            }

        // MOV r/m32, imm32
        case 0xC7:
            let (regField, rm) = decodeModRM(segmentOverride: segmentOverride)
            guard regField == 0 else {
                stop(.unsupportedGroupOpcode(opcode, reg: UInt8(regField), atAddress: lastInstructionAddress)); return true
            }
            writeOperand32(rm, fetch32())

        // LEAVE with a 32-bit frame pointer
        case 0xC9:
            regs.sp = regs.bp
            regs.ebp = popDWord()

        // TEST/NOT/NEG/MUL/IMUL/DIV/IDIV on r/m32
        case 0xF7:
            let (regField, rm) = decodeModRM(segmentOverride: segmentOverride)
            switch regField {
            case 0, 1:
                let immediate = fetch32()
                applyLogic32(readOperand32(rm) & immediate)
            case 2: writeOperand32(rm, ~readOperand32(rm))
            case 3: writeOperand32(rm, applySub32(0, readOperand32(rm)))
            case 4: performMul32(readOperand32(rm))
            case 5: performImul32(readOperand32(rm))
            case 6: performDiv32(readOperand32(rm))
            default: performIdiv32(readOperand32(rm))
            }

        // INC/DEC/PUSH r/m32. CALL/JMP with 32-bit targets have no 16-bit-segment meaning here.
        case 0xFF:
            let (regField, rm) = decodeModRM(segmentOverride: segmentOverride)
            switch regField {
            case 0:
                let savedCF = regs.cf
                writeOperand32(rm, applyAdd32(readOperand32(rm), 1))
                regs.cf = savedCF
            case 1:
                let savedCF = regs.cf
                writeOperand32(rm, applySub32(readOperand32(rm), 1))
                regs.cf = savedCF
            case 6:
                pushDWord(readOperand32(rm))
            default:
                return false
            }

        default:
            return false
        }
        return true
    }
}
