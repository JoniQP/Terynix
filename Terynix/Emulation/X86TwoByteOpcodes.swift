import Foundation

// MARK: - Two-byte (0x0F-prefixed) opcodes: the 386 additions real-mode loaders use
//
// 0x0F is the escape byte for everything added after the 8086/186. This file implements the part of that
// space that 386-era real-mode code actually reaches for — near conditional jumps, MOVZX/MOVSX, SETcc,
// CMOVcc, IMUL r,r/m, the BT family, BSF/BSR, SHLD/SHRD, PUSH/POP FS/GS, LFS/LGS/LSS, BSWAP, XADD and
// the multi-byte NOP — plus honest stops for what is out of reach:
//
//  * LGDT / LIDT / LMSW / MOV CR0 with PE set → `.protectedModeSwitch`. The guest is leaving real mode,
//    which this emulator does not provide: the furthest any boot can go, and everything before it ran.
//  * everything else → `.unsupportedTwoByteOpcode`, carrying the second opcode byte.
//
// The operand size follows the 0x66 prefix exactly as in the one-byte space (`operandSize32`).
// Flag and result behavior of the arithmetic-like instructions is checked against a real x86 core — see
// Tools/ and VirtualPCTests/X86GoldenVectorTests.swift.

extension X86CPU {

