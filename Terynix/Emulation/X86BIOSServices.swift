import Foundation

/// One BIOS keyboard packet — the format `INT 16h` returns in AX: AH is
/// the scan code, AL is the ASCII value (0 for non-printing keys like
/// the arrows, which bootloader menus still read via the scan code).
struct KeyEvent: Sendable {
    let scanCode: UInt8
    let ascii: UInt8
}

/// Standard PC AT scan-code-set-1 values for the keys the session screen
/// offers — the ones a boot menu actually cares about (navigate, select,
/// cancel), not a full keyboard. Declared as static members on KeyEvent
/// itself (not a separate namespace) so call sites can use the `.enter`-
/// style shorthand, which only resolves against the expected type.
extension KeyEvent {
    static let upArrow = KeyEvent(scanCode: 0x48, ascii: 0x00)
    static let downArrow = KeyEvent(scanCode: 0x50, ascii: 0x00)
    static let leftArrow = KeyEvent(scanCode: 0x4B, ascii: 0x00)
    static let rightArrow = KeyEvent(scanCode: 0x4D, ascii: 0x00)
    static let enter = KeyEvent(scanCode: 0x1C, ascii: 0x0D)
    static let escape = KeyEvent(scanCode: 0x01, ascii: 0x1B)
    static let tab = KeyEvent(scanCode: 0x0F, ascii: 0x09)
    static let space = KeyEvent(scanCode: 0x39, ascii: 0x20)

    /// A typed character, for general input rather than the fixed keys
    /// above. Scan code is deliberately left at 0 rather than mapped to a
    /// specific physical key: real boot-time text input (a bootloader's
    /// command-line editor is the relevant case) reads the ASCII byte for
    /// printable characters and relies on the scan code only for
    /// non-printable/extended keys, which the dedicated buttons already
    /// cover correctly. Returns `nil` for characters with no ASCII
    /// representation rather than guessing at one.
    static func typed(_ character: Character) -> KeyEvent? {
        guard let ascii = character.asciiValue else { return nil }
        return KeyEvent(scanCode: 0, ascii: ascii)
    }
}

/// What the simulated BIOS knows about the device it booted from. The guest
/// sees it through DL on entry, `INT 13h AH=4Bh` (El Torito status) and
/// `INT 13h AH=48h` (drive parameters).
struct ElToritoBootInfo: Sendable {
    let imageLBA: UInt32
    /// The effective load segment (never 0 — a catalog value of 0 means 0x07C0).
    let loadSegment: UInt16
    /// The sector count field of the catalog's initial entry.
    let sectorCount: UInt16
}

struct BIOSBootInfo: Sendable {
    /// 0xE0 is the conventional number for the first CD-ROM; 0x80 the first hard disk.
    var bootDriveNumber: UInt8 = 0x80
    var elTorito: ElToritoBootInfo? = nil
}

/// Simulates just enough BIOS behavior for a real-mode bootloader to make
/// progress: disk reads via the LBA extensions (`INT 13h, AH=42h`) backed by
/// real reads against the attached ISO file, the drive-information calls
/// bootloaders make first (AH=41h/48h/4Bh), text output (`INT 10h`), memory
/// and equipment queries (`INT 11h/12h/15h`), keyboard input (`INT 16h`) fed
/// by the session screen's on-screen keys, and the tick counter (`INT 1Ah`).
/// Anything else is reported back to the CPU as unsupported — together with
/// the sub-function number, so a failed run says exactly what to build next.
final class X86BIOSServices {
    private let isoFileHandle: FileHandle?
    let sectorSizeBytes: Int
    let bootInfo: BIOSBootInfo
    /// Size of the attached image in sectors of `sectorSizeBytes` (0 if unknown).
    let totalSectors: UInt64
    private(set) var consoleOutput: String = ""
    private var keyQueue: [KeyEvent] = []

