# HDACSIST-FALCON (v1.4.1 Experimental)

> [!WARNING]
> **Experimental Driver Notice**
>
> **HDACSIST-FALCON** is an experimental branch of **HDACSIST** adding **IDE** and **Falcon NCR 5380 SCSI-2** support.
> If you only need **ACSI** support on a classic **Atari ST, STe, Mega ST, or Mega STe**, use the standard **HDACSIST** driver instead — it is smaller, more mature, and better suited for ACSI-only ST/STe machines (see [readme.txt](readme.txt) for the baseline v1.3.1 ACSI documentation).

---

## What This Experimental Driver Adds (v1.4.1)

Built around an AHDI 3.0+ Physical Unit Number (PUN) abstraction (`0..7` = ACSI, `$08..$0E` = SCSI 0..6, `$10..$11` = IDE Master/Slave), this version keeps the existing FAT12/FAT16/FAT32 MBR/EBR parser and TOS workarounds while adding:

- **XHDI 1.30 & FreeMiNT / Linux `ext2` Support (`v1.4.1`)**
  - Installs the `'XHDI'` cookie (`$27011992` magic, version `$0130`) supporting `XHGetVersion`, `XHInqTarget`/`2`, `XHReserve`, `XHLock`, `XHStop`, `XHDrvMap`, `XHInqDev`/`2`, `XHInqDriver`, `XHReadWrite`, `XHGetCapacity`, `XHMediumChanged`, and `XHDOSLimits`.
  - Discovers MBR Linux (`$83` / `LNX`) partitions and exposes them via XHDI (`partid = "LNX"`) so **FreeMiNT** (`NEWFATFS` + `EXT2.XFS`) and **XaAES** boot and mount FAT16 + `ext2` partitions natively while plain TOS safely skips them.

- **Atari IDE Support (`$FFF00000`, `ENABLE_IDE`)**
  - Supports **Falcon030 internal IDE** and compatible **ST-IDE / MegaST-IDE** adapters (`Bus Error` `$0008.w`-safe detection via `IDE_STAT`).
  - **Per-drive PC-FAT vs. Atari-native byte-swap auto-detection** (`ide_byteswap[2]`): PC/Windows/Linux-formatted FAT16/FAT32 CF/SD cards (`$55AA`) work transparently on both Falcon and PC, while non-byteswapped media can autoboot directly from TOS 4.0x ROM.
  - 16-bit CPU PIO transfers directly to/from ST-RAM and TT-RAM/FastRAM, with odd-address bouncing.
- **Falcon030 NCR 5380 SCSI-2 Support (`ENABLE_SCSI`)**
  - Supports Falcon `$FFFF8604`/`$FFFF8606` (`$88..$8F`) SCSI IDs `0..6` (`PUN $08..$0E`), gated on `_MCH == 3` (never probed on ST/STe).
  - Supports up to 128-sector DMA chunks in ST-RAM (`< phystop`) and 1-sector `dma_bounce_buf` bouncing for TT-RAM or odd caller buffers.
- **Classic ACSI DMA (`ENABLE_ACSI`)**
  - Retains ACSI ID `0..7` support on ST/STe/TT (automatically skipped on Falcon030).
  - Compile-time flags `ENABLE_ACSI`, `ENABLE_IDE`, and `ENABLE_SCSI` in `hdacsist.s` allow ACSI-only, IDE-only, SCSI-only, or combined builds.
- **68030 / TOS 4.0x Fixes & FAT32 Coexistence**
  - Cache-safe `hdv_bpb` chaining (`old_hdv_bpb_vec` indirect jump, no self-modifying code).
  - ST-only patches (`InstallFloppyDeselectVbl`, `InstallFoldrPool`, `InstallTrap1Fix`) gated off Falcon TOS 4.0x.
  - AHDI 3.0+ `PUN_INFO` (`$0516.w`) + physical `Rwabs` (`dev = 2 + PUN`) tested on both IDE and SCSI with `FAT32.PRG` (`tos-fat32`, see caveats below).

---

## Screenshots

| Cold Boot (`HDACSIST v1.4.1` IDE + XHDI + Linux `LNX`) | FreeMiNT Distro 26.2 + XaAES (`C:`, `D:`, `E:` EXT2) |
| --- | --- |
| ![HDACSIST v1.4.1 Falcon Boot](screenshots/falcon-boot-v141.png) | ![FreeMiNT Distro 26.2 running on HDACSIST v1.4.1](screenshots/falcon-freemint-ext2.png) |

---

## Included Files

