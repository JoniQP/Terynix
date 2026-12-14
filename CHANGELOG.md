# Changelog

## 386 real-mode layer (follow-up)

Closes the gap the README had named "the one with a real payoff": 32-bit operands. A real boot disc is
386-era code long before it enters protected mode, so without them it stopped at its first instruction.
The expected result of a real run is now a long stretch of genuinely executed real-mode code that ends at
the switch to protected mode. Like everything else here it has **not been compiled**; the semantics of every
flag-bearing instruction were verified against a real CPU first, the Swift was written to match.

### Added
- **32-bit operands (`0x66`)** — `X86Instructions32.swift`: EAX…EDI as 32-bit registers whose low halves are
  the existing 16-bit ones (so the verified 16-bit code is untouched, and a 16-bit write still leaves the upper
  half alone), 32-bit immediates and stack slots; ADD…CMP, INC/DEC, PUSH/POP, PUSHAD/POPAD, MOV, LEA, XCHG,
  TEST, CWDE/CDQ, PUSHFD/POPFD, dword string instructions, shifts/rotates, MUL/IMUL/DIV/IDIV, IMUL r,r/m,imm.
  An opcode the prefix changes but that has no 32-bit form here is reported, never run as its 16-bit self.
- **32-bit addressing (`0x67`)**: 32-bit base/index registers, scale and SIB byte in every ModRM instruction;
  LOOP/JECXZ on ECX. Offsets beyond the 64 KB real-mode segment limit stop the run (LEA is exempt).
- **FS and GS**: `mov fs,ax`, `0x64`/`0x65` prefixes, PUSH/POP FS/GS, LFS/LGS/LSS.
- **Two-byte `0x0F` opcodes** — `X86TwoByteOpcodes.swift`: near Jcc, SETcc, CMOVcc, MOVZX/MOVSX, IMUL r,r/m,
  BT/BTS/BTR/BTC (registers and memory, with bit-string addressing), BSF/BSR, SHLD/SHRD, BSWAP, XADD, the
  multi-byte NOP, SMSW and reading CR0 (answered as a real-mode machine would).
- **Four new stop reasons**, each with its own banner: `unsupportedTwoByteOpcode` (names the second byte),
  `unsupportedPrefixedOpcode`, `segmentLimitExceeded`, and `protectedModeSwitch` — LGDT / LIDT / LMSW /
  `MOV CR0` with PE set, shown as a *blue* banner because it is the expected end of every real boot.
- **`VirtualPC-Hello386.iso`**: 32-bit registers, FS, SIB addressing, MOVZX/MOVSX, BSR, BSWAP, MUL, PUSHAD,
  ending in LGDT. Dry-run on the host interpreter; its expected output is in the disc's README.
- **`Package.swift`**: `swift test` runs the whole test suite with one command, no Xcode project (the
  emulation layer imports only Foundation, which was checked).
- **Tests**: `X86CPU386Tests` (hand-written, incl. the BT bit-string addressing, whose formula was checked
  against hardware on 128 cases), and the golden-vector suite now carries 751 more vectors with 32-bit operands
  or `0x0F` opcodes (2,387 in total).
- **Tools**: `native_exec` has a `wide` mode that reports full 32-bit registers; 54,762 hardware-measured
  vectors in total (21,356 wide); the lint covers all three opcode switches; `decode_check.py` understands the
  prefixes and derives what is implemented from the Swift source itself; `mini86.py` gained a 386 layer.

### Fixed
- `mov fs,ax` silently wrote ES: segment indexes were masked with `& 3`. FS/GS are real registers now and
  indexes 6 and 7 are rejected.
- A stop address now names the start of the instruction *including its prefixes*, like the trace does.
  (The endless-loop check still looks at the opcode byte itself.)

### Verification
54,762 vectors: the as-delivered logic (original 8/16-bit families only) differs from the CPU on 348 of 15,870
vectors, the corrected and extended model on none of 54,762. Deliberately broken models — an inverted condition
code, a wrong BSR index, a flipped SHLD overflow flag — are caught on every affected vector, so the comparison
cannot pass vacuously.