    /// - Parameters:
    ///   - isoFileURL: the real attached ISO disk reads are serviced from.
    ///   - sectorSizeBytes: 2048 for an El Torito boot (the ISO's native
    ///     CD sector size — the same convention `ISOBootInspector` uses
    ///     for the whole disc), or 512 for a hybrid-MBR boot, where the
    ///     image is treated as a raw block device with classic sectors.
    ///     See `BootSectorConvention`.
    ///   - bootInfo: boot drive number and El Torito details for the guest.
    init(isoFileURL: URL?, sectorSizeBytes: Int, bootInfo: BIOSBootInfo = BIOSBootInfo()) {
        let safeSectorSize = max(1, sectorSizeBytes)
        self.sectorSizeBytes = safeSectorSize
        self.bootInfo = bootInfo
        var handle: FileHandle?
        var total: UInt64 = 0
        if let url = isoFileURL, let opened = FileHandle(forReadingAtPath: url.path) {
            handle = opened
            if let end = try? opened.seekToEnd() {
                total = UInt64(end) / UInt64(safeSectorSize)
            }
        }
        self.isoFileHandle = handle
        self.totalSectors = total
    }

    deinit {
        try? isoFileHandle?.close()
    }

    func teletypeOutput(character: UInt8) {
        defer { trimConsoleIfNeeded() }
        switch character {
        case 0x0D:
            break // bare CR dropped for display; LF below is what breaks the line
        case 0x0A:
            consoleOutput.append("\n")
        case 0x20..<0x7F:
            consoleOutput.append(Character(Unicode.Scalar(character)))
        default:
            break // other control characters (bell, backspace, ...) dropped — text-only console
        }
    }

    /// A full-screen clear (set video mode, or scroll-window with AL=0 over the
    /// whole screen). The console is a plain scrolling log, so this empties it.
    func clearConsole() {
        consoleOutput = ""
    }

    private func trimConsoleIfNeeded() {
        let limit = 4000
        if consoleOutput.count > limit {
            consoleOutput.removeFirst(consoleOutput.count - limit)
        }
    }

    /// Called from the UI when the person taps an on-screen key.
    func pressKey(_ key: KeyEvent) {
        guard keyQueue.count < 16 else { return } // a human tapping buttons won't realistically fill this
        keyQueue.append(key)
    }

    /// `INT 16h, AH=01h` semantics: look at the next key without removing it.
    func peekKey() -> KeyEvent? {
        keyQueue.first
    }

    /// `INT 16h, AH=00h` semantics: actually consume the next key.
    @discardableResult
    func popKey() -> KeyEvent? {
        keyQueue.isEmpty ? nil : keyQueue.removeFirst()
    }

    enum DiskReadResult {
        case success(bytes: [UInt8])
        case failure
    }

    /// Reads `count` sectors starting at `lba`, straight from the real
    /// attached ISO file. A read that comes back short (past the end of the
    /// image) fails, as it would on a real drive — handing the guest stale
    /// memory under a "success" status would be worse than an honest error.
    func readSectors(lba: UInt32, count: Int) -> DiskReadResult {
        guard let handle = isoFileHandle, count > 0 else { return .failure }
        let wanted = count * sectorSizeBytes
        let offset = UInt64(lba) * UInt64(sectorSizeBytes)
        do {
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: wanted), data.count == wanted else { return .failure }
            return .success(bytes: Array(data))
        } catch {
            return .failure
        }
    }
}

extension X86CPU {

    // MARK: - Interrupt vector table, BIOS data area, ROM stubs

    /// The simulated BIOS "ROM" lives at F000:FF00 and up: one 4-byte stub per
    /// natively-implemented vector (`INT vv; IRET; NOP`). The interrupt vector
    /// table points at these stubs, so a guest can do what real code does —
    /// read the old vector, install its own handler, and chain to the old one
    /// with `pushf; call far [old]` — and still end up in the native service.
    static let biosStubSegment: UInt16 = 0xF000
    private static let biosStubBase: UInt16 = 0xFF00
    static let nativeBIOSVectors: [UInt8] = [0x10, 0x11, 0x12, 0x13, 0x15, 0x16, 0x1A]