| File | Description |
| --- | --- |
| `hdacsist.s` / `HDACSIST.PRG` | Resident ACSI + IDE + Falcon SCSI-2 + XHDI 1.30 driver (`16,055` bytes) |
| `sdpart.s` / `SDPART.PRG` | MBR/EBR FAT16 partitioner & formatter (`ACSI 0..7`, `SCSI S0..S6`, `IDE I0/I1` + `[B]` PC-FAT / Atari-boot toggle) |
| `install.s` / `INSTALL.PRG` | Stage-1 MBR autoboot installer (`ACSI DMA`, `Falcon SCSI XBIOS DMAread`, `Falcon IDE PIO`) |
| `hdacsistacc.s` / `HDACSIST.ACC` | GEM Desk Accessory to mount/unmount ACSI, SCSI, and IDE drives |
| `hdbench.s` / `HDBENCH.PRG` | Non-destructive RAM & GEMDOS / physical `Rwabs` read speed benchmark |
| `hdacsist-v1.4.1-falcon-test.zip` | Ready-to-test Falcon030 / FalconFPGA bundle (`FALCON_BOOT.ST`, 64 MB autoboot `hd0.img`, tools, and `FALCON_TEST_README.TXT`) |
| `readme.txt` | Original v1.3.1 ACSI documentation |
| `COPYING` / `LICENSE` | GNU GPLv3+ license |

---

## Building from Source

Assemble with `vasmm68k_mot`:

```sh
vasmm68k_mot -Ftos -m68000 -o HDACSIST.PRG hdacsist.s
vasmm68k_mot -Ftos -m68000 -o SDPART.PRG sdpart.s
vasmm68k_mot -Ftos -m68000 -o INSTALL.PRG install.s
vasmm68k_mot -Ftos -m68000 -o HDACSIST.ACC hdacsistacc.s
vasmm68k_mot -Ftos -m68000 -o HDBENCH.PRG hdbench.s
```

Optional bus-specific driver builds:

```sh
# Falcon IDE + SCSI only (no ACSI)
vasmm68k_mot -Ftos -m68000 -DENABLE_ACSI=0 -DENABLE_IDE=1 -DENABLE_SCSI=1 -o HDACSIST.PRG hdacsist.s

# Classic ST/STe ACSI only
vasmm68k_mot -Ftos -m68000 -DENABLE_ACSI=1 -DENABLE_IDE=0 -DENABLE_SCSI=0 -o HDACSIST.PRG hdacsist.s
```

---

## RAM & GEMDOS I/O Benchmarks (Condensed)

Measured with `HDBENCH.PRG` / `BENCH.PRG` (`512 KB` file write/read in `32 KB` GEMDOS blocks via `200 Hz` `_hz_200`) on **HDACSIST v1.4 (`ACSI+IDE+SCSI`)** in Hatari:

- **Resident ST-RAM**: **~92.8 KB** (`92,786` B static `TEXT+DATA+BSS` + basepage in v1.4.1; reduced by `32 KB` on `512 KB` STs) across both `64 MB` and `500 MB` partitions on TOS 1.62 (`1 MB` STe) and TOS 4.04 (`14 MB` Falcon).

| Target (64 MB FAT16) | Hatari GEMDOS Write | Hatari GEMDOS Read | Realistic Real-Hardware GEMDOS |
| --- | ---: | ---: | --- |
| **TOS 1.62 — ACSI 0** (STe) | `2,768 KB/s` | `7,314 KB/s` | ~`300–950 KB/s` |
| **TOS 4.04 — IDE 0 PC-FAT** (`swap=1`) | `2,179 KB/s` | `3,012 KB/s` | ~`1,200–2,000 KB/s` (CF/SD) |
| **TOS 4.04 — SCSI 0** (Falcon 5380) | `9,309 KB/s` | `17,067 KB/s` | ~`800–1,400 KB/s` |

- **Hatari vs. Real Hardware**: Hatari completes ACSI and Falcon NCR 5380 DMA transfers instantaneously in host RAM without bus handshake or media latency, whereas Falcon IDE runs 16 MHz 68030 PIO word loops. On a stock Falcon030, IDE PIO is typically faster than the 8-bit NCR 5380 SCSI port.

---

## Known Notes & Limitations

- **IDE Autoboot vs. PC Readability**: Falcon TOS 4.0x ROM can only autoboot from non-byteswapped (`Atari-boot`) IDE media. PC-formatted CF/SD cards (`PC-FAT`) work fully when `HDACSIST.PRG` loads from floppy/Gotek `AUTO\`, another boot drive, or SCSI.
- **SCSI Autoboot**: `INSTALL.PRG` supports Stage-1 SCSI autoboot via Falcon TOS XBIOS `#42 DMAread` (`d7 = $08..$0E`). Because SCSI uses an unswapped 8-bit bus, SCSI SD images (like BlueSCSI/ZuluSCSI) stay PC FAT-compatible even with `INSTALL.PRG` installed.
- **`FAT32.PRG` (`tos-fat32`)**: Tested on Falcon TOS 4.04 across both SCSI and IDE FAT32 partitions. On TT-RAM-equipped setups (`16 MB`), stock `FAT32.PRG` with FastRAM `PRGFLAGS` (`0x07`) failed to stay resident unless `PRGFLAGS` was cleared to load in ST-RAM; also place `FAT32.PRG` **last** in `\AUTO\` after `HDACSIST.PRG`.
- **Testing Status**: Verified in Hatari (Falcon TOS 4.04 + 16 MB TT-RAM + IDE/SCSI/FAT32/cold boot, and STe TOS 1.62 ACSI regression). Real Falcon030 / FalconFPGA testing is still experimental — back up existing drives before running `SDPART.PRG` or `INSTALL.PRG`.