## Review session

Starting point: the whole project had never been compiled or run. This session read the interpreter,
BIOS, boot inspector and session model line by line, compared the ALU logic with a real x86 core, and
added tests. **Still nothing has been compiled** — the Swift toolchain is not available in the
environment; what was added is checked by `Tools/lint_swift.py`, by Python models verified against
hardware, and by reading. The first Xcode build and ⌘U are the real test.

### Bugs found and fixed

| Area | Problem | Fix |
|---|---|---|
| El Torito detection | A boot image was only accepted if bytes 510–511 were `0x55AA`. El Torito requires that signature only in the catalog; ISOLINUX and GRUB no-emulation images have none, so real discs were rejected. The boot indicator, media type, load segment and sector count were ignored, and only one sector was loaded. | Bootable = valid validation entry + `0x88` + no emulation + x86. The full sector count is loaded at the catalog's load segment; execution starts at `segment:0000`; DL = `0xE0`. The signature is informational only. Emulation modes and non-x86 platforms are reported as not runnable with the reason. |
| Speed | One instruction per 500 ms tick (2 per second), inherited from the toy engine. | A batch of up to 5,000 instructions per 20 ms tick; stops early on halt/loop/blocked key; UI republishes only on change. The per-instruction trace and "last instruction" address no longer format strings. |
| ADC / SBB | OF and AF wrong whenever the second operand was `0x7F`/`0x7FFF` or ended in `0xF` (the carry was folded into the operand first). | `applyAdd(carryIn:)` / `applySub(borrowIn:)`. |
| SHR by 1 | OF was never set. | OF = MSB of the original operand. |
| BIOS | A disk read past the end of the image returned success with stale memory. | Short reads fail (CF=1, AH=04h). |
| Port 0x61 | Constant value: delay loops polling the refresh bit would spin forever. | Bit 4 toggles on each read. |
| Documentation | Three different opcode counts (135/131/143), none measured; "thoroughly covered" while `CLC`/`STC` were missing; the `0x55AA` claim; "flag arithmetic verified by hand-worked examples". | Corrected; the count is measured by `Tools/lint_swift.py`. |

### Added

- **Instructions (everyday ones that were missing):** CLC/STC/CMC, LAHF/SAHF, `MOV AL/AX,[moffs]` and
  back (A0–A3), XCHG AX,r16, POP r/m, indirect CALL/JMP near and far (`FF /2–/5`), LDS/LES, IRET,
  INT3/INTO, PUSHA/POPA, three-operand IMUL, shifts/rotates by imm8 (C0/C1), ENTER, DAA/DAS/AAA/AAS/
  AAM/AAD, WAIT, and the `0x82` alias.
- **BIOS:** an interrupt vector table with ROM stubs (guests can hook and chain vectors; `IRET` works),
  a BIOS data area, `INT 11h/12h/15h/1Ah`, `INT 10h` AH=00/01/02/03/05/06/07/08/09/0A/0F/13,
  `INT 13h` AH=48h and AH=4Bh, `INT 16h` AH=10h/11h/12h. Unsupported interrupts now report the AH
  sub-function.
- **Stop reason `.infiniteLoop`:** `jmp $` / `jz $` and friends are reported ("Idle") instead of
  spinning forever.
- **Tests:** `VirtualPCTests/` (1,636 hardware-measured vectors, CPU/BIOS behavior tests, El Torito
  detection and a file-to-console end-to-end test).
- **Test discs:** `TestMedia/VirtualPC-Hello.iso` and `VirtualPC-SelfTest.iso`, structurally verified by an
  independent ISO parser and `file(1)`, and dry-run on a host-side interpreter (`Tools/mini86.py`) including
  a negative control for the failure path.
- **Tools:** native-CPU vector generation, ISO builder, lint, decode check (`Tools/README.md`).

### Known limits (unchanged, now documented precisely)

32-bit operands (`0x66`/`0x67`) — the first thing ISOLINUX hits; two-byte `0x0F` opcodes; hardware
interrupts; A20 wrap-around; a text console without cursor addressing.