    static func biosStubOffset(forVector vector: UInt8) -> UInt16 {
        biosStubBase &+ UInt16(vector) &* 4
    }

    /// Called once from `X86CPU.init`.
    func installBIOSArea() {
        for vector in X86CPU.nativeBIOSVectors {
            let stub = X86CPU.biosStubOffset(forVector: vector)
            let stubAddress = physicalAddress(segment: X86CPU.biosStubSegment, offset: stub)
            writeMem8(stubAddress, 0xCD)          // INT vector
            writeMem8(stubAddress + 1, vector)
            writeMem8(stubAddress + 2, 0xCF)      // IRET
            writeMem8(stubAddress + 3, 0x90)      // NOP (padding)
            writeMem16(Int(vector) * 4, stub)
            writeMem16(Int(vector) * 4 + 2, X86CPU.biosStubSegment)
        }
        // BIOS data area (0040:0000). Bootloaders read these directly, not just via INT.
        writeMem16(0x410, 0x0020)  // equipment word: 80x25 colour display, no floppy drive
        writeMem16(0x413, 639)     // conventional memory size in KB
        writeMem8(0x449, 0x03)     // current video mode: 80x25 colour text
        writeMem16(0x44A, 80)      // text columns
        writeMem16(0x460, 0x0607)  // cursor shape
        writeMem16(0x463, 0x03D4)  // CRT controller base port
        writeMem8(0x484, 24)       // text rows - 1
    }

    /// Advances the 18.2 Hz tick counter at 0040:006C. Called from `step()`.
    func advanceBIOSTickCount() {
        let ticks = (UInt32(readMem16(0x46C)) | (UInt32(readMem16(0x46E)) << 16)) &+ 1
        writeMem16(0x46C, UInt16(ticks & 0xFFFF))
        writeMem16(0x46E, UInt16(ticks >> 16))
    }

    // MARK: - INT dispatch

    /// Real-mode interrupt semantics: an interrupt the guest has hooked
    /// itself pushes FLAGS/CS/IP and jumps through the vector table; one
    /// that still points at our ROM stub is serviced natively, inline.
    func handleInterrupt(_ vector: UInt8) {
        let entryOffset = readMem16(Int(vector) * 4)
        let entrySegment = readMem16(Int(vector) * 4 + 2)
        let stubOffset = X86CPU.biosStubOffset(forVector: vector)
        let isNative = X86CPU.nativeBIOSVectors.contains(vector)
        let entryIsStub = isNative && entrySegment == X86CPU.biosStubSegment && entryOffset == stubOffset
        // A chained call (`pushf; call far [old vector]`) lands inside the stub, whose
        // own `INT vv` then arrives here with CS:IP inside that stub.
        var insideStub = false
        if isNative && regs.cs == X86CPU.biosStubSegment {
            let stubEnd = stubOffset &+ 4
            insideStub = regs.ip >= stubOffset && regs.ip < stubEnd
        }

        if entryIsStub || insideStub {
            dispatchNativeBIOS(vector)
        } else if entrySegment != 0 || entryOffset != 0 {
            pushWord(regs.flagsWord)
            pushWord(regs.cs)
            pushWord(regs.ip)
            regs.interruptsEnabled = false
            regs.cs = entrySegment
            regs.ip = entryOffset
        } else {
            stop(.unsupportedInterrupt(vector, ah: regs.ah, atAddress: lastInstructionAddress))
        }
    }

