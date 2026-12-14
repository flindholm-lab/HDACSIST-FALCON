# HDACSIST-FALCON (v1.4 Experimental)

> [!WARNING]
> **Experimental Driver Notice**
>
> **HDACSIST-FALCON** is an experimental branch of **HDACSIST** adding **IDE** and **Falcon NCR 5380 SCSI-2** support.
> If you only need **ACSI** support on a classic **Atari ST, STe, Mega ST, or Mega STe**, use the standard **HDACSIST** driver instead — it is smaller, more mature, and better suited for ACSI-only ST/STe machines (see [readme.txt](readme.txt) for the baseline v1.3.1 ACSI documentation).

---

## What This Experimental Driver Adds (v1.4)

Built around an AHDI 3.0+ Physical Unit Number (PUN) abstraction (`0..7` = ACSI, `$08..$0E` = SCSI 0..6, `$10..$11` = IDE Master/Slave), this version keeps the existing FAT12/FAT16/FAT32 MBR/EBR parser and TOS workarounds while adding:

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

## Included Files

| File | Description |
| --- | --- |
| `hdacsist.s` / `HDACSIST.PRG` | Resident ACSI + IDE + Falcon SCSI-2 driver (`14,386` bytes) |
| `sdpart.s` / `SDPART.PRG` | MBR/EBR FAT16 partitioner & formatter (`ACSI 0..7`, `SCSI S0..S6`, `IDE I0/I1` + `[B]` PC-FAT / Atari-boot toggle) |
| `install.s` / `INSTALL.PRG` | Stage-1 MBR autoboot installer (`ACSI DMA`, `Falcon SCSI XBIOS DMAread`, `Falcon IDE PIO`) |
| `hdacsistacc.s` / `HDACSIST.ACC` | GEM Desk Accessory to mount/unmount ACSI, SCSI, and IDE drives |
| `hdbench.s` / `HDBENCH.PRG` | Non-destructive RAM & GEMDOS / physical `Rwabs` read speed benchmark |
| `hdacsist-v1.4-falcon-test.zip` | Ready-to-test Falcon030 / FalconFPGA bundle (`FALCON_BOOT.ST`, 64 MB autoboot `hd0.img`, tools, and `FALCON_TEST_README.TXT`) |
| `sdextjoy.s` | Original reference driver source |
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

## Known Notes & Limitations

- **IDE Autoboot vs. PC Readability**: Falcon TOS 4.0x ROM can only autoboot from non-byteswapped (`Atari-boot`) IDE media. PC-formatted CF/SD cards (`PC-FAT`) work fully when `HDACSIST.PRG` loads from floppy/Gotek `AUTO\`, another boot drive, or SCSI.
- **SCSI Autoboot**: `INSTALL.PRG` supports Stage-1 SCSI autoboot via Falcon TOS XBIOS `#42 DMAread` (`d7 = $08..$0E`). Because SCSI uses an unswapped 8-bit bus, SCSI SD images (like BlueSCSI/ZuluSCSI) stay PC FAT-compatible even with `INSTALL.PRG` installed.
- **`FAT32.PRG` (`tos-fat32`)**: Tested on Falcon TOS 4.04 across both SCSI and IDE FAT32 partitions. On TT-RAM-equipped setups (`16 MB`), stock `FAT32.PRG` with FastRAM `PRGFLAGS` (`0x07`) failed to stay resident unless `PRGFLAGS` was cleared to load in ST-RAM; also place `FAT32.PRG` **last** in `\AUTO\` after `HDACSIST.PRG`.
- **Testing Status**: Verified in Hatari (Falcon TOS 4.04 + 16 MB TT-RAM + IDE/SCSI/FAT32/cold boot, and STe TOS 1.62 ACSI regression). Real Falcon030 / FalconFPGA testing is still experimental — back up existing drives before running `SDPART.PRG` or `INSTALL.PRG`.
