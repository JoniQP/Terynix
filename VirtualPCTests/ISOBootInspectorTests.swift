import XCTest
@testable import VirtualPC

/// Tests for the El Torito detection and the whole path from "ISO file" to "text on the console":
/// inspector -> boot plan -> CPU + BIOS -> real instructions executing.
///
/// The ISOs are synthesised in memory (the smallest layout that carries an El Torito catalog), so the
/// suite needs no resource files. The ready-made discs for trying the app itself are in TestMedia/.
final class ISOBootInspectorTests: XCTestCase {

    // MARK: - A minimal El Torito ISO

    private enum TestISO {
        static let sectorSize = 2048
        static let bootLBA = 20

        /// Layout: system area (0-15, zeros), primary volume descriptor (16), El Torito boot record (17),
        /// terminator (18), boot catalog (19), boot image (20...).
        static func make(bootImage: [UInt8],
                         sectorCount: UInt16,
                         bootIndicator: UInt8 = 0x88,
                         mediaType: UInt8 = 0x00,
                         platform: UInt8 = 0x00,
                         loadSegment: UInt16 = 0x0000) -> Data {
            let paddedBootLength = ((bootImage.count + sectorSize - 1) / sectorSize) * sectorSize
            var image = [UInt8](repeating: 0, count: bootLBA * sectorSize + max(paddedBootLength, sectorSize))

            func put(_ bytes: [UInt8], at offset: Int) {
                for (index, byte) in bytes.enumerated() { image[offset + index] = byte }
            }
            func ascii(_ text: String) -> [UInt8] { Array(text.utf8) }

            put([0x01] + ascii("CD001") + [0x01], at: 16 * sectorSize)            // primary volume descriptor
            put(ascii("TESTDISC"), at: 16 * sectorSize + 40)                       // volume label
            put([0x00] + ascii("CD001") + [0x01], at: 17 * sectorSize)            // El Torito boot record
            put(ascii("EL TORITO SPECIFICATION"), at: 17 * sectorSize + 7)
            put([19, 0, 0, 0], at: 17 * sectorSize + 71)                           // catalog at sector 19
            put([0xFF] + ascii("CD001") + [0x01], at: 18 * sectorSize)            // terminator

            var validation = [UInt8](repeating: 0, count: 32)                      // catalog validation entry
            validation[0] = 0x01
            validation[1] = platform
            validation[30] = 0x55
            validation[31] = 0xAA
            var sum: UInt16 = 0
            for offset in stride(from: 0, to: 32, by: 2) {
                sum = sum &+ (UInt16(validation[offset]) | (UInt16(validation[offset + 1]) << 8))
            }
            let checksum = 0 &- sum                                                // the 16 words must sum to zero
            validation[28] = UInt8(checksum & 0xFF)
            validation[29] = UInt8(checksum >> 8)
            put(validation, at: 19 * sectorSize)

            var initial = [UInt8](repeating: 0, count: 32)                         // initial/default entry
            initial[0] = bootIndicator
            initial[1] = mediaType
            initial[2] = UInt8(loadSegment & 0xFF)
            initial[3] = UInt8(loadSegment >> 8)
            initial[6] = UInt8(sectorCount & 0xFF)
            initial[7] = UInt8(sectorCount >> 8)
            initial[8] = UInt8(bootLBA)                                            // image LBA, little endian
            put(initial, at: 19 * sectorSize + 32)

            put(bootImage, at: bootLBA * sectorSize)
            return Data(image)
        }
    }