    private func dispatchNativeBIOS(_ vector: UInt8) {
        switch vector {
        case 0x10: handleVideoInterrupt()
        case 0x11: regs.ax = readMem16(0x410)   // equipment list
        case 0x12: regs.ax = readMem16(0x413)   // conventional memory size in KB
        case 0x13: handleDiskInterrupt()
        case 0x15: handleSystemServicesInterrupt()
        case 0x16: handleKeyboardInterrupt()
        case 0x1A: handleTimeInterrupt()
        default:
            stop(.unsupportedInterrupt(vector, ah: regs.ah, atAddress: lastInstructionAddress))
        }
    }

    // MARK: - INT 10h — video (a text-only, scrolling-log console)
    //
    // Cursor positioning, scrolling and attributes are accepted but not
    // rendered: the console is a linear log. Text therefore reads correctly,
    // while anything that relies on drawing at a position (menus built with
    // AH=02h + AH=09h, frames, colours) will come out as plain sequential text.

    private func handleVideoInterrupt() {
        switch regs.ah {
        case 0x00: // set video mode — clears the screen unless bit 7 of AL says not to
            writeMem8(0x449, regs.al & 0x7F)
            if (regs.al & 0x80) == 0 { biosServices.clearConsole() }
        case 0x01: // set cursor shape
            writeMem16(0x460, regs.cx)
        case 0x02: // set cursor position (kept in the BIOS data area so AH=03h reads it back)
            writeMem16(0x450 + Int(regs.bh & 0x07) * 2, regs.dx)
        case 0x03: // get cursor position and shape
            regs.dx = readMem16(0x450 + Int(regs.bh & 0x07) * 2)
            regs.cx = readMem16(0x460)
        case 0x05: // select active page — one page only
            break
        case 0x06, 0x07: // scroll window — a whole-screen clear (AL=0) empties the console
            let startsAtOrigin = regs.ch == 0 && regs.cl == 0
            let reachesLastCell = regs.dh >= 24 && regs.dl >= 79
            if regs.al == 0 && startsAtOrigin && reachesLastCell {
                biosServices.clearConsole()
            }
        case 0x08: // read character and attribute at the cursor — an empty cell
            regs.ax = 0x0720
        case 0x09, 0x0A: // write character CX times at the cursor (cursor does not advance)
            let repeatCount = min(Int(regs.cx), 2000)
            for _ in 0..<repeatCount {
                biosServices.teletypeOutput(character: regs.al)
            }
        case 0x0E: // teletype output
            biosServices.teletypeOutput(character: regs.al)
        case 0x0F: // get current video mode
            regs.al = readMem8(0x449)
            regs.ah = 80
            regs.bh = 0
        case 0x13: // write string at ES:BP, CX characters (AL bit 1: attribute byte follows each char)
            let stride = (regs.al & 0x02) != 0 ? 2 : 1
            let base = physicalAddress(segment: regs.es, offset: regs.bp)
            for i in 0..<Int(regs.cx) {
                biosServices.teletypeOutput(character: readMem8(base + i * stride))
            }
        default:
            stop(.unsupportedInterrupt(0x10, ah: regs.ah, atAddress: lastInstructionAddress))
        }
    }

    // MARK: - INT 13h — disk

    private func handleDiskInterrupt() {
        switch regs.ah {
        case 0x00, 0x01: // reset / status of last operation: always "no error"
            regs.ah = 0x00
            regs.cf = false
        case 0x41: // installation check for the LBA extensions
            if regs.bx == 0x55AA {
                regs.bx = 0xAA55
                regs.ah = 0x30 // extensions version 3.0
                regs.cx = 0x0001 // bit 0: extended disk access functions supported
                regs.cf = false
            } else {
                regs.cf = true
            }
        case 0x42:
            performExtendedRead()
        case 0x48:
            performGetDriveParameters()
        case 0x4B:
            performElToritoStatus()
        default:
            // CHS-style reads (e.g. AH=02h) aren't how a real BIOS presents
            // an emulated CD drive — real El Torito bootloaders check for
            // and use the LBA extensions above specifically because CHS
            // geometry doesn't apply to a CD. A clean BIOS-style error
            // here is the honest, realistic response, not a gap to hide.
            regs.cf = true
            regs.ah = 0x01
        }
    }