    func executeTwoByte(segmentOverride: UInt16?) {
        let second = fetch8()
        let wide = operandSize32

        switch second {

        // Jcc rel16 / rel32 — near conditional jumps
        case 0x80...0x8F:
            if wide {
                let displacement = Int(Int32(bitPattern: fetch32()))
                if evaluateCondition(second & 0x0F) {
                    let target = Int(regs.ip) + displacement
                    guard target >= 0 && target <= 0xFFFF else {
                        stop(.segmentLimitExceeded(offset: UInt32(truncatingIfNeeded: target),
                                                   atAddress: lastInstructionAddress))
                        return
                    }
                    regs.ip = UInt16(target)
                }
            } else {
                let displacement = Int16(bitPattern: fetch16())
                if evaluateCondition(second & 0x0F) {
                    regs.ip = regs.ip &+ UInt16(bitPattern: displacement)
                }
            }

        // SETcc r/m8
        case 0x90...0x9F:
            let (_, rm) = decodeModRM(segmentOverride: segmentOverride)
            writeOperand(rm, isByte: true, value: evaluateCondition(second & 0x0F) ? 1 : 0)

        // CMOVcc r, r/m — the source is read whether or not the condition holds
        case 0x40...0x4F:
            let (reg, rm) = decodeModRM(segmentOverride: segmentOverride)
            if wide {
                let source = readOperand32(rm)
                if evaluateCondition(second & 0x0F) { writeRegister32(reg, source) }
            } else {
                let source = readOperand(rm, isByte: false)
                if evaluateCondition(second & 0x0F) { writeRegister(reg, isByte: false, value: source) }
            }

        // MOVZX / MOVSX r, r/m8 and r, r/m16
        case 0xB6, 0xB7, 0xBE, 0xBF:
            let (reg, rm) = decodeModRM(segmentOverride: segmentOverride)
            let sourceIsByte = (second == 0xB6 || second == 0xBE)
            let raw = readOperand(rm, isByte: sourceIsByte)
            let extended: UInt32
            if second == 0xB6 || second == 0xB7 {
                extended = UInt32(raw)                                               // zero-extend
            } else if sourceIsByte {
                extended = UInt32(bitPattern: Int32(Int8(bitPattern: UInt8(truncatingIfNeeded: raw))))
            } else {
                extended = UInt32(bitPattern: Int32(Int16(bitPattern: raw)))        // sign-extend
            }
            if wide {
                writeRegister32(reg, extended)
            } else {
                writeRegister(reg, isByte: false, value: UInt16(truncatingIfNeeded: extended))
            }

        // IMUL r, r/m (two operands; result truncated to the operand size)
        case 0xAF:
            let (reg, rm) = decodeModRM(segmentOverride: segmentOverride)
            if wide {
                let product = Int64(Int32(bitPattern: readRegister32(reg))) * Int64(Int32(bitPattern: readOperand32(rm)))
                writeRegister32(reg, UInt32(truncatingIfNeeded: product))
                let fits = product >= Int64(Int32.min) && product <= Int64(Int32.max)
                regs.cf = !fits
                regs.of = !fits
            } else {
                let left = Int32(Int16(bitPattern: readRegister(reg, isByte: false)))
                let right = Int32(Int16(bitPattern: readOperand(rm, isByte: false)))
                let product = left * right
                writeRegister(reg, isByte: false, value: UInt16(truncatingIfNeeded: product))
                let fits = product >= -32768 && product <= 32767
                regs.cf = !fits
                regs.of = !fits
            }

        // BT / BTS / BTR / BTC r/m, r
        case 0xA3, 0xAB, 0xB3, 0xBB:
            let (reg, rm) = decodeModRM(segmentOverride: segmentOverride)
            let offset: Int
            if wide {
                offset = Int(Int32(bitPattern: readRegister32(reg)))
            } else {
                offset = Int(Int16(bitPattern: readRegister(reg, isByte: false)))
            }
            let operation: Int
            switch second {
            case 0xA3: operation = 0   // BT
            case 0xAB: operation = 1   // BTS
            case 0xB3: operation = 2   // BTR
            default: operation = 3     // BTC
            }
            performBitTest(operation: operation, rm: rm, bitOffset: offset, immediate: false, wide: wide)

        // BT / BTS / BTR / BTC r/m, imm8 (group 8: /4 /5 /6 /7)
        case 0xBA:
            let (regField, rm) = decodeModRM(segmentOverride: segmentOverride)
            guard regField >= 4 else {
                stop(.unsupportedTwoByteOpcode(second, atAddress: lastInstructionAddress)); return
            }
            let immediate = Int(fetch8())
            performBitTest(operation: regField - 4, rm: rm, bitOffset: immediate, immediate: true, wide: wide)

        // BSF / BSR: the destination is undefined for a zero source, so it is left alone; only ZF is set
        case 0xBC, 0xBD:
            let (reg, rm) = decodeModRM(segmentOverride: segmentOverride)
            let source: UInt32 = wide ? readOperand32(rm) : UInt32(readOperand(rm, isByte: false))
            if source == 0 {
                regs.zf = true
            } else {
                regs.zf = false
                let index = (second == 0xBC) ? source.trailingZeroBitCount : (31 - source.leadingZeroBitCount)
                if wide {
                    writeRegister32(reg, UInt32(index))
                } else {
                    writeRegister(reg, isByte: false, value: UInt16(index))
                }
            }

        // SHLD / SHRD r/m, r, imm8 | CL
        case 0xA4, 0xA5, 0xAC, 0xAD:
            let (reg, rm) = decodeModRM(segmentOverride: segmentOverride)
            let count: UInt8 = (second == 0xA4 || second == 0xAC) ? (fetch8() & 0x1F) : (regs.cl & 0x1F)
            performDoubleShift(opcode: second, left: second == 0xA4 || second == 0xA5, rm: rm,
                               sourceRegister: reg, count: count, wide: wide)

        // PUSH / POP FS and GS
        case 0xA0: if wide { pushDWord(UInt32(regs.fs)) } else { pushWord(regs.fs) }
        case 0xA8: if wide { pushDWord(UInt32(regs.gs)) } else { pushWord(regs.gs) }
        case 0xA1: if wide { regs.fs = UInt16(truncatingIfNeeded: popDWord()) } else { regs.fs = popWord() }
        case 0xA9: if wide { regs.gs = UInt16(truncatingIfNeeded: popDWord()) } else { regs.gs = popWord() }

        // LSS / LFS / LGS r, m16:16 (or m16:32 with a 32-bit operand size)
        case 0xB2, 0xB4, 0xB5:
            let (reg, rm) = decodeModRM(segmentOverride: segmentOverride)
            guard case .memory(let address, _) = rm else {
                stop(.unsupportedTwoByteOpcode(second, atAddress: lastInstructionAddress)); return
            }
            let newSegment: UInt16
            if wide {
                writeRegister32(reg, readMem32(address))
                newSegment = readMem16(address + 4)
            } else {
                writeRegister(reg, isByte: false, value: readMem16(address))
                newSegment = readMem16(address + 2)
            }
            switch second {
            case 0xB2: regs.ss = newSegment
            case 0xB4: regs.fs = newSegment
            default: regs.gs = newSegment
            }

        // BSWAP r32 (the 16-bit form is architecturally undefined, so it is reported)
        case 0xC8...0xCF:
            guard wide else {
                stop(.unsupportedTwoByteOpcode(second, atAddress: lastInstructionAddress)); return
            }
            let index = Int(second - 0xC8)
            writeRegister32(index, readRegister32(index).byteSwapped)

        // XADD r/m, r (word and dword forms; flags as for ADD)
        case 0xC1:
            let (reg, rm) = decodeModRM(segmentOverride: segmentOverride)
            if wide {
                let destination = readOperand32(rm)
                let source = readRegister32(reg)
                let sum = applyAdd32(destination, source)
                writeRegister32(reg, destination)
                writeOperand32(rm, sum)
            } else {
                let destination = readOperand(rm, isByte: false)
                let source = readRegister(reg, isByte: false)
                let sum = applyAdd(UInt32(destination), UInt32(source), isByte: false)
                writeRegister(reg, isByte: false, value: destination)
                writeOperand(rm, isByte: false, value: sum)
            }

        // NOP r/m (the multi-byte NOP assemblers use for alignment) and the reserved-NOP / prefetch hints:
        // the ModRM bytes are consumed, nothing happens
        case 0x18...0x1F:
            _ = decodeModRM(segmentOverride: segmentOverride)

        // Group 7: SMSW answers for a real-mode machine; LGDT / LIDT / LMSW leave real mode
        case 0x01:
            let (regField, rm) = decodeModRM(segmentOverride: segmentOverride)
            switch regField {
            case 4:
                writeOperand(rm, isByte: false, value: 0x0010) // PE clear, ET set
            case 2, 3, 6:
                stop(.protectedModeSwitch(atAddress: lastInstructionAddress))
            default:
                stop(.unsupportedTwoByteOpcode(second, atAddress: lastInstructionAddress))
            }

        // MOV r32, CR0 reads a real-mode machine's CR0; MOV CR0, r32 with PE set leaves real mode
        case 0x20, 0x22:
            let modrm = fetch8()
            let controlRegister = Int((modrm >> 3) & 0x7)
            let generalRegister = Int(modrm & 0x7)
            if second == 0x20 && controlRegister == 0 {
                writeRegister32(generalRegister, 0x0000_0010) // PE clear, ET set
            } else if second == 0x22 && controlRegister == 0 && (readRegister32(generalRegister) & 1) != 0 {
                stop(.protectedModeSwitch(atAddress: lastInstructionAddress))
            } else {
                stop(.unsupportedTwoByteOpcode(second, atAddress: lastInstructionAddress))
            }

        default:
            stop(.unsupportedTwoByteOpcode(second, atAddress: lastInstructionAddress))
        }
    }