    private func inspect(_ iso: Data) throws -> ISOBootInspectionResult {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".iso")
        try iso.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try ISOBootInspector.inspect(fileURL: url)
    }

    // MARK: - El Torito detection

    func testElToritoImageWithoutBootSignatureIsAccepted() throws {
        // ISOLINUX and GRUB no-emulation images carry no 0x55AA — El Torito does not ask for one.
        let boot = [UInt8](repeating: 0x90, count: 512)
        let result = try inspect(TestISO.make(bootImage: boot, sectorCount: 4))
        XCTAssertTrue(result.isBootable)
        XCTAssertEqual(result.elTorito?.bootImageSignatureValid, false)
        XCTAssertEqual(result.elTorito?.isRunnable, true)

        let plan = try XCTUnwrap(result.bootLoadPlan)
        XCTAssertEqual(plan.bytes.count, 4 * 512) // the whole catalog sector count is loaded, not one sector
        guard case .elTorito(let lba, let segment, let count) = plan.convention else {
            return XCTFail("expected an El Torito plan")
        }
        XCTAssertEqual(lba, 20)
        XCTAssertEqual(segment, 0x07C0) // load segment 0 in the catalog means the default 07C0
        XCTAssertEqual(count, 4)
    }

    func testExplicitLoadSegmentIsHonoured() throws {
        let result = try inspect(TestISO.make(bootImage: [0x90], sectorCount: 1, loadSegment: 0x1000))
        let plan = try XCTUnwrap(result.bootLoadPlan)
        guard case .elTorito(_, let segment, _) = plan.convention else { return XCTFail("expected an El Torito plan") }
        XCTAssertEqual(segment, 0x1000)
    }

    func testSectorCountOfZeroLoadsOneSector() throws {
        let result = try inspect(TestISO.make(bootImage: [0x90], sectorCount: 0))
        XCTAssertEqual(try XCTUnwrap(result.bootLoadPlan).bytes.count, 512)
    }

    func testEntryMarkedNotBootableIsRejected() throws {
        let result = try inspect(TestISO.make(bootImage: [0x90], sectorCount: 1, bootIndicator: 0x00))
        XCTAssertFalse(result.isBootable)
        XCTAssertNil(result.bootLoadPlan)
        XCTAssertNotNil(result.elTorito?.notRunnableReason)
    }

    func testFloppyEmulationIsReportedAsNotRunnable() throws {
        let result = try inspect(TestISO.make(bootImage: [0x90], sectorCount: 1, mediaType: 0x02))
        XCTAssertFalse(result.isBootable)
        let reason = result.elTorito?.notRunnableReason ?? ""
        XCTAssertTrue(reason.contains("emulation"), "reason was: \(reason)")
    }

    func testEfiOnlyCatalogIsNotRunnableAsBIOSBoot() throws {
        let result = try inspect(TestISO.make(bootImage: [0x90], sectorCount: 1, platform: 0xEF))
        XCTAssertFalse(result.isBootable)
        XCTAssertNotNil(result.elTorito?.notRunnableReason)
    }

    func testHybridMBRIsUsedWhenTheCatalogEntryCannotRun() throws {
        var iso = TestISO.make(bootImage: [0x90], sectorCount: 1, bootIndicator: 0x00)
        iso[510] = 0x55 // a valid MBR signature at the very start of the image
        iso[511] = 0xAA
        let result = try inspect(iso)
        XCTAssertTrue(result.isBootable)
        let plan = try XCTUnwrap(result.bootLoadPlan)
        guard case .hybridMBR = plan.convention else { return XCTFail("expected the hybrid-MBR fallback") }
    }

    // MARK: - From ISO file to console text

    /// What the session screen does when it starts the real interpreter (see VMSessionViewModel).
    private func makeCPU(from plan: (bytes: [UInt8], convention: BootSectorConvention), isoURL: URL) -> X86CPU {
        var bootInfo = BIOSBootInfo()
        var sectorSize = 512
        var segment: UInt16 = 0x0000
        var offset: UInt16 = 0x7C00
        if case .elTorito(let lba, let loadSegment, let sectorCount) = plan.convention {
            sectorSize = 2048
            bootInfo.bootDriveNumber = 0xE0
            bootInfo.elTorito = ElToritoBootInfo(imageLBA: lba, loadSegment: loadSegment, sectorCount: sectorCount)
            segment = loadSegment
            offset = 0x0000
        }
        let services = X86BIOSServices(isoFileURL: isoURL, sectorSizeBytes: sectorSize, bootInfo: bootInfo)
        let cpu = X86CPU(biosServices: services)
        cpu.regs.cs = segment
        cpu.regs.ip = offset
        cpu.regs.sp = 0x7C00
        cpu.regs.dl = bootInfo.bootDriveNumber
        cpu.loadBytes(plan.bytes, atPhysicalAddress: cpu.physicalAddress(segment: segment, offset: offset))
        return cpu
    }

    /// Assembled from Tools/asm/e2e_boot.s (GNU as); loaded at 07C0:0000, prints one line, halts.
    private static let helloBootCode: [UInt8] = [
        0x8C, 0xC8, 0x8E, 0xD8, 0xBE, 0x15, 0x00, 0xAC, 0x84, 0xC0, 0x74, 0x08,
        0xB4, 0x0E, 0x31, 0xDB, 0xCD, 0x10, 0xEB, 0xF3, 0xF4, 0x48, 0x65, 0x6C,
        0x6C, 0x6F, 0x2C, 0x20, 0x45, 0x6C, 0x20, 0x54, 0x6F, 0x72, 0x69, 0x74,
        0x6F, 0x21, 0x0A, 0x00,
    ]

    func testElToritoDiscBootsAndPrintsThroughTheBIOS() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".iso")
        try TestISO.make(bootImage: Self.helloBootCode, sectorCount: 1).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ISOBootInspector.inspect(fileURL: url)
        let plan = try XCTUnwrap(result.bootLoadPlan)
        let cpu = makeCPU(from: plan, isoURL: url)
        XCTAssertEqual(cpu.regs.cs, 0x07C0)
        XCTAssertEqual(cpu.regs.dl, 0xE0)

        var steps = 0
        while !cpu.stopReason.isStopped && steps < 10_000 {
            cpu.step()
            steps += 1
        }
        XCTAssertEqual(cpu.stopReason, .halted)
        XCTAssertEqual(cpu.biosServices.consoleOutput, "Hello, El Torito!\n")
    }

    func testGuestCanReadItsOwnDiscThroughINT13() throws {
        // A guest that reads LBA 20 (its own boot image) back into memory and checks the first byte.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".iso")
        try TestISO.make(bootImage: Self.helloBootCode, sectorCount: 1).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let plan = try XCTUnwrap(try ISOBootInspector.inspect(fileURL: url).bootLoadPlan)
        let cpu = makeCPU(from: plan, isoURL: url)
        // Disk address packet at 0000:0600: 1 sector -> 0000:0800, LBA 20.
        cpu.loadBytes([0x10, 0x00, 0x01, 0x00, 0x00, 0x08, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00],
                      atPhysicalAddress: 0x0600)
        // Replace the boot code with: xor ax,ax ; mov ds,ax ; mov ah,42h ; mov si,0600h ; int 13h ; hlt
        cpu.loadBytes([0x31, 0xC0, 0x8E, 0xD8, 0xB4, 0x42, 0xBE, 0x00, 0x06, 0xCD, 0x13, 0xF4],
                      atPhysicalAddress: cpu.physicalAddress(segment: 0x07C0, offset: 0))
        var steps = 0
        while !cpu.stopReason.isStopped && steps < 100 {
            cpu.step()
            steps += 1
        }
        XCTAssertEqual(cpu.stopReason, .halted)
        XCTAssertFalse(cpu.regs.cf)
        XCTAssertEqual(cpu.readMem8(0x0800), Self.helloBootCode[0]) // the sector at LBA 20 starts with the boot code
    }
}