    /// `INT 13h, AH=42h`: reads the Disk Address Packet pointed to by
    /// DS:SI (size@0, reserved@1, sector count@2-3, buffer offset@4-5,
    /// buffer segment@6-7, 64-bit LBA@8-15 — only the low 32 bits of the
    /// LBA are used here, more than enough for any realistic ISO size),
    /// and copies the real sectors it names into memory at that buffer.
    private func performExtendedRead() {
        let dap = physicalAddress(segment: regs.ds, offset: regs.si)
        let sectorCount = Int(readMem16(dap + 2))
        let bufferOffset = readMem16(dap + 4)
        let bufferSegment = readMem16(dap + 6)
        let lba = UInt32(readMem16(dap + 8)) | (UInt32(readMem16(dap + 10)) << 16)

        switch biosServices.readSectors(lba: lba, count: sectorCount) {
        case .success(let bytes):
            loadBytes(bytes, atPhysicalAddress: physicalAddress(segment: bufferSegment, offset: bufferOffset))
            regs.cf = false
            regs.ah = 0x00
        case .failure:
            regs.cf = true
            regs.ah = 0x04 // "sector not found"-style error
        }
    }

    /// `INT 13h, AH=48h`: extended drive parameters into the buffer at DS:SI.
    /// Bootloaders call this to learn the sector size (offset 0x18) and the
    /// total size (offset 0x10). CHS geometry is reported as invalid (flags = 0).
    private func performGetDriveParameters() {
        let buffer = physicalAddress(segment: regs.ds, offset: regs.si)
        guard readMem16(buffer) >= 0x1A else {
            regs.cf = true
            regs.ah = 0x01
            return
        }
        let total = biosServices.totalSectors
        writeMem16(buffer + 0x00, 0x001A)   // size of the result
        writeMem16(buffer + 0x02, 0x0000)   // information flags: CHS fields not valid
        for i in 4..<0x10 { writeMem8(buffer + i, 0) } // cylinders / heads / sectors per track
        writeMem16(buffer + 0x10, UInt16(truncatingIfNeeded: total))
        writeMem16(buffer + 0x12, UInt16(truncatingIfNeeded: total >> 16))
        writeMem16(buffer + 0x14, UInt16(truncatingIfNeeded: total >> 32))
        writeMem16(buffer + 0x16, UInt16(truncatingIfNeeded: total >> 48))
        writeMem16(buffer + 0x18, UInt16(truncatingIfNeeded: biosServices.sectorSizeBytes))
        regs.cf = false
        regs.ah = 0x00
    }

    /// `INT 13h, AH=4Bh, AL=00h/01h`: El Torito "get disk emulation status".
    /// Fills the 19-byte specification packet at DS:SI. ISOLINUX asks for this
    /// first thing, to find out where its own boot image lives.
    private func performElToritoStatus() {
        guard let boot = biosServices.bootInfo.elTorito, regs.al == 0x00 || regs.al == 0x01 else {
            regs.cf = true
            regs.ah = 0x01
            return
        }
        let packet = physicalAddress(segment: regs.ds, offset: regs.si)
        writeMem8(packet + 0x00, 0x13)                                  // packet size
        writeMem8(packet + 0x01, 0x00)                                  // media type: no emulation
        writeMem8(packet + 0x02, biosServices.bootInfo.bootDriveNumber) // drive number
        writeMem8(packet + 0x03, 0x00)                                  // controller index
        writeMem16(packet + 0x04, UInt16(boot.imageLBA & 0xFFFF))       // boot image LBA, low word
        writeMem16(packet + 0x06, UInt16(boot.imageLBA >> 16))          // ... high word
        writeMem16(packet + 0x08, 0x0000)                               // device specification
        writeMem16(packet + 0x0A, 0x0000)                               // user buffer segment
        writeMem16(packet + 0x0C, boot.loadSegment)
        writeMem16(packet + 0x0E, boot.sectorCount)
        writeMem8(packet + 0x10, 0x00)                                  // CHS fields: not applicable
        writeMem8(packet + 0x11, 0x00)
        writeMem8(packet + 0x12, 0x00)
        regs.cf = false
        regs.ah = 0x00
    }