    // MARK: - Helpers

    /// BT / BTS / BTR / BTC (operation 0...3). With a register bit offset and a memory operand the bit string
    /// extends beyond the operand: the address moves by whole operand-size units (arithmetic shift = floor
    /// division, so negative offsets reach backwards). With an immediate offset the address never moves and
    /// only the low bits of the offset count. CF receives the old bit; OF/SF/AF/PF are undefined.
    private func performBitTest(operation: Int, rm: Operand, bitOffset: Int, immediate: Bool, wide: Bool) {
        let width = wide ? 32 : 16
        let bitIndex = bitOffset & (width - 1)
        var address = 0
        var value: UInt32

        switch rm {
        case .register(let index):
            value = wide ? readRegister32(index) : UInt32(readRegister(index, isByte: false))
        case .memory(let base, _):
            address = base
            if !immediate {
                let units = bitOffset >> (wide ? 5 : 4)
                address = base + units * (wide ? 4 : 2)
            }
            value = wide ? readMem32(address) : UInt32(readMem16(address))
        }

        regs.cf = ((value >> UInt32(bitIndex)) & 1) != 0
        let bit = UInt32(1) << UInt32(bitIndex)
        switch operation {
        case 1: value |= bit
        case 2: value &= ~bit
        case 3: value ^= bit
        default: return // BT only tests
        }

        switch rm {
        case .register(let index):
            if wide {
                writeRegister32(index, value)
            } else {
                writeRegister(index, isByte: false, value: UInt16(truncatingIfNeeded: value))
            }
        case .memory:
            if wide {
                writeMem32(address, value)
            } else {
                writeMem16(address, UInt16(truncatingIfNeeded: value))
            }
        }
    }

    /// SHLD / SHRD: shifts the destination by `count`, filling from the source register. A zero count
    /// changes nothing. For a 16-bit operand a count of 16 or more is architecturally undefined, so the
    /// run stops instead of guessing. OF is defined only for a count of 1; AF is undefined.
    private func performDoubleShift(opcode: UInt8, left: Bool, rm: Operand, sourceRegister: Int, count: UInt8, wide: Bool) {
        guard count > 0 else { return }
        let width: UInt32 = wide ? 32 : 16
        let mask: UInt32 = wide ? 0xFFFF_FFFF : 0xFFFF
        let signBit: UInt32 = wide ? 0x8000_0000 : 0x8000
        if !wide && count >= 16 {
            stop(.unsupportedTwoByteOpcode(opcode, atAddress: lastInstructionAddress))
            return
        }
        let destination: UInt32 = wide ? readOperand32(rm) : UInt32(readOperand(rm, isByte: false))
        let source: UInt32 = wide ? readRegister32(sourceRegister) : UInt32(readRegister(sourceRegister, isByte: false))
        let n = UInt32(count)

        let result: UInt32
        let carry: Bool
        if left {
            result = ((destination << n) | (source >> (width - n))) & mask
            carry = ((destination >> (width - n)) & 1) != 0
        } else {
            result = ((destination >> n) | (source << (width - n))) & mask
            carry = ((destination >> (n - 1)) & 1) != 0
        }

        regs.cf = carry
        regs.zf = result == 0
        regs.sf = (result & signBit) != 0
        regs.pf = parity(UInt8(result & 0xFF))
        if count == 1 {
            regs.of = ((result ^ destination) & signBit) != 0
        }
        if wide {
            writeOperand32(rm, result)
        } else {
            writeOperand(rm, isByte: false, value: UInt16(truncatingIfNeeded: result))
        }
    }
}