    // MARK: - INT 15h — system services

    /// Functions this BIOS doesn't offer get the standard "unsupported
    /// function" return (CF=1, AH=0x86) rather than stopping the run: loaders
    /// probe several memory-map and A20 methods in turn *because* any of them
    /// may be missing, and a real BIOS answers exactly this way.
    private func handleSystemServicesInterrupt() {
        switch regs.ah {
        case 0x88: // extended memory above 1 MB, in KB: none — the 1 MB address space is all there is
            regs.ax = 0
            regs.cf = false
        case 0x86: // wait CX:DX microseconds — returns immediately, no real delay
            regs.cf = false
        default:    // incl. 0x24 (A20 gate), 0xE801 / 0xE820 (memory maps), 0xC0 (configuration)
            regs.cf = true
            regs.ah = 0x86
        }
    }

    // MARK: - INT 16h — keyboard

    private func handleKeyboardInterrupt() {
        switch regs.ah {
        case 0x00, 0x10: // read key (the "enhanced" 0x10 behaves identically here)
            isWaitingForKey = false
            if let key = biosServices.popKey() {
                regs.ax = (UInt16(key.scanCode) << 8) | UInt16(key.ascii)
            } else {
                // Genuinely wait: rewind past this instruction's 2 bytes
                // (opcode + vector) so the next step() re-executes the
                // same INT 16h call instead of fabricating a keypress.
                // From the guest's perspective this *is* what a real
                // blocking BIOS call looks like — execution simply
                // doesn't move on until a key arrives.
                regs.ip = regs.ip &- 2
                isWaitingForKey = true
            }
        case 0x01, 0x11: // check for a key without consuming it
            if let key = biosServices.peekKey() {
                regs.zf = false
                regs.ax = (UInt16(key.scanCode) << 8) | UInt16(key.ascii)
            } else {
                regs.zf = true // "no key waiting" — lets a menu's timeout proceed on its own
            }
        case 0x02, 0x12: // shift-key status: nothing held down
            regs.al = 0
        default:
            stop(.unsupportedInterrupt(0x16, ah: regs.ah, atAddress: lastInstructionAddress))
        }
    }

    // MARK: - INT 1Ah — time

    private func handleTimeInterrupt() {
        switch regs.ah {
        case 0x00: // tick count since midnight (18.2 Hz) from the BIOS data area
            regs.cx = readMem16(0x46E)
            regs.dx = readMem16(0x46C)
            regs.al = 0 // no midnight rollover
        case 0x02: // real-time clock time, BCD
            let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: Date())
            regs.ch = bcdByte(parts.hour ?? 0)
            regs.cl = bcdByte(parts.minute ?? 0)
            regs.dh = bcdByte(parts.second ?? 0)
            regs.dl = 0 // no daylight saving
            regs.cf = false
        case 0x04: // real-time clock date, BCD
            let parts = Calendar.current.dateComponents([.year, .month, .day], from: Date())
            let year = parts.year ?? 2000
            regs.cx = (UInt16(bcdByte(year / 100)) << 8) | UInt16(bcdByte(year % 100))
            regs.dh = bcdByte(parts.month ?? 1)
            regs.dl = bcdByte(parts.day ?? 1)
            regs.cf = false
        default:
            stop(.unsupportedInterrupt(0x1A, ah: regs.ah, atAddress: lastInstructionAddress))
        }
    }

    private func bcdByte(_ value: Int) -> UInt8 {
        UInt8(((value / 10) % 10) << 4 | (value % 10))
    }
}
