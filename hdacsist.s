;
; HDACSIST v1.3.1 - ACSI SD/Hard Disk driver for Atari ST/STe/Mega ST/Mega STe/TT (ACSI DMA bus)
;
; Key Features:
;  - Standard Atari TOS / GEMDOS compatible hard disk driver (_drvbits C:..P:,
;    hdv_bpb, hdv_rw, hdv_mediach, and automatic _bufl BCB expansion; auto-detects
;    EmuTOS vs Atari TOS and scales logical sector sizes for large FAT16 volumes)
;  - FAT32 partition discovery (_drvbits + AHDI 3.0+ PUN_INFO $516) and AHDI
;    physical Rwabs (rwflag bit 3) support for agranlund's tos-fat32 (FAT32.PRG)
;  - Built-in Atari TOS 1.00 / 1.02 stability fixes: expands the 64-byte GEMDOS
;    folder/OFD pool (+200 blocks for 40-folder bug), masks bogus Dfree ($36)
;    sign-extension on TRAP #1, and retries cold-boot TEST UNIT READY up to 400 ms
;  - Multi-target ACSI bus discovery across IDs 0..7 (supports ACSI2STM,
;    UltraSatan, and multi-slot ACSI devices; mounts up to 14 partitions C:..P:)
;  - Dual boot support: runs from AUTO\HDACSIST.PRG or as an ACSI DMA boot driver
;    installed on sector 0 + reserved sectors via INSTALL.PRG (boot ID gets C:)
;  - Supports PC-style MBR (FAT12/FAT16 partitions) and superfloppy (unpartitioned)
;    media with 6-byte ACSI ($08/$0A) and ICD extended 10-byte SCSI ($1F+$25/$28/$2A)
;    commands for >1 GB drives (LBA >= $200000)
;  - High-speed word-aligned ST-RAM DMA (up to 128 sectors/chunk) with 512-byte
;    bounce buffer for odd/FastRAM transfers and flock ($43E) / MFP _IRQ locking
;  - Resident SD_API_Table at -14(hdv_bpb) for SDPART.PRG / INSTALL.PRG
;    including live multi-target switching (SD_SelectTarget)
;
; Copyright (c) 2020 Orion_ (original sdextjoy.s driver framework, MBR/BPB & BIOS hooks)
; Copyright (c) 2026 Ninjabuffy (modified for ACSI DMA, multi-target scan, large FAT16 & TOS fixes)
;
; Based on sdextjoy.s by Orion_ (April / May / August / September 2020),
; modified in 2026 by Ninjabuffy to use the Atari ACSI DMA bus instead of
; bit-banged SPI over the extended joystick port.
;
; This program is free software: you can redistribute it and/or modify
; it under the terms of the GNU General Public License as published by
; the Free Software Foundation, either version 3 of the License, or
; (at your option) any later version.
;
; This program is distributed in the hope that it will be useful,
; but WITHOUT ANY WARRANTY; without even the implied warranty of
; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
; GNU General Public License for more details.
;
; You should have received a copy of the GNU General Public License
; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;========================================>
; Compile-time bus backend switches
	IFND	ENABLE_ACSI
ENABLE_ACSI			equ	1		; 1 = ACSI DMA backend (ST/STe/Mega/TT)
	ENDC
	IFND	ENABLE_IDE
ENABLE_IDE			equ	1		; 1 = Atari IDE PIO backend (Falcon030 / ST-IDE)
	ENDC
	IFND	ENABLE_SCSI
ENABLE_SCSI			equ	1		; 1 = Falcon030 NCR 5380 SCSI-2 backend
	ENDC

; Atari ST ACSI / DMA / MFP hardware registers & TOS system variables
FLOCK				equ	$43E		; Floppy VBL lock (word)
NVBLS				equ	$454		; Number of VBL queue slots (word)
VBLQUEUE			equ	$456		; Pointer to VBL handler table (long)
HZ_200				equ	$4BA		; 200 Hz system tick counter (long)

PSG_REG_SEL			equ	$FFFF8800	; YM2149 register select / read
PSG_REG_WR			equ	$FFFF8802	; YM2149 data write
FLOPPY_DESEL_TICKS		equ	500		; 2.5 s (200 Hz) idle select timeout

DMA_DATA			equ	$FFFF8604	; DMA Data / Sector Count
DMA_CTRL			equ	$FFFF8606	; DMA Mode / Status
DMA_BASE_H			equ	$FFFF8609	; DMA Base Address High (byte)
DMA_BASE_M			equ	$FFFF860B	; DMA Base Address Mid (byte)
DMA_BASE_L			equ	$FFFF860D	; DMA Base Address Low (byte)
GPIP_MFP			equ	$FFFFFA01	; MFP GPIP register
ACSI_IRQ_BIT			equ	5		; Active-low ACSI _IRQ on bit 5

; Atari Falcon030 / ST-IDE memory-mapped ATA taskfile ($FFF00000)
IDE_DATA			equ	$FFF00000	; Word: 16-bit PIO data port
IDE_ERR				equ	$FFF00005	; Byte (R): Error register
IDE_FEAT			equ	$FFF00005	; Byte (W): Features register
IDE_SECCNT			equ	$FFF00009	; Byte: Sector count (1..255, 0 = 256)
IDE_LBA0			equ	$FFF0000D	; Byte: LBA bits [7:0]
IDE_LBA1			equ	$FFF00011	; Byte: LBA bits [15:8]
IDE_LBA2			equ	$FFF00015	; Byte: LBA bits [23:16]
IDE_HEAD			equ	$FFF00019	; Byte: $E0 (Master) / $F0 (Slave) | LBA[27:24]
IDE_STAT			equ	$FFF0001D	; Byte (R): Status (clears IRQ)
IDE_CMD				equ	$FFF0001D	; Byte (W): Command
IDE_ALTSTAT			equ	$FFF00039	; Byte (R): Alternate Status
IDE_DEVCTRL			equ	$FFF00039	; Byte (W): Device Control ($02 = nIEN)

IDE_CMD_READ			equ	$20		; ATA READ SECTORS
IDE_CMD_WRITE			equ	$30		; ATA WRITE SECTORS
IDE_CMD_IDENTIFY		equ	$EC		; ATA IDENTIFY DEVICE

IDE_STAT_ERR			equ	0		; Error bit
IDE_STAT_DRQ			equ	3		; Data Request bit
IDE_STAT_DF			equ	5		; Device Fault bit
IDE_STAT_DRDY			equ	6		; Drive Ready bit
IDE_STAT_BSY			equ	7		; Busy bit

IDE_TIMEOUT			equ	1000		; 5000 ms (1000 * 5 ms)
IDE_PROBE_TIMEOUT		equ	200		; 1000 ms for IDENTIFY / probe

; Target discovery configuration: -1 = auto-scan IDs 0..7, or 0..7 = fixed ID
ACSI_TARGET_ID			equ	-1
ACSI_MAX_CHUNK			equ	128		; Max sectors per single DMA xfer
ACSI_CMD_TIMEOUT		equ	20		; 100 ms (20 * 5 ms) per cmd byte
ACSI_DMA_TIMEOUT		equ	1000		; 5000 ms for DMA + status phase

; Falcon030 NCR 5380 SCSI-2 controller (bank-switched via $FFFF8606/$FFFF8604)
SCSI_ODR			equ	$0088		; R0: Out Data (W) / Bus Data (R)
SCSI_ICR			equ	$0089		; R1: Initiator Command Reg
SCSI_MR				equ	$008A		; R2: Mode Register
SCSI_TCR			equ	$008B		; R3: Target Command Reg
SCSI_CSBS			equ	$008C		; R4: Current SCSI Bus Status (R) / SER (W)
SCSI_BSR			equ	$008D		; R5: Bus & Status (R) / Start DMA Send (W)
SCSI_IDR			equ	$008E		; R6: Input Data (R) / Start DMA Target Recv (W)
SCSI_RPI			equ	$008F		; R7: Reset Parity/IRQ (R) / Start DMA Init Recv (W)

SCSI_MAX_CHUNK			equ	128		; Max sectors per Falcon SCSI DMA chunk
SCSI_SEL_TIMEOUT		equ	10		; 50 ms selection timeout (fast empty ID scan)
SCSI_PHASE_TIMEOUT		equ	400		; 2000 ms phase / REQ timeout
SCSI_DMA_TIMEOUT		equ	1000		; 5000 ms for DMA EOP/IRQ

mbr_partition_offset		equ	446
mbr_partition_next		equ	16
mbr_n_partitions		equ	4
MAX_MOUNTED_PARTS		equ	14		; TOS drives C:..P: across all targets

mbr_boot_type_b			equ	0
mbr_firstSector_l		equ	8
mbr_totalSectors_l		equ	12
mbr_magic_word_w		equ	510

bpb_bytesPerSector_w		equ	11
bpb_sectorsPerCluster_b		equ	13
bpb_reservedSectorCount_w	equ	14
bpb_fatCount_b			equ	16
bpb_rootDirEntryCount_w		equ	17
bpb_totalSectors16_w		equ	19
bpb_mediaType_b			equ	21
bpb_sectorsPerFat16_w		equ	22
bpb_sectorsPerTrtack_w		equ	24
bpb_headCount_w			equ	26
bpb_totalSectors32_l		equ	32
bpb_sectorsPerFat32_l		equ	36
bpb_size			equ	9
bpb_size_b			equ	(bpb_size*2)

MAX_FAT16_CLUSTERS		equ	65524
MAX_FAT12_CLUSTERS		equ	4084

INSTALL_MARKER			equ	$CEDBCEDB

; Logical sector scaling / BIOS BCB extension (Atari TOS 1.x/2.x >32MB support)
MAX_BCB_SIZE_1MB		equ	16384	; 4 * 16KB = 64KB (supports up to 510MB signed)
MAX_BCB_SIZE_512K		equ	8192	; 4 * 8KB  = 32KB (for 512KB machines)
MAX_BCB_POOL_BYTES		equ	(MAX_BCB_SIZE_1MB*4)
BCB_STRUCT_SIZE			equ	20	; Atari TOS BCB struct size

; TOS 1.00 / 1.02 GEMDOS folder/OFD pool extension (fixes "40-folder bug")
FOLDR_BLOCKS			equ	200	; 200 extra 64-byte root[4] blocks
FOLDR_SLOT_SIZE			equ	66	; 2-byte block header (4) + 64-byte payload
FOLDR_POOL_BYTES		equ	(FOLDR_BLOCKS*FOLDR_SLOT_SIZE)
PART_INFO_SIZE			equ	32	; Per-partition logical->physical mapping struct
p_scale_w			equ	0
p_shift_w			equ	2
p_l_fat2_l			equ	4
p_l_root_l			equ	8
p_l_data_l			equ	12
p_fat1_off_w			equ	16
p_fat1_end_w			equ	18
p_fat2_off_w			equ	20
p_fat2_end_w			equ	22
p_root_off_w			equ	24
p_root_end_w			equ	26
p_data_off_l			equ	28

; sd_err codes (API table +42 -> pointer to byte)
ERR_NONE			equ	0
ERR_CMD0			equ	1	; no ACSI target responded during scan
ERR_CMD8			equ	2	; reserved
ERR_ACMD41			equ	3	; ACSI target found but unit/medium not ready
ERR_CMD58			equ	4	; reserved
ERR_MBR_READ			equ	5	; could not read sector 0
ERR_NO_FAT			equ	6	; no MBR and sector 0 is not a FAT16 boot sector
ERR_NO_PART			equ	7	; MBR found but no valid FAT12/16 partition

	section	text

start:
	bra.s	prg_entry		; +0: Normal GEMDOS PRG launch (2 bytes)
	nop				; +2: Pad so boot_entry is fixed at +4
	bra.w	boot_entry		; +4: DMA boot sector launch (Supervisor)

prg_entry:
	; Hold Alternate during boot to skip loading the driver completely
	move.w	#-1,-(a7)
	move.w	#11,-(a7)		; BIOS Kbshift(-1)
	trap	#13
	addq.l	#4,a7
	btst.l	#3,d0			; Bit 3 = Alternate
	beq.s	.prg_run
	lea	MsgAltSkipped,a0
	bsr	PrintMsg
	clr.w	-(a7)			; Pterm0
	trap	#1
.prg_run:
	move.l	4(a7),a0
	move.l	24(a0),a1
	adda.l	28(a0),a1
	suba.l	a0,a1
	move.l	a1,GlobalProgramSize

	lea	MsgInit,a0
	bsr	PrintMsg

	clr.l	-(a7)
	move.w	#$20,-(a7)		; Super(NULL)
	trap	#1
	addq.l	#6,a7
	move.l	d0,sstack

	move.l	$472.w,a0		; hdv_bpb
	cmpi.l	#INSTALL_MARKER,-10(a0)
	bne.s	.notInstalled

	lea	MsgAlreadyInstalled,a0
	bsr	PrintMsg

	move.l	sstack,-(a7)
	move.w	#$20,-(a7)
	trap	#1
	addq.l	#6,a7

	clr.w	-(a7)			; Pterm0
	trap	#1

.notInstalled:
	bsr	InitDriverCommon

	; Restore User Mode and stay resident
	move.l	sstack,-(a7)
	move.w	#$20,-(a7)
	trap	#1
	addq.l	#6,a7

	clr.w	-(a7)
	move.l	GlobalProgramSize,-(a7)
	move.w	#$31,-(a7)		; Ptermres
	trap	#1

;----------------------------------------
; boot_entry: Called from Stage-1 DMA / IDE boot sector at TEXT+4.
; Input: d7.b = (boot_acsi_id << 5) on ST/TT ACSI, or $10/$11 on Falcon IDE.
;        Supervisor mode already active.
;----------------------------------------
boot_entry:
	movem.l	d1-d7/a0-a6,-(a7)
	; Defense-in-depth: if Alternate is held, abort without installing
	move.w	d7,-(a7)		; preserve boot device ID across BIOS trap #13
	move.w	#-1,-(a7)
	move.w	#11,-(a7)		; BIOS Kbshift(-1)
	trap	#13
	addq.l	#4,a7
	move.w	(a7)+,d7
	btst.l	#3,d0			; Bit 3 = Alternate
	beq.s	.boot_proceed
	lea	MsgAltSkipped,a0
	bsr	PrintMsg
	movem.l	(a7)+,d1-d7/a0-a6
	rts

.boot_proceed:
	; Normalize boot_pref: bit 7 = valid flag, bits 4..0 = AHDI PUN ($00..$07, $08..$0E, $10..$11)
	move.b	d7,d0
	andi.b	#$FE,d0
	cmpi.b	#$10,d0			; Falcon IDE PUN ($10 Master / $11 Slave)?
	beq.s	.boot_pun_ok
	move.b	d7,d0
	andi.b	#$F8,d0
	cmpi.b	#$08,d0			; Falcon SCSI PUN ($08..$0F)?
	beq.s	.boot_pun_ok
	andi.b	#$E0,d7			; ACSI boot ID in bits 7..5
	lsr.b	#5,d7
.boot_pun_ok:
	ori.b	#$80,d7			; Set valid flag bit 7
	move.b	d7,boot_pref

	lea	MsgInit,a0
	bsr	PrintMsg

	move.l	$472.w,a0		; hdv_bpb
	cmpi.l	#INSTALL_MARKER,-10(a0)
	bne.s	.boot_install

	lea	MsgAlreadyInstalled,a0
	bsr	PrintMsg
	movem.l	(a7)+,d1-d7/a0-a6
	rts

.boot_install:
	bsr.s	InitDriverCommon
	tst.l	d0
	beq.s	.boot_done

	; Prefer first mounted FAT12/FAT16 drive for _bootdev (TOS cannot boot from FAT32)
	lea	sd_drive,a0
	lea	part_is_fat32,a1
	moveq	#MAX_MOUNTED_PARTS-1,d1
.find_boot_drv:
	move.w	(a0)+,d0
	bmi.s	.next_boot_drv
	tst.b	(a1)
	beq.s	.found_boot_drv
.next_boot_drv:
	addq.l	#1,a1
	dbra	d1,.find_boot_drv
	bra.s	.boot_done

.found_boot_drv:
	; Hold Control to keep C:..P: mounted while leaving _bootdev on A: (floppy/Gotek)
	move.w	d0,d6
	move.w	#-1,-(a7)
	move.w	#11,-(a7)		; BIOS Kbshift(-1)
	trap	#13
	addq.l	#4,a7
	btst.l	#2,d0			; Bit 2 = Control
	beq.s	.set_hd_boot
	lea	MsgCtrlBootA,a0
	bsr	PrintMsg
	bra.s	.boot_done

.set_hd_boot:
	move.w	d6,$446.w		; _bootdev = first mounted SD drive (C:)
	move.w	d6,-(a7)
	move.w	#$0E,-(a7)		; GEMDOS Dsetdrv
	trap	#1
	addq.l	#4,a7
.boot_done:
	movem.l	(a7)+,d1-d7/a0-a6
	rts

;----------------------------------------
; InitDriverCommon: Shared initialization for PRG and DMA boot modes.
; Returns d0.l = mounted partition count. Supervisor mode required.
;----------------------------------------
InitDriverCommon:
	; Detect machine type from _MCH cookie ($5A0.w): 0=ST, 1=STe, 2=TT, 3=Falcon
	clr.w	mch_type
	move.l	$5A0.w,d0		; _p_cookies
	beq.s	.mch_done
	movea.l	d0,a0
.mch_cookie_loop:
	move.l	(a0),d0
	beq.s	.mch_done		; end of cookie jar
	cmpi.l	#'_MCH',d0
	beq.s	.mch_found
	addq.l	#8,a0
	bra.s	.mch_cookie_loop
.mch_found:
	move.w	4(a0),mch_type
.mch_done:

	; Safely probe Atari IDE interface ($FFF00039) with temporary Bus Error hook
	clr.b	ide_present
	IFNE	ENABLE_IDE
	bsr	ProbeIdeBus
	ENDC

	; Detect EmuTOS vs Atari TOS and size BIOS cache buffers (_bufl) accordingly
	clr.b	is_emutos
	move.w	#1,max_log_scale
	movea.l	$4F2.w,a0		; _sysbase -> OSHEADER
	movea.l	8(a0),a1		; os_beg
	cmpi.l	#'ETOS',$2C(a1)		; EmuTOS magic in OSHEADER?
	bne.s	.atari_tos
	move.b	#1,is_emutos
	subi.l	#MAX_BCB_POOL_BYTES,GlobalProgramSize
	bra.s	.os_bcb_done
.atari_tos:
	move.w	#16,max_log_scale	; 8KB BCBs (32KB) for 512KB machines
	cmpi.l	#$100000,$42E.w		; phystop >= 1MB?
	bcs.s	.bcb_512k
	move.w	#32,max_log_scale	; 16KB BCBs (64KB) for >=1MB machines
	bra.s	.bcb_install
.bcb_512k:
	subi.l	#(MAX_BCB_POOL_BYTES/2),GlobalProgramSize
.bcb_install:
	bsr	InstallBigBCBs
.os_bcb_done:
	bsr	InstallEarlyTosFixes

	; Initialize all drive slots to -1 (unassigned)
	lea	sd_drive,a0
	moveq	#MAX_MOUNTED_PARTS-1,d0
.clr_drv_init:
	move.w	#-1,(a0)+
	dbra	d0,.clr_drv_init

	; Hook BIOS vectors immediately so ACC/PRG can locate driver
	bsr	HookupXbiosVectors
	bsr	InstallXhdiCookie

	; Mount card at boot
	move.b	#1,boot_verbose
	bsr	SD_Mount
	clr.b	boot_verbose

	; Ensure floppy drive select does not stay latched after boot on ST TOS < 2.06
	cmpi.w	#3,mch_type
	bhs.s	.skip_floppy_vbl
	movea.l	$4F2.w,a0		; _sysbase -> OSHEADER
	movea.l	8(a0),a0		; os_beg -> ROM OSHEADER
	cmpi.w	#$0206,2(a0)
	bhs.s	.skip_floppy_vbl
	bsr	InstallFloppyDeselectVbl
.skip_floppy_vbl:
	rts

	IFNE	ENABLE_IDE
;----------------------------------------
; ProbeIdeBus: Test whether IDE_STAT ($FFF0001D) and IDE_ALTSTAT ($FFF00039)
; are decoded without Bus Error ($0008.w). Probing $FFF0001D first safely
; detects CS0-only ST-IDE boards; probing $FFF00039 sets ide_has_altstat
; so CS1 accesses (IDE_ALTSTAT/IDE_DEVCTRL) are skipped when CS1 isn't decoded.
; Preserves all registers. Supervisor mode required.
;----------------------------------------
ProbeIdeBus:
	movem.l	d0-d3/a0-a1,-(a7)
	move.w	sr,d2
	ori.w	#$0700,sr		; mask interrupts during temporary vector swap
	move.l	$0008.w,d3		; save Bus Error vector
	movea.l	a7,a1			; save SP (handles 68000 & 68030 frame sizes)

	lea	.ide_berr_stat(pc),a0
	move.l	a0,$0008.w
	moveq	#0,d1
	tst.b	IDE_STAT		; probe $FFF0001D (decoded on all Atari IDE)
	nop				; synchronize bus error on 68030 pipeline
	moveq	#1,d1
	bra.s	.ide_stat_done
.ide_berr_stat:
	movea.l	a1,a7			; discard Bus Error exception frame
	moveq	#0,d1
.ide_stat_done:
	move.b	d1,ide_present
	clr.b	ide_has_altstat
	tst.b	d1
	beq.s	.ide_probe_done

	lea	.ide_berr_alt(pc),a0
	move.l	a0,$0008.w
	moveq	#0,d1
	tst.b	IDE_ALTSTAT		; probe $FFF00039 (CS1: Falcon / full ST-IDE)
	nop
	moveq	#1,d1
	bra.s	.ide_alt_done
.ide_berr_alt:
	movea.l	a1,a7			; discard Bus Error exception frame
	moveq	#0,d1
.ide_alt_done:
	move.b	d1,ide_has_altstat

.ide_probe_done:
	move.l	d3,$0008.w		; restore Bus Error vector
	move.w	d2,sr			; restore SR
	movem.l	(a7)+,d0-d3/a0-a1
	rts
	ENDC

;----------------------------------------
; InstallBigBCBs: Replace Atari TOS _bufl[0..1] chains with 4 larger BCBs
; (2 FAT/DIR + 2 DATA) sized to max_log_scale * 512 bytes.
; Clobbers d0-d1/a0-a1. Supervisor mode required.
;----------------------------------------
InstallBigBCBs:
	moveq	#0,d1
	move.w	max_log_scale,d1
	moveq	#9,d0
	lsl.l	d0,d1			; d1 = bytes per logical sector buffer

	lea	bcb_pool,a0
	lea	bcb_data,a1

	; Clear 4 * 20 = 80 bytes
	moveq	#(4*BCB_STRUCT_SIZE/4)-1,d0
.clr_bcb:
	clr.l	(a0)+
	dbra	d0,.clr_bcb

	lea	bcb_pool,a0
	; FAT/DIR BCB #0 (+0)
	lea	BCB_STRUCT_SIZE(a0),a1
	move.l	a1,(a0)			; b_link -> FAT #1
	move.w	#-1,4(a0)		; b_bufdrv = -1
	lea	bcb_data,a1
	move.l	a1,16(a0)		; b_bufr = bcb_data + 0

	; FAT/DIR BCB #1 (+20)
	lea	BCB_STRUCT_SIZE(a0),a0
	move.w	#-1,4(a0)		; b_link = 0, b_bufdrv = -1
	adda.l	d1,a1
	move.l	a1,16(a0)		; b_bufr = bcb_data + 1*d1

	; DATA BCB #0 (+40)
	lea	BCB_STRUCT_SIZE(a0),a0
	lea	BCB_STRUCT_SIZE(a0),a1
	move.l	a1,(a0)			; b_link -> DATA #1
	move.w	#-1,4(a0)
	lea	bcb_data,a1
	adda.l	d1,a1
	adda.l	d1,a1
	move.l	a1,16(a0)		; b_bufr = bcb_data + 2*d1

	; DATA BCB #1 (+60)
	lea	BCB_STRUCT_SIZE(a0),a0
	move.w	#-1,4(a0)		; b_link = 0, b_bufdrv = -1
	adda.l	d1,a1
	move.l	a1,16(a0)		; b_bufr = bcb_data + 3*d1

	lea	bcb_pool,a0
	move.l	a0,$4B2.w		; _bufl[0] = FAT/DIR chain
	lea	(2*BCB_STRUCT_SIZE)(a0),a0
	move.l	a0,$4B6.w		; _bufl[1] = DATA chain
	rts

;----------------------------------------
; InstallEarlyTosFixes
; Checks OS version via _sysbase ($4F2.w).
; If Atari TOS <= 1.02 ($0102) and not EmuTOS:
;   1. Expands GEMDOS 64-byte DND/OFD pool (40-folder bug fix)
;   2. Patches TRAP #1 Dfree ($36) to clear bogus $FFFF sign-extension
;----------------------------------------
InstallEarlyTosFixes:
	movem.l	d0-d2/a0-a4,-(a7)
	movea.l	$4F2.w,a0		; _sysbase -> OSHEADER copy
	movea.l	8(a0),a0		; os_beg -> ROM OSHEADER
	cmpi.l	#'ETOS',$2C(a0)		; skip EmuTOS
	beq.s	.early_done
	move.w	2(a0),d0		; os_version (BCD)
	cmpi.w	#$0102,d0		; Atari TOS 1.00 or 1.02?
	bhi.s	.early_done

	bsr.s	InstallFoldrPool
	bsr	InstallTrap1Fix

.early_done:
	movem.l	(a7)+,d0-d2/a0-a4
	rts

;----------------------------------------
; InstallFoldrPool
; Links FOLDR_BLOCKS 64-byte blocks into GEMDOS root[4] (+16 of _root).
; Entry: a0 = ROM OSHEADER, d0.w = os_version (<= $0102)
;----------------------------------------
InstallFoldrPool:
	cmpi.w	#$0102,d0
	blo.s	.tos100_root
	movea.l	$20(a0),a1		; TOS 1.02 os_root pointer
	bra.s	.have_root
.tos100_root:
	move.w	$1C(a0),d1		; os_conf (bits 1..7 = country)
	lsr.w	#1,d1
	andi.w	#$007F,d1
	cmpi.w	#4,d1			; Spain?
	bne.s	.tos100_std
	lea	$00007E0A,a1		; Spanish TOS 1.00 _root
	bra.s	.have_root
.tos100_std:
	lea	$000056FA,a1		; US/UK/DE/FR/SG/DK/FI TOS 1.00 _root
.have_root:
	cmpa.l	#$00000800,a1		; sanity check _root address
	blo.s	.foldr_done
	cmpa.l	#$00040000,a1
	bhs.s	.foldr_done

	lea	foldr_pool,a2
	movea.l	16(a1),a3		; existing root[4] head
	move.w	#(FOLDR_BLOCKS-1),d2
.foldr_loop:
	move.w	#4,(a2)+		; block size index = 4 (checked by xmfreblk)
	move.l	a3,(a2)			; o_link -> previous free block payload
	movea.l	a2,a3
	lea	(FOLDR_SLOT_SIZE-2)(a2),a2
	dbra	d2,.foldr_loop
	move.l	a3,16(a1)		; update root[4]
.foldr_done:
	rts

;========================================>
; Public API Table & Routines
; Located via pointer at -14(hdv_bpb)
; All API calls must be made in supervisor mode.
;

SD_API_Table:
	dc.l	INSTALL_MARKER		; +0: Magic
	dc.w	$010B			; +4: API ABI revision ($010B: +54 ide_byteswap ptr)
	dc.l	SD_Mount		; +6: Mount / Remount cards -> d0.l = partition count
	dc.l	SD_Unmount		; +10: Unmount all SD drives -> d0.l = 0
	dc.l	SD_ReadData		; +14: d0=sector, d1=count, a0=buf -> d0.l
	dc.l	SD_WriteData		; +18: d0=sector, d1=count, a0=buf -> d0.l
	dc.l	SD_ReadCapacity		; +22: -> d0.l = total sectors (0 on error)
	dc.l	sd_drive		; +26: Pointer to MAX_MOUNTED_PARTS words of drive numbers
	dc.l	sd_first_sector		; +30: Pointer to MAX_MOUNTED_PARTS longs of partition starts
	dc.l	sd_good_partition	; +34: Pointer to MAX_MOUNTED_PARTS bytes of active flags
	dc.l	sd_type			; +38: Pointer to unit type byte (0=none, 3=ACSI, 4=IDE)
	dc.l	sd_err			; +42: Pointer to last error byte (ERR_* above), v1.5+
	dc.l	sd_last_r1		; +46: Pointer to last ACSI status byte, v1.6+
	dc.l	SD_SelectTarget		; +50: v1.9+/v1.10: d0.w=-1 scan mask (0..7,16..17) or select
	IFNE	ENABLE_IDE
	dc.l	ide_byteswap		; +54: v1.11: Pointer to ide_byteswap[2] [Master, Slave]
	ELSE
	dc.l	0			; +54: IDE disabled in this build
	ENDC

;----------------------------------------
; SD_Unmount: Unmounts active SD partitions from _drvbits
; Preserves sd_type so subsequent raw sector I/O (e.g. sdpart.s DeleteAll) works.
;----------------------------------------
SD_Unmount:
	movem.l	d1-d2/a0-a2,-(a7)
	lea	sd_drive,a0
	lea	sd_good_partition,a1
	lea	sd_mediach_flag,a2
	move.l	$4C2.w,d0		; _drvbits
	moveq	#MAX_MOUNTED_PARTS-1,d2
.unloop:
	clr.b	(a1)+
	move.b	#2,(a2)+		; Mark media changed
	move.w	(a0),d1
	bmi.s	.skip
	bclr.l	d1,d0			; Remove drive bit from _drvbits
	move.w	#-1,(a0)
.skip:
	addq.l	#2,a0
	dbra	d2,.unloop
	move.l	d0,$4C2.w
	clr.l	pun_device_mask
	bsr	UpdatePunInfo
	movem.l	(a7)+,d1-d2/a0-a2
	moveq	#0,d0
	rts

;----------------------------------------
; SD_Mount: Scans ready ACSI (0..7) and IDE ($10..$11) units (or boot_pref first),
;           parses MBR/EBR/BPBs, mounts partitions into C:..P: (_drvbits).
; Returns d0.l = number of mounted partitions (0 if failed, see sd_err)
;----------------------------------------
SD_Mount:
	movem.l	d1-d7/a0-a6,-(a7)

	bsr	SD_Unmount		; Reset previous state
	clr.b	sd_err
	clr.b	sd_type
	clr.b	probe_saw_dev
	clr.b	mount_saw_ready
	move.b	#-1,mount_first_tgt
	move.b	#-1,mount_boot_id

	lea	sd_good_partition,a0
	lea	part_is_fat32,a1
	moveq	#MAX_MOUNTED_PARTS-1,d0
.clr_gp:
	clr.b	(a0)+
	clr.b	(a1)+
	dbra	d0,.clr_gp

	moveq	#0,d6			; d6.w = total mounted partition slots

	tst.b	boot_pref		; Bit 7 = valid boot PUN
	bpl.s	.no_boot_pref
	moveq	#0,d4
	move.b	boot_pref,d4
	andi.b	#$1F,d4
	btst	#4,d4
	bne.s	.boot_pref_ide
	btst	#3,d4
	bne.s	.boot_pref_scsi
	IFNE	ENABLE_ACSI
	cmpi.w	#3,mch_type
	beq.s	.no_boot_pref
	IFGE	ACSI_TARGET_ID
	cmpi.w	#ACSI_TARGET_ID,d4
	bne.s	.no_boot_pref
	ENDC
	move.b	d4,mount_boot_id
	bsr	.scan_one_target
	ENDC
	bra.s	.no_boot_pref
.boot_pref_scsi:
	IFNE	ENABLE_SCSI
	cmpi.w	#3,mch_type
	bne.s	.no_boot_pref
	move.b	d4,mount_boot_id
	bsr	.scan_one_target
	ENDC
	bra.s	.no_boot_pref
.boot_pref_ide:
	IFNE	ENABLE_IDE
	tst.b	ide_present
	beq.s	.no_boot_pref
	move.b	d4,mount_boot_id
	bsr	.scan_one_target
	ENDC
.no_boot_pref:

	IFNE	ENABLE_ACSI
	cmpi.w	#3,mch_type		; Falcon030 has no ACSI port
	beq.s	.acsi_scan_done
	IFGE	ACSI_TARGET_ID
	moveq	#ACSI_TARGET_ID,d4
	cmp.b	mount_boot_id,d4
	beq.s	.acsi_scan_done
	bsr	.scan_one_target
	ELSE
	moveq	#0,d4
.scan_acsi_loop:
	cmp.b	mount_boot_id,d4
	beq.s	.next_acsi_id		; Already probed boot target first
	bsr	.scan_one_target
.next_acsi_id:
	addq.w	#1,d4
	cmpi.w	#8,d4
	blo.s	.scan_acsi_loop
	ENDC
.acsi_scan_done:
	ENDC

	IFNE	ENABLE_SCSI
	cmpi.w	#3,mch_type		; Falcon030 NCR 5380 SCSI-2 IDs 0..6 (PUN $08..$0E)
	bne.s	.scsi_scan_done
	moveq	#$08,d4
.scan_scsi_loop:
	cmp.b	mount_boot_id,d4
	beq.s	.next_scsi_id
	bsr	.scan_one_target
.next_scsi_id:
	addq.w	#1,d4
	cmpi.w	#$0F,d4
	blo.s	.scan_scsi_loop
.scsi_scan_done:
	ENDC

	IFNE	ENABLE_IDE
	tst.b	ide_present
	beq.s	.ide_scan_done
	moveq	#$10,d4			; IDE Master ($10), then Slave ($11)
.scan_ide_loop:
	cmp.b	mount_boot_id,d4
	beq.s	.next_ide_id
	bsr	.scan_one_target
.next_ide_id:
	addq.w	#1,d4
	cmpi.w	#$12,d4
	blo.s	.scan_ide_loop
.ide_scan_done:
	ENDC

	; Check overall scan result across all targets
	tst.b	mount_saw_ready
	bne.s	.have_ready
	clr.b	sd_type
	tst.b	probe_saw_dev
	bne.s	.err_not_ready
	move.b	#ERR_CMD0,sd_err	; No ACSI/SCSI/IDE device responded
	bra	.mount_fail
.err_not_ready:
	move.b	#ERR_ACMD41,sd_err	; Target responded, no medium ready
	bra	.mount_fail

.have_ready:
	move.b	mount_first_tgt,cur_pun
	move.b	#3,sd_type
	btst.b	#4,cur_pun
	beq.s	.chk_ready_scsi
	move.b	#4,sd_type
	bra.s	.ready_type_ok
.chk_ready_scsi:
	btst.b	#3,cur_pun
	beq.s	.ready_type_ok
	move.b	#5,sd_type
.ready_type_ok:
	tst.w	d6
	bne.s	.have_parts
	move.b	#ERR_NO_PART,sd_err	; Ready card(s) found, no valid FAT partition
	bra	.mount_fail

.have_parts:
	tst.b	boot_verbose
	beq	.AssignDrives
	lea	MsgOK,a0
	bsr	PrintMsg
	bra	.AssignDrives

; Subroutine local to SD_Mount: probe PUN d4.b ($00..$07 or $10..$11) and mount its partitions
.scan_one_target:
	cmpi.w	#MAX_MOUNTED_PARTS,d6
	bhs	.scan_ret

	move.b	d4,cur_pun
	bsr	SD_ProbeUnit
	tst.l	d0
	bne	.scan_ret

	move.b	#1,mount_saw_ready
	moveq	#0,d0
	move.b	d4,d0
	move.l	pun_device_mask,d1
	bset.l	d0,d1
	move.l	d1,pun_device_mask
	move.b	#3,sd_type
	btst	#4,d4
	beq.s	.tgt_chk_scsi
	move.b	#4,sd_type
	bra.s	.tgt_type_ok
.tgt_chk_scsi:
	btst	#3,d4
	beq.s	.tgt_type_ok
	move.b	#5,sd_type
.tgt_type_ok:
	tst.b	mount_first_tgt
	bpl.s	.first_saved
	move.b	cur_pun,mount_first_tgt
.first_saved:
	IFNE	ENABLE_IDE
	btst	#4,d4
	beq.s	.read_sec0_raw
	moveq	#0,d0
	move.b	d4,d0
	andi.w	#1,d0
	lea	ide_byteswap,a0
	clr.b	0(a0,d0.w)		; Read sector 0 raw first to auto-detect byteswap
.read_sec0_raw:
	ENDC
	moveq	#0,d0
	moveq	#1,d1
	lea	data,a0
	bsr	SD_ReadData
	tst.l	d0
	beq.s	.sec0_read_ok
	bsr	.print_unit_msg_rderr
	bra	.scan_ret
.sec0_read_ok:
	IFNE	ENABLE_IDE
	btst	#4,d4
	beq.s	.sec0_ready
	lea	data+mbr_magic_word_w,a0
	bsr	LE_2_BE_W
	cmpi.w	#$55AA,d0		; Byte-swapped PC/Windows IDE media?
	bne.s	.sec0_ready
	moveq	#0,d0
	move.b	d4,d0
	andi.w	#1,d0
	lea	ide_byteswap,a0
	move.b	#1,0(a0,d0.w)
	lea	data,a0
	bsr	IDE_SwapBuffer256
.sec0_ready:
	ENDC

	lea	data,a1
	lea	mbr_magic_word_w(a1),a0
	bsr	LE_2_BE_W
	cmpi.w	#$AA55,d0
	beq.s	.has_mbr_sig
	lea	MsgUnformatted,a0
	bsr	.print_unit_msg
	bra	.scan_ret
.has_mbr_sig:

	clr.l	ext_base_lba
	lea	mbr_partition_offset(a1),a1
	lea	cur_first_sector,a2
	lea	cur_part_sectors,a3
	lea	cur_part_type,a4
	moveq	#0,d2			; valid primary partition count in MBR
	moveq	#mbr_n_partitions-1,d1
.checkPartition:
	clr.l	(a2)
	clr.l	(a3)
	clr.b	(a4)
	bsr	.check_part_entry
	tst.l	d0
	beq.s	.partfail
	cmpi.b	#$05,d3			; $05 = DOS Extended CHS
	beq.s	.found_ext
	cmpi.b	#$0F,d3			; $0F = DOS Extended LBA
	beq.s	.found_ext

	move.l	d0,(a2)
	move.l	tmp_part_sectors,(a3)
	move.b	d3,(a4)
	addq.w	#1,d2
	bra.s	.partfail

.found_ext:
	tst.l	ext_base_lba		; record first extended partition container
	bne.s	.partfail
	move.l	d0,ext_base_lba

.partfail:
	addq.l	#4,a2
	addq.l	#4,a3
	addq.l	#1,a4
	lea	mbr_partition_next(a1),a1
	dbra	d1,.checkPartition

	tst.w	d2
	bne.s	.mount_primaries
	tst.l	ext_base_lba
	bne.s	.scan_extended		; MBR has extended partition only (0 primary)
	lea	data+bpb_bytesPerSector_w,a0
	bsr	LE_2_BE_W
	cmpi.w	#512,d0
	beq	.tgt_superfloppy
	lea	MsgEmptyMBR,a0
	bsr	.print_unit_msg
	bra	.scan_ret

.mount_primaries:
	lea	cur_first_sector,a3
	moveq	#0,d5			; primary slot index 0..3
.readBPBs:
	cmpi.w	#MAX_MOUNTED_PARTS,d6
	bhs	.scan_ret
	move.l	(a3)+,d7
	beq.s	.nextPart
	move.w	d5,d0
	lsl.w	#2,d0
	lea	cur_part_sectors,a0
	move.l	0(a0,d0.w),tmp_part_sectors
	lea	cur_part_type,a0
	move.b	0(a0,d5.w),tmp_part_type
	bsr	.try_mount_lba
.nextPart:
	addq.w	#1,d5
	cmpi.w	#mbr_n_partitions,d5
	blo.s	.readBPBs

.scan_extended:
	move.l	ext_base_lba,d0
	beq	.scan_ret
	moveq	#31,d5			; cap EBR chain at 32 hops against corrupt loops
.ebr_loop:
	cmpi.w	#MAX_MOUNTED_PARTS,d6
	bhs	.scan_ret
	move.l	d0,cur_ebr_lba
	clr.l	next_ebr_lba

	moveq	#1,d1
	lea	data,a0
	bsr	SD_ReadData
	tst.l	d0
	bne	.scan_ret

	lea	data,a1
	lea	mbr_magic_word_w(a1),a0
	bsr	LE_2_BE_W
	cmpi.w	#$AA55,d0
	bne	.scan_ret

	; Entry 1 -> next EBR LBA (relative to ext_base_lba); extract before data is overwritten
	lea	mbr_partition_offset+mbr_partition_next(a1),a1
	bsr	.check_part_entry
	tst.l	d0
	beq.s	.ebr_entry0
	cmpi.b	#$05,d3
	beq.s	.ebr_has_next
	cmpi.b	#$0F,d3
	bne.s	.ebr_entry0
.ebr_has_next:
	add.l	ext_base_lba,d0
	bcs.s	.ebr_entry0		; overflow guard
	cmp.l	cur_ebr_lba,d0
	beq.s	.ebr_entry0		; self-loop guard
	move.l	d0,next_ebr_lba

.ebr_entry0:
	; Entry 0 -> logical partition LBA (relative to cur_ebr_lba)
	lea	data+mbr_partition_offset,a1
	bsr.s	.check_part_entry
	tst.l	d0
	beq.s	.ebr_next
	cmpi.b	#$05,d3
	beq.s	.ebr_next
	cmpi.b	#$0F,d3
	beq.s	.ebr_next
	add.l	cur_ebr_lba,d0
	bcs.s	.ebr_next		; overflow guard
	move.b	d3,tmp_part_type
	move.l	d0,d7
	bsr.s	.try_mount_lba

.ebr_next:
	move.l	next_ebr_lba,d0
	beq.s	.scan_ret
	dbra	d5,.ebr_loop
	rts

.tgt_superfloppy:
	cmpi.w	#MAX_MOUNTED_PARTS,d6
	bhs.s	.scan_ret
	clr.l	tmp_part_sectors
	move.b	#$06,tmp_part_type
	moveq	#0,d7
	bsr	.record_bpb_in_data
.scan_ret:
	rts

; Helper local to .scan_one_target:
; Validate 16-byte MBR/EBR partition entry at a1.
; Returns d0.l = relative start LBA (0 if invalid/empty), d3.b = partition type,
; and saves partition sector count in tmp_part_sectors. Clobbers a0.
.check_part_entry:
	lea	mbr_totalSectors_l(a1),a0
	bsr	LE_2_BE_L
	cmpi.l	#100,d0
	blo.s	.cpe_bad
	move.l	d0,tmp_part_sectors
	move.b	mbr_boot_type_b(a1),d0
	andi.b	#$7F,d0
	bne.s	.cpe_bad
	move.b	4(a1),d3
	beq.s	.cpe_bad
	lea	mbr_firstSector_l(a1),a0
	bsr	LE_2_BE_L
	rts
.cpe_bad:
	moveq	#0,d0
	rts

; Helper local to .scan_one_target:
; Read boot sector at d7.l into data and mount if valid FAT12/FAT16/FAT32 or Linux ($83).
; Preserves d4/d5/a3; updates d6 on mount.
.try_mount_lba:
	cmpi.b	#$83,tmp_part_type	; Linux ext2/3/4 (LNX) -> register for XHDI/MiNT
	beq.s	.mount_linux_part
	move.l	d7,d0
	moveq	#1,d1
	lea	data,a0
	bsr	SD_ReadData
	tst.l	d0
	beq.s	.record_bpb_in_data
	bsr	.print_unit_msg_rderr
	rts
.mount_linux_part:
	lea	MsgLinux,a0
	bsr	.print_unit_msg
	move.w	d6,d0
	mulu.w	#bpb_size_b,d0
	lea	tos_bpb,a4
	adda.w	d0,a4
	movea.l	a4,a0
	moveq	#bpb_size-1,d0
.clr_lnx_bpb:
	clr.w	(a0)+
	dbra	d0,.clr_lnx_bpb
	move.w	#512,(a4)		; recsiz = 512 for UpdatePunInfo
	lea	part_is_fat32,a0
	move.b	#1,0(a0,d6.w)		; non-TOS partition (hdv_bpb returns 0)
	bra.s	.tml_commit
.record_bpb_in_data:
	bsr.s	.print_unit_prefix
	move.w	d6,d0
	mulu.w	#bpb_size_b,d0
	lea	tos_bpb,a4
	adda.w	d0,a4
	bsr	CheckBPB
	tst.b	d0
	beq.s	.tml_done
.tml_commit:
	move.w	d6,d0
	lsl.w	#2,d0
	lea	sd_first_sector,a0
	move.l	d7,0(a0,d0.w)
	lea	part_num_sectors,a0
	move.l	tmp_part_sectors,0(a0,d0.w)
	lea	sd_good_partition,a0
	move.b	#1,0(a0,d6.w)
	lea	part_pun_id,a0
	move.b	cur_pun,0(a0,d6.w)
	lea	part_mbr_type,a0
	move.b	tmp_part_type,0(a0,d6.w)
	addq.w	#1,d6
.tml_done:
	rts

.print_unit_msg_rderr:
	lea	MsgReadErr,a0
.print_unit_msg:
	tst.b	boot_verbose
	beq.s	.pum_done
	move.l	a0,-(a7)
	bsr.s	.print_unit_prefix
	movea.l	(a7)+,a0
	bsr	PrintMsg
.pum_done:
	rts

.print_unit_prefix:
	tst.b	boot_verbose
	beq.s	.pup_done
	movem.l	d0-d2/a0-a2,-(a7)
	btst.b	#4,cur_pun
	bne.s	.pup_ide
	btst.b	#3,cur_pun
	bne.s	.pup_scsi
	lea	MsgUnitACSI,a0
	bsr	PrintMsg
	moveq	#0,d0
	move.b	cur_pun,d0
	andi.b	#$07,d0
	bra.s	.pup_num
.pup_scsi:
	lea	MsgUnitSCSI,a0
	bsr	PrintMsg
	moveq	#0,d0
	move.b	cur_pun,d0
	andi.b	#$07,d0
	bra.s	.pup_num
.pup_ide:
	lea	MsgUnitIDE,a0
	bsr	PrintMsg
	moveq	#0,d0
	move.b	cur_pun,d0
	andi.b	#$01,d0
.pup_num:
	addi.w	#'0',d0
	move.w	d0,-(a7)
	move.w	#$02,-(a7)		; Cconout
	trap	#1
	addq.l	#4,a7
	lea	MsgColonSpace,a0
	bsr	PrintMsg
	movem.l	(a7)+,d0-d2/a0-a2
.pup_done:
	rts

.AssignDrives:
	lea	sd_drive,a0
	lea	sd_good_partition,a1
	lea	sd_mediach_flag,a2

	move.l	$4C2.w,d0		; _drvbits
	moveq	#2,d1			; Assign starting from C: (2)
	moveq	#0,d6			; Count actually assigned drives
	moveq	#MAX_MOUNTED_PARTS-1,d2
.next_part:
	tst.b	(a1)+
	bne.s	.next_drive
	move.w	#-1,(a0)+
	clr.b	(a2)+
	bra.s	.nxt
.next_drive:
	cmpi.w	#16,d1			; TOS supports A:..P: (0..15)
	bhs.s	.no_drive_left
	btst.l	d1,d0
	beq.s	.drive_available
	addq.w	#1,d1
	bra.s	.next_drive
.no_drive_left:
	move.w	#-1,(a0)+
	clr.b	-1(a1)
	clr.b	(a2)+
	bra.s	.nxt
.drive_available:
	move.w	d1,(a0)+
	bset.l	d1,d0
	move.b	#2,(a2)+		; Set MEDIAMAYBECHANGED (2)
	addq.w	#1,d1
	addq.w	#1,d6
.nxt:
	dbra	d2,.next_part

	move.l	d0,$4C2.w
	bsr	UpdatePunInfo

	tst.b	boot_verbose
	beq.s	.done_mount
	lea	MsgHook,a0
	bsr	PrintMsg
.done_mount:
	moveq	#0,d0
	move.w	d6,d0
	movem.l	(a7)+,d1-d7/a0-a6
	rts

.mount_fail:
	tst.b	boot_verbose
	beq.s	.silent_fail
	lea	MsgNoDisk,a0
	cmpi.b	#ERR_CMD0,sd_err
	beq.s	.pr_mfail
	lea	MsgNotReady,a0
	cmpi.b	#ERR_ACMD41,sd_err
	beq.s	.pr_mfail
	lea	MsgNoParts,a0
.pr_mfail:
	bsr	PrintMsg
.silent_fail:
	clr.b	sd_type
	clr.l	pun_device_mask
	moveq	#0,d0
	movem.l	(a7)+,d1-d7/a0-a6
	rts

;----------------------------------------
; SD_ReadCapacity: Dispatch to ACSI or IDE capacity query for cur_pun.
; Returns d0.l = total sectors (0 on error)
;----------------------------------------
SD_ReadCapacity:
	movem.l	d1-d5/a0-a3,-(a7)
	tst.b	sd_type
	bne.s	.inited
	bsr	SD_Init
	tst.b	d0
	bne.s	.cap_fail
.inited:
	btst.b	#4,cur_pun
	bne.s	.cap_ide
	btst.b	#3,cur_pun
	bne.s	.cap_scsi
	IFNE	ENABLE_ACSI
	bra	ACSI_ReadCapacity
	ELSE
	bra.s	.cap_fail
	ENDC
.cap_scsi:
	IFNE	ENABLE_SCSI
	bra	SCSI_ReadCapacity
	ELSE
	bra.s	.cap_fail
	ENDC
.cap_ide:
	IFNE	ENABLE_IDE
	bra	IDE_ReadCapacity
	ENDC
.cap_fail:
	moveq	#0,d0
	movem.l	(a7)+,d1-d5/a0-a3
	rts

	IFNE	ENABLE_ACSI
ACSI_ReadCapacity:
	lea	dma_bounce_buf,a1
	clr.l	(a1)
	clr.l	4(a1)

	lea	CMD_READ_CAPACITY,a0
	moveq	#11,d0			; $1F + 10-byte CDB
	moveq	#1,d1			; DMA sector count = 1
	move.w	#$0400,d2		; DMA read, keep flock locked for FIFO flush
	bsr	ACSI_Transfer
	tst.l	d0
	bne.s	.acsi_cap_fail

	; Flush the 16-byte Atari DMA FIFO (READ CAPACITY only sends 8 bytes)
	; using a chained INQUIRY without resetting the FIFO or DMA address.
	lea	CMD_INQUIRY,a0
	moveq	#6,d0
	moveq	#1,d1
	move.w	#$0200,d2		; bit 9: chain DMA, release flock on exit
	bsr	ACSI_Transfer
	tst.l	d0
	bne.s	.acsi_cap_fail

	lea	dma_bounce_buf,a0
	cmpi.l	#512,4(a0)		; verify 512-byte sector size
	bne.s	.acsi_cap_fail
	move.l	(a0),d0			; big-endian Last LBA
	addq.l	#1,d0			; total_sectors = Last LBA + 1
	beq.s	.acsi_cap_fail		; guard against $FFFFFFFF overflow
	movem.l	(a7)+,d1-d5/a0-a3
	rts

.acsi_cap_fail:
	moveq	#0,d0
	movem.l	(a7)+,d1-d5/a0-a3
	rts
	ENDC

;-------------------------------

CheckBPB:
	movem.l	d1-d7/a0-a6,-(a7)
	tst.b	boot_verbose
	beq.s	.no_bpb_msg
	lea	MsgBPB,a0
	bsr	PrintMsg
.no_bpb_msg:

	lea	data,a1

	lea	mbr_magic_word_w(a1),a0
	bsr	LE_2_BE_W
	cmpi.w	#$AA55,d0
	bne	.BPBfail

	; Compute partition index 0..MAX_MOUNTED_PARTS-1 from a4 -> part_info pointer a3
	move.l	a4,d0
	subi.l	#tos_bpb,d0
	divu.w	#bpb_size_b,d0
	ext.l	d0
	lsl.l	#5,d0			; * PART_INFO_SIZE (32)
	lea	part_info,a3
	adda.l	d0,a3

	lea	bpb_bytesPerSector_w(a1),a0
	bsr	LE_2_BE_W
	cmpi.w	#512,d0			; Physical SD sector size must be 512
	bne	.BPBfail

	moveq	#0,d3
	move.b	bpb_sectorsPerCluster_b(a1),d3	; d3 = clsiz_phys
	beq	.BPBfail
	cmpi.w	#128,d3			; FAT32 allows up to 128 sectors/cluster
	bhi	.BPBfail
	move.w	d3,d1
	subq.w	#1,d1
	and.w	d3,d1			; power-of-2 check
	bne	.BPBfail

	moveq	#0,d0
	move.b	bpb_fatCount_b(a1),d0	; fat_count (1 or 2)
	beq	.BPBfail
	cmpi.w	#2,d0
	bhi	.BPBfail
	movea.w	d0,a5			; a5 = fat_count

	lea	bpb_reservedSectorCount_w(a1),a0
	bsr	LE_2_BE_W
	tst.w	d0
	beq	.BPBfail
	move.w	d0,d7			; d7 = resvd_phys

	lea	bpb_rootDirEntryCount_w(a1),a0
	bsr	LE_2_BE_W
	move.w	d0,d5
	lea	bpb_sectorsPerFat16_w(a1),a0
	bsr	LE_2_BE_W
	move.w	d0,d6

	tst.w	d5
	bne.s	.not_fat32_hdr
	tst.w	d6
	beq	.checkFAT32		; rootDirEnt==0 && fatsz16==0 -> FAT32 candidate
	bra	.BPBfail
.not_fat32_hdr:
	tst.w	d6
	beq	.BPBfail
	cmpi.w	#64,d3			; FAT12/16: clsizb <= 32768 (fits 16-bit BPB.clsizb)
	bhi	.BPBfail

	moveq	#0,d0
	move.w	d5,d0
	lsl.l	#5,d0
	addi.l	#511,d0
	moveq	#9,d1
	lsr.l	d1,d0
	move.w	d0,d5			; d5 = rdlen_phys

	moveq	#0,d0
	lea	bpb_totalSectors16_w(a1),a0
	bsr	LE_2_BE_W
	tst.w	d0
	bne.s	.tsect16
	lea	bpb_totalSectors32_l(a1),a0
	bsr	LE_2_BE_L
.tsect16:
	move.l	d0,d4			; d4 = total_phys

	; data_off_phys = resvd_phys + fat_count * fsiz_phys + rdlen_phys
	moveq	#0,d2
	move.w	a5,d2
	mulu.w	d6,d2
	moveq	#0,d0
	move.w	d7,d0
	add.l	d0,d2
	move.w	d5,d0
	add.l	d0,d2
	cmpi.l	#65535,d2		; metadata offsets stored as 16-bit unsigned words
	bhi	.BPBfail
	movea.l	d2,a6			; a6 = data_off_phys

	move.l	d4,d0
	sub.l	d2,d0
	bls	.BPBfail

	move.l	d3,-(a7)		; DivU32ByPowerOfTwo clobbers d2/d3
	move.w	d3,d1
	bsr	DivU32ByPowerOfTwo
	move.l	(a7)+,d3

	cmpi.l	#MAX_FAT16_CLUSTERS,d0
	ble.w	.checkFAT16

	lea	MsgNotF16,a0
	bra	.fail

.checkFAT32:
	lea	bpb_totalSectors16_w(a1),a0
	bsr	LE_2_BE_W
	tst.w	d0
	bne	.BPBfail
	lea	bpb_totalSectors32_l(a1),a0
	bsr	LE_2_BE_L
	cmpi.l	#65535,d0
	bls	.BPBfail
	move.l	d0,d4			; d4 = total32
	lea	bpb_sectorsPerFat32_l(a1),a0
	bsr	LE_2_BE_L
	tst.l	d0
	beq	.BPBfail
	move.l	d0,d2			; d2 = fatsz32
	cmpa.w	#2,a5
	bne.s	.f32_onefat
	add.l	d2,d2
	bcs	.BPBfail
.f32_onefat:
	moveq	#0,d0
	move.w	d7,d0
	add.l	d0,d2
	bcs	.BPBfail
	move.l	d4,d0
	sub.l	d2,d0
	bls	.BPBfail
	move.l	d3,-(a7)
	move.w	d3,d1
	bsr	DivU32ByPowerOfTwo
	move.l	(a7)+,d3
	cmpi.l	#MAX_FAT16_CLUSTERS,d0
	ble	.BPBfail

	move.l	a3,d0
	subi.l	#part_info,d0
	lsr.l	#5,d0
	lea	part_is_fat32,a0
	move.b	#1,0(a0,d0.w)

	movea.l	a4,a2
	moveq	#bpb_size-1,d0
.clr_f32_bpb:
	clr.w	(a2)+
	dbra	d0,.clr_f32_bpb
	move.w	#512,(a4)		; recsiz = 512 for UpdatePunInfo
	move.w	#1,16(a4)		; b_flags = B_16

	lea	MsgF32,a0
	bra	.no_fmsg_chk

.checkFAT16:
	move.l	d0,d4			; d4 = numcl

	; Choose smallest power-of-2 scale S in [1 .. min(max_log_scale, clsiz_phys)]
	; such that total_log <= 32760 (signed 16-bit recno safe).
	; Note: EmuTOS sets max_log_scale = 1, forcing S = 1.
	move.w	max_log_scale,d2
	cmp.w	d3,d2
	bls.s	.cap_ok
	move.w	d3,d2
.cap_ok:
	move.w	d2,-(a7)		; cap on stack
	moveq	#1,d0			; d0 = S
	moveq	#0,d1			; d1 = shift

.try_scale:
	bsr	.compute_scaled_layout	; returns total_log in d2.l
	tst.b	is_emutos
	bne.s	.scale_chosen
	cmpi.l	#32760,d2
	bls.s	.scale_chosen
	add.w	d0,d0
	addq.w	#1,d1
	cmp.w	(a7),d0
	bls.s	.try_scale

	; Fallback: try max allowed S (= cap) with unsigned < 65530 limit
	lsr.w	#1,d0
	subq.w	#1,d1
	bsr	.compute_scaled_layout
	cmpi.l	#65530,d2
	bls.s	.scale_chosen
	addq.l	#2,a7
	bra	.BPBfail

.scale_chosen:
	addq.l	#2,a7
	move.w	d0,p_scale_w(a3)
	move.w	d1,p_shift_w(a3)

	cmpi.w	#1,d0
	bne.s	.build_scaled
	move.w	d7,d2			; L_resvd = resvd_phys
	move.w	d6,-(a7)		; L_fsiz = fsiz_phys
	move.w	d5,-(a7)		; L_rdlen = rdlen_phys
	bra.s	.fill_structs
.build_scaled:
	move.w	d0,d2
	subq.w	#1,d2			; S - 1
	moveq	#0,d0
	move.w	d6,d0
	add.w	d2,d0
	lsr.w	d1,d0			; L_fsiz
	move.w	d0,-(a7)
	moveq	#0,d0
	move.w	d5,d0
	add.w	d2,d0
	lsr.w	d1,d0			; L_rdlen
	move.w	d0,-(a7)
	moveq	#1,d2			; L_resvd = 1

.fill_structs:
	; Stack: (sp)=L_rdlen.w, 2(sp)=L_fsiz.w; d1=shift, d2=L_resvd
	movea.l	a4,a2

	; recsiz = 512 << shift
	move.w	#512,d0
	lsl.w	d1,d0
	move.w	d0,(a2)+

	; clsiz = clsiz_phys >> shift
	move.w	d3,d0
	lsr.w	d1,d0
	move.w	d0,(a2)+

	; clsizb = clsiz_phys * 512
	move.w	d3,d0
	moveq	#9,d1
	lsl.w	d1,d0
	move.w	d0,(a2)+

	; rdlen = L_rdlen
	move.w	(a7),d0
	move.w	d0,(a2)+

	; fsiz = L_fsiz
	move.w	2(a7),d1
	move.w	d1,(a2)+

	; fatrec = L_resvd + (fat_count==2 ? L_fsiz : 0)
	cmpa.w	#2,a5
	bne.s	.one_fat_rec
	add.w	d1,d2
.one_fat_rec:
	move.w	d2,(a2)+
	moveq	#0,d0
	move.w	d2,d0
	move.l	d0,p_l_fat2_l(a3)

	; L_root_start = fatrec + L_fsiz
	add.w	d1,d2
	moveq	#0,d0
	move.w	d2,d0
	move.l	d0,p_l_root_l(a3)

	; datrec = L_root_start + L_rdlen
	add.w	(a7),d2
	move.w	d2,(a2)+
	moveq	#0,d0
	move.w	d2,d0
	move.l	d0,p_l_data_l(a3)

	addq.l	#4,a7

	; numcl & b_flags
	move.w	d4,(a2)+
	lea	MsgF16,a0
	moveq	#1,d1
	cmpi.l	#MAX_FAT12_CLUSTERS,d4
	bgt.s	.FAT16
	lea	MsgF12,a0
	moveq	#0,d1
.FAT16:
	cmpa.w	#1,a5
	bne.s	.flags_done
	ori.w	#2,d1			; B_1FAT
.flags_done:
	move.w	d1,(a2)

	; Populate physical region bounds in part_info(a3)
	move.w	d7,p_fat1_off_w(a3)
	move.w	d7,d0
	add.w	d6,d0
	move.w	d0,p_fat1_end_w(a3)
	cmpa.w	#2,a5
	beq.s	.two_fats_phys
	move.w	d7,p_fat2_off_w(a3)
	move.w	d0,p_fat2_end_w(a3)
	bra.s	.root_phys
.two_fats_phys:
	move.w	d0,p_fat2_off_w(a3)
	add.w	d6,d0
	move.w	d0,p_fat2_end_w(a3)
.root_phys:
	move.w	d0,p_root_off_w(a3)
	add.w	d5,d0
	move.w	d0,p_root_end_w(a3)
	move.l	a6,p_data_off_l(a3)

.no_fmsg_chk:
	tst.b	boot_verbose
	beq.s	.no_fmsg
	bsr	PrintMsg
.no_fmsg:
	movem.l	(a7)+,d1-d7/a0-a6
	moveq	#1,d0
	rts

.BPBfail:
	lea	MsgBadBPB,a0
.fail:
	tst.b	boot_verbose
	beq.s	.no_emsg
	bsr	PrintMsg
.no_emsg:
	movem.l	(a7)+,d1-d7/a0-a6
	moveq	#0,d0
	rts

; Helper for CheckBPB:
; Input: d0=S, d1=shift, d3=clsiz_phys, d4.l=numcl, d5=rdlen_phys, d6=fsiz_phys,
;        a5=fat_count, a6=data_off_phys
; Output: d2.l = total_log. Preserves d0, d1, d3-d7, a0-a6.
.compute_scaled_layout:
	movem.l	d0-d1/d3,-(a7)
	cmpi.w	#1,d0
	bne.s	.csl_scaled
	move.l	a6,d2			; L_datrec = data_off_phys
	bra.s	.csl_data
.csl_scaled:
	move.w	d0,d3			; d3 = S (temp)
	subq.w	#1,d3			; d3 = S - 1
	moveq	#0,d2
	move.w	d6,d2
	add.w	d3,d2
	lsr.w	d1,d2			; L_fsiz
	cmpa.w	#2,a5
	bne.s	.csl_onefat
	add.w	d2,d2
.csl_onefat:
	addq.w	#1,d2			; + L_resvd(1)
	moveq	#0,d0
	move.w	d5,d0
	add.w	d3,d0
	lsr.w	d1,d0			; L_rdlen
	add.l	d0,d2			; d2 = L_datrec
	move.l	8(a7),d3		; restore clsiz_phys from stack
.csl_data:
	move.w	d3,d0
	lsr.w	d1,d0			; L_clsiz = clsiz_phys >> shift
	mulu.w	d4,d0			; numcl * L_clsiz (32-bit unsigned)
	add.l	d0,d2			; total_log
	movem.l	(a7)+,d0-d1/d3
	rts

;========================================>
; Transport Dispatch & Shared Helpers
;

;----------------------------------------
; Copy512Bytes: Copy 512 bytes from a0 to a1.
; Output: a0 and a1 advanced by 512. Clobbers d0/a0-a1.
;----------------------------------------
Copy512Bytes:
	move.w	#511,d0
.cp512_loop:
	move.b	(a0)+,(a1)+
	dbra	d0,.cp512_loop
	rts

;----------------------------------------
; SD_ReadData: Read physical sectors via active ACSI or IDE backend.
; Input:  d0.l = start physical LBA, d1.w = sector count, a0.l = buffer
; Output: d0.l = 0 on success, -1 on error
;----------------------------------------
SD_ReadData:
	tst.w	d1
	bgt.s	.do_read
	moveq	#0,d0
	rts
.do_read:
	movem.l	d3-d7/a2-a4,-(a7)
	moveq	#0,d7			; d7.w = $0000 (read)
	bra.s	SD_RwCommon

;----------------------------------------
; SD_WriteData: Write physical sectors via active ACSI or IDE backend.
; Input:  d0.l = start physical LBA, d1.w = sector count, a0.l = buffer
; Output: d0.l = 0 on success, -1 on error
;----------------------------------------
SD_WriteData:
	tst.w	d1
	bgt.s	.do_write
	moveq	#0,d0
	rts
.do_write:
	movem.l	d3-d7/a2-a4,-(a7)
	move.w	#$0100,d7		; d7.w = $0100 (write)

SD_RwCommon:
	; Auto-reinitialize if unmounted / not yet initialized
	tst.b	sd_type
	bne.s	.rw_ready
	movem.l	d0-d1/a0,-(a7)
	bsr	SD_Init
	move.b	d0,d2
	movem.l	(a7)+,d0-d1/a0
	tst.b	d2
	bne.s	sd_rw_fail
.rw_ready:
	btst.b	#4,cur_pun
	bne.s	.rw_ide
	btst.b	#3,cur_pun
	bne.s	.rw_scsi
	IFNE	ENABLE_ACSI
	bra	ACSI_RwCommon
	ELSE
	bra.s	sd_rw_fail
	ENDC
.rw_scsi:
	IFNE	ENABLE_SCSI
	bra	SCSI_RwCommon
	ELSE
	bra.s	sd_rw_fail
	ENDC
.rw_ide:
	IFNE	ENABLE_IDE
	bra	IDE_RwCommon
	ELSE
	bra.s	sd_rw_fail
	ENDC
sd_rw_fail:
	moveq	#-1,d0
	movem.l	(a7)+,d3-d7/a2-a4
	rts
sd_rw_ok:
	moveq	#0,d0
	movem.l	(a7)+,d3-d7/a2-a4
	rts

;----------------------------------------
; SD_ProbeUnit: Probe current cur_pun ($00..$07 ACSI, $08..$0E SCSI, $10..$11 IDE).
; Sets probe_saw_dev = 1 if any device answered.
; Returns d0.l = 0 (Z=1) if ready, -1 (Z=0) otherwise. Preserves d3-d7/a2-a6.
;----------------------------------------
SD_ProbeUnit:
	btst.b	#4,cur_pun
	bne.s	.probe_ide
	btst.b	#3,cur_pun
	bne.s	.probe_scsi
	IFNE	ENABLE_ACSI
	bra	ACSI_ProbeUnit
	ELSE
	moveq	#-1,d0
	rts
	ENDC
.probe_scsi:
	IFNE	ENABLE_SCSI
	bra	SCSI_ProbeUnit
	ELSE
	moveq	#-1,d0
	rts
	ENDC
.probe_ide:
	IFNE	ENABLE_IDE
	bra	IDE_ProbeUnit
	ELSE
	moveq	#-1,d0
	rts
	ENDC

;========================================>
; Shared DMA / MFP GPIP Hardware Helpers (ACSI + SCSI)
;
	IFNE	ENABLE_ACSI+ENABLE_SCSI

;----------------------------------------
; ACSI_WaitIrq: Poll MFP GPIP bit 5 (active-low _IRQ) with _hz_200 timeout.
; Input:  d0.l = timeout in 200 Hz ticks (5 ms each)
; Output: d0.l = 0 (Z=1) on _IRQ asserted, -1 (Z=0) on timeout
; Clobbers d0. Supervisor mode required.
;----------------------------------------
ACSI_WaitIrq:
	movem.l	d1-d2,-(a7)
	move.l	HZ_200.w,d1		; start tick
.wait:
	btst.b	#ACSI_IRQ_BIT,GPIP_MFP.w
	beq.s	.ok
	move.l	HZ_200.w,d2
	sub.l	d1,d2			; wrap-safe elapsed ticks
	cmp.l	d0,d2
	blo.s	.wait
	moveq	#-1,d0
	movem.l	(a7)+,d1-d2
	rts
.ok:
	moveq	#0,d0
	movem.l	(a7)+,d1-d2
	rts

;----------------------------------------
; DMA_RwCommon: Shared ST-RAM (< phystop, even) chunked DMA + 1-sector bounce loop
; for both ACSI and Falcon NCR 5380 SCSI.
; Entered from SD_RwCommon with d3-d7/a2-a4 saved on stack.
;----------------------------------------
ACSI_RwCommon:
SCSI_RwCommon:
	move.l	d0,d6			; d6.l = current LBA
	move.w	d1,d5			; d5.w = remaining sectors
	movea.l	a0,a4			; a4.l = caller buffer

	; Use 1-sector bounce path if caller buffer is odd or outside ST-RAM (>= phystop)
	move.l	a4,d0
	btst	#0,d0
	bne.s	.dma_bounce_lp
	cmp.l	$42E.w,d0
	bhs.s	.dma_bounce_lp

	; Direct ST-RAM word-aligned DMA path (chunks of up to 128 sectors)
.dma_direct_lp:
	move.w	d5,d3
	cmpi.w	#ACSI_MAX_CHUNK,d3
	bls.s	.dma_chunk_ok
	move.w	#ACSI_MAX_CHUNK,d3
.dma_chunk_ok:
	movea.l	a4,a0
	bsr.s	.dma_do_chunk
	tst.l	d0
	bne	sd_rw_fail

	moveq	#0,d0
	move.w	d3,d0
	add.l	d0,d6			; advance LBA
	moveq	#9,d1
	lsl.l	d1,d0
	adda.l	d0,a4			; advance buffer by chunk * 512
	sub.w	d3,d5
	bne.s	.dma_direct_lp
	bra	sd_rw_ok

	; Bounce path: 1 sector at a time through dma_bounce_buf
.dma_bounce_lp:
	moveq	#1,d3
	tst.w	d7
	beq.s	.dma_bounce_rd

	; Write: copy 512 bytes from caller (a4)+ to dma_bounce_buf, then DMA write
	movea.l	a4,a0
	lea	dma_bounce_buf,a1
	bsr	Copy512Bytes
	movea.l	a0,a4

	lea	dma_bounce_buf,a0
	bsr.s	.dma_do_chunk
	tst.l	d0
	bne	sd_rw_fail
	bra.s	.dma_bounce_nx

.dma_bounce_rd:
	; Read: DMA read 1 sector into dma_bounce_buf, then copy 512 bytes to (a4)+
	lea	dma_bounce_buf,a0
	bsr.s	.dma_do_chunk
	tst.l	d0
	bne	sd_rw_fail

	lea	dma_bounce_buf,a0
	movea.l	a4,a1
	bsr	Copy512Bytes
	movea.l	a1,a4

.dma_bounce_nx:
	addq.l	#1,d6
	subq.w	#1,d5
	bne.s	.dma_bounce_lp
	bra	sd_rw_ok

.dma_do_chunk:
	btst.b	#3,cur_pun
	bne.s	.ddc_scsi
	IFNE	ENABLE_ACSI
	bra	ACSI_RwChunk
	ELSE
	moveq	#-1,d0
	rts
	ENDC
.ddc_scsi:
	IFNE	ENABLE_SCSI
	bra	SCSI_RwChunk
	ELSE
	moveq	#-1,d0
	rts
	ENDC

	ENDC				; ENABLE_ACSI+ENABLE_SCSI

;========================================>
; ACSI DMA Hardware Layer
;
	IFNE	ENABLE_ACSI

;----------------------------------------
; ACSI_Transfer: Execute an ACSI command with optional DMA and chaining.
; Input:
;   a0.l = command bytes (byte 0 has opcode/escape without target ID)
;   a1.l = ST-RAM DMA buffer (even, < $01000000; unused if d1.w==0 or chain)
;   d0.w = command byte count (>= 2, e.g. 6 or 11)
;   d1.w = DMA sector count (0 = no DMA, 1..128)
;   d2.w = flags:
;          bit 8 ($0100): 1 = write (RAM->ACSI), 0 = read (ACSI->RAM)
;          bit 9 ($0200): 1 = chain DMA (skip FIFO reset / addr / sector count)
;          bit 10 ($0400): 1 = keep FLOCK ($43E) locked on success (for chained flush)
; Output:
;   d0.l = ACSI status byte (0..255) on success, or -1 on timeout
;   sd_last_r1 = status byte (or $FF on timeout)
; Preserves d3-d7/a2-a6. Supervisor mode required.
;----------------------------------------
ACSI_Transfer:
	movem.l	d3-d6/a2-a3,-(a7)
	st	FLOCK.w			; Lock floppy VBL before touching DMA

	lea	DMA_DATA.w,a2
	lea	DMA_CTRL.w,a3
	move.w	d0,d5			; d5.w = cmd_len
	move.w	d1,d4			; d4.w = sector count
	move.w	d2,d6			; d6.w = flags

	tst.w	d4
	beq.s	.no_dma_init
	btst	#9,d6			; Chain DMA?
	bne.s	.no_dma_init

	; Toggle write/read bit to clear 16-byte DMA FIFO before sector count
	btst	#8,d6
	bne.s	.fifo_wr
	move.w	#$0190,(a3)		; Read: $0190 -> $0090
	move.w	#$0090,(a3)
	bra.s	.set_dma_addr
.fifo_wr:
	move.w	#$0090,(a3)		; Write: $0090 -> $0190
	move.w	#$0190,(a3)

.set_dma_addr:
	move.l	a1,d0
	move.b	d0,DMA_BASE_L.w
	lsr.l	#8,d0
	move.b	d0,DMA_BASE_M.w
	lsr.w	#8,d0
	move.b	d0,DMA_BASE_H.w

	move.w	d4,(a2)			; Set DMA sector count

.no_dma_init:
	move.w	d6,d3
	andi.w	#$0100,d3		; Keep R/W direction bit
	ori.w	#$0088,d3		; Assert A1=0 (first command byte)
	move.w	d3,(a3)

	moveq	#0,d0
	move.b	cur_pun,d0
	andi.b	#$07,d0
	lsl.b	#5,d0			; Target ID in bits 7..5 (private to ACSI)
	or.b	(a0)+,d0
	move.w	d0,(a2)			; Send byte 0

	ori.w	#$0002,d3		; Deassert A1 (A1=1 for remaining bytes)
	move.w	d3,(a3)

	moveq	#ACSI_CMD_TIMEOUT,d0
	bsr	ACSI_WaitIrq
	bne.s	.timeout

	subq.w	#3,d5			; Middle bytes: cmd_len - 2 (dbra count)
	bmi.s	.last_byte
.cmd_loop:
	moveq	#0,d0
	move.b	(a0)+,d0
	move.w	d0,(a2)
	moveq	#ACSI_CMD_TIMEOUT,d0
	bsr	ACSI_WaitIrq
	bne.s	.timeout
	dbra	d5,.cmd_loop

.last_byte:
	moveq	#0,d0
	move.b	(a0)+,d0
	move.w	d0,(a2)			; Send final command byte

	tst.w	d4
	beq.s	.wait_status
	andi.w	#$0100,d3		; Clear bit 7 ($0000/$0100) to enable DMA
	move.w	d3,(a3)

.wait_status:
	move.l	#ACSI_DMA_TIMEOUT,d0
	bsr	ACSI_WaitIrq
	bne.s	.timeout

	ori.w	#$008A,d3		; Disable DMA, select ACSI status byte
	move.w	d3,(a3)
	move.w	(a2),d0
	andi.l	#$000000FF,d0
	move.b	d0,sd_last_r1

	tst.l	d0
	bne.s	.unlock_flock
	btst	#10,d6			; Keep FLOCK locked only on status=0 for chained flush
	bne.s	.done_locked
.unlock_flock:
	move.w	#$0080,(a3)		; Restore FDC status reg select before unlocking FLOCK
	clr.w	FLOCK.w
.done_locked:
	movem.l	(a7)+,d3-d6/a2-a3
	rts

.timeout:
	move.w	#$0080,(a3)		; Disable DMA on timeout
	move.b	#$FF,sd_last_r1
	moveq	#-1,d0
	clr.w	FLOCK.w			; Always unlock FLOCK on error
	movem.l	(a7)+,d3-d6/a2-a3
	rts

;----------------------------------------
; ACSI_RwChunk: Execute one DMA read or write chunk (1..128 sectors).
; Input:
;   d6.l = physical LBA
;   d3.w = sector count (1..128)
;   a0.l = ST-RAM buffer (word-aligned, < $01000000)
;   d7.w = $0000 (read) or $0100 (write)
; Output:
;   d0.l = 0 on success, -1 on error
; Preserves d3-d7/a3-a6 (clobbers d0-d2/a0-a2).
;----------------------------------------
ACSI_RwChunk:
	movea.l	a0,a1			; a1 = DMA buffer
	lea	acsi_cmd_buf,a2

	cmpi.l	#$200000,d6		; LBA >= $200000 requires ICD 10-byte cmd
	bhs.s	.use_10byte

	; 6-byte ACSI READ(6) $08 / WRITE(6) $0A
	moveq	#$08,d0
	tst.w	d7
	beq.s	.op6
	moveq	#$0A,d0
.op6:
	move.b	d0,(a2)+
	move.l	d6,d0
	swap	d0
	andi.b	#$1F,d0
	move.b	d0,(a2)+		; LBA[20:16]
	move.l	d6,d0
	lsr.w	#8,d0
	move.b	d0,(a2)+		; LBA[15:8]
	move.b	d6,(a2)+		; LBA[7:0]
	move.b	d3,(a2)+		; Sector count (1..128)
	clr.b	(a2)			; Control = 0
	moveq	#6,d0
	bra.s	.issue

.use_10byte:
	; ICD escape $1F + 10-byte SCSI READ(10) $28 / WRITE(10) $2A
	move.b	#$1F,(a2)+
	moveq	#$28,d0
	tst.w	d7
	beq.s	.op10
	moveq	#$2A,d0
.op10:
	move.b	d0,(a2)+
	clr.b	(a2)+			; LUN/flags = 0
	move.l	d6,d0
	rol.l	#8,d0
	move.b	d0,(a2)+		; LBA[31:24]
	rol.l	#8,d0
	move.b	d0,(a2)+		; LBA[23:16]
	rol.l	#8,d0
	move.b	d0,(a2)+		; LBA[15:8]
	rol.l	#8,d0
	move.b	d0,(a2)+		; LBA[7:0]
	clr.b	(a2)+			; Group = 0
	clr.b	(a2)+			; Count high = 0
	move.b	d3,(a2)+		; Count low (1..128)
	clr.b	(a2)			; Control = 0
	moveq	#11,d0

.issue:
	; d0.w = cmd_len, a1 = ST-RAM DMA buffer, d3.w = count, d7.w = flags.
	; Retry up to 2 times on non-timeout error status; clear CHECK CONDITION ($02)
	; with REQUEST SENSE ($03) into sense_buf so dma_bounce_buf stays intact.
	movem.l	d4-d5/a4,-(a7)
	move.w	d0,d4
	movea.l	a1,a4
	moveq	#2,d5
.retry_xfer:
	lea	acsi_cmd_buf,a0
	movea.l	a4,a1
	move.w	d4,d0
	move.w	d3,d1
	move.w	d7,d2
	bsr	ACSI_Transfer
	tst.l	d0
	beq.s	.chunk_ok
	bmi.s	.chunk_err		; Do not multi-retry 5 s bus timeout
	subq.w	#1,d5
	bmi.s	.chunk_err
	cmpi.b	#$02,d0			; CHECK CONDITION (e.g. UNIT ATTENTION)?
	bne.s	.retry_xfer
	bsr.s	SD_RequestSense
	bra.s	.retry_xfer
.chunk_ok:
	movem.l	(a7)+,d4-d5/a4
	moveq	#0,d0
	rts
.chunk_err:
	movem.l	(a7)+,d4-d5/a4
	moveq	#-1,d0
	rts

;----------------------------------------
; SD_RequestSense: Issue REQUEST SENSE ($03, 16 bytes) into dedicated sense_buf
; to clear UNIT ATTENTION / CHECK CONDITION without overwriting dma_bounce_buf.
; Clobbers d0-d2/a0-a1.
;----------------------------------------
SD_RequestSense:
	lea	CMD_REQUEST_SENSE,a0
	lea	sense_buf,a1
	moveq	#6,d0
	moveq	#1,d1			; 1 sector (drains 16-byte DMA FIFO burst)
	moveq	#0,d2			; DMA read
	bsr	ACSI_Transfer
	rts

;----------------------------------------
; ACSI_ProbeUnit: Probe current cur_pun ($00..$07) with INQUIRY + TEST UNIT READY.
;----------------------------------------
ACSI_ProbeUnit:
	movem.l	d3-d4,-(a7)
	moveq	#1,d4			; Allow 1 INQUIRY retry after CHECK CONDITION
.inq_try:
	lea	CMD_INQUIRY,a0
	lea	dma_bounce_buf,a1
	moveq	#6,d0
	moveq	#1,d1			; DMA sector count = 1 (32 bytes = 2x16 FIFO bursts)
	moveq	#0,d2			; DMA read
	bsr	ACSI_Transfer
	tst.l	d0
	bmi.s	.probe_fail		; timeout: no target at this ID
	move.b	#1,probe_saw_dev	; at least one ACSI device answered
	tst.l	d0
	beq.s	.inq_ok
	cmpi.b	#$02,d0			; CHECK CONDITION (UNIT ATTENTION)?
	bne.s	.probe_fail
	bsr	SD_RequestSense
	subq.w	#1,d4
	bpl.s	.inq_try
	bra.s	.probe_fail
.inq_ok:

	move.b	dma_bounce_buf,d0
	andi.b	#$1F,d0			; peripheral device type 0 = direct-access block dev
	bne.s	.probe_fail

	moveq	#19,d3			; up to 20 TEST UNIT READY attempts (400 ms max)
.tur_retry:
	lea	CMD_TEST_UNIT_READY,a0
	moveq	#6,d0
	moveq	#0,d1			; no DMA
	moveq	#0,d2
	bsr	ACSI_Transfer
	tst.l	d0
	beq.s	.probe_ok
	bmi.s	.probe_fail		; timeout
	cmpi.b	#$02,d0
	bne.s	.tur_wait
	bsr	SD_RequestSense		; clear UNIT ATTENTION before next TUR
.tur_wait:
	moveq	#4,d0			; 20 ms pause before retry (400 ms max)
	bsr	Delay
	dbra	d3,.tur_retry
.probe_fail:
	moveq	#-1,d0
.probe_ok:
	movem.l	(a7)+,d3-d4
	tst.l	d0
	rts

	ENDC				; ENABLE_ACSI

;========================================>
; Falcon030 NCR 5380 SCSI-2 Backend (PUN $08..$0E)
;
	IFNE	ENABLE_SCSI

; Helpers using a2 = DMA_DATA.w ($FFFF8604), a3 = DMA_CTRL.w ($FFFF8606).
; scsi_put: d0.w = $0088..$008F, d1.w = byte value -> writes reg (clobbers nothing)
scsi_put:
	move.w	d0,(a3)
	move.w	d1,(a2)
	rts

; scsi_get: d0.w = $0088..$008F -> returns d0.w = $00xx (unsigned byte)
scsi_get:
	move.w	d0,(a3)
	move.w	(a2),d0
	andi.w	#$00FF,d0
	rts

; scsi_wait_phase_change: Wait until BSR bit 3 (Phase Match) clears or BSY drops.
; Returns d0.l = 0 on phase change, -1 on timeout or unexpected bus free.
scsi_wait_phase_change:
	movem.l	d1-d2,-(a7)
	move.l	HZ_200.w,d1
.wpc_lp:
	move.w	#SCSI_BSR,d0
	bsr.s	scsi_get
	btst	#3,d0
	beq.s	.wpc_ok
	move.w	#SCSI_CSBS,d0
	bsr.s	scsi_get
	btst	#6,d0			; BSY still asserted?
	beq.s	.wpc_ok
	move.l	HZ_200.w,d2
	sub.l	d1,d2
	cmpi.l	#SCSI_PHASE_TIMEOUT,d2
	blo.s	.wpc_lp
	moveq	#-1,d0
	movem.l	(a7)+,d1-d2
	rts
.wpc_ok:
	moveq	#0,d0
	movem.l	(a7)+,d1-d2
	rts

; scsi_wait_req: Wait for REQ=1 while Phase Match=1 and BSY=1.
; Output: d0.l = 0 (REQ ready in matched phase), 1 (phase changed), -1 (BSY=0 or timeout)
scsi_wait_req:
	movem.l	d1-d2,-(a7)
	move.l	HZ_200.w,d1
.wrq_lp:
	move.w	#SCSI_CSBS,d0
	bsr.s	scsi_get
	btst	#6,d0			; BSY=0 -> bus went free
	beq.s	.wrq_fail
	move.w	d0,d2
	move.w	#SCSI_BSR,d0
	bsr.s	scsi_get
	btst	#3,d0			; Phase Match?
	beq.s	.wrq_phchg
	btst	#5,d2			; REQ=1?
	bne.s	.wrq_ok
	move.l	HZ_200.w,d2
	sub.l	d1,d2
	cmpi.l	#SCSI_PHASE_TIMEOUT,d2
	blo.s	.wrq_lp
.wrq_fail:
	moveq	#-1,d0
	movem.l	(a7)+,d1-d2
	rts
.wrq_phchg:
	moveq	#1,d0
	movem.l	(a7)+,d1-d2
	rts
.wrq_ok:
	moveq	#0,d0
	movem.l	(a7)+,d1-d2
	rts

; scsi_handshake: Assert ACK ($10), wait REQ=0 (or BSY=0), deassert ACK.
; Returns d0.l = 0 OK, -1 timeout.
scsi_handshake:
	movem.l	d1-d2,-(a7)
	move.w	#SCSI_ICR,d0
	bsr	scsi_get
	move.w	d0,d1
	ori.w	#$0010,d1		; Assert ACK
	move.w	#SCSI_ICR,d0
	bsr	scsi_put
	move.l	HZ_200.w,d1
.hs_lp:
	move.w	#SCSI_CSBS,d0
	bsr	scsi_get
	btst	#6,d0			; BSY dropped (e.g. COMMAND COMPLETE)?
	beq.s	.hs_done
	btst	#5,d0			; REQ=0?
	beq.s	.hs_done
	move.l	HZ_200.w,d2
	sub.l	d1,d2
	cmpi.l	#SCSI_PHASE_TIMEOUT,d2
	blo.s	.hs_lp
	move.w	#SCSI_ICR,d0
	bsr	scsi_get
	move.w	d0,d1
	andi.w	#$00EF,d1
	move.w	#SCSI_ICR,d0
	bsr	scsi_put
	moveq	#-1,d0
	movem.l	(a7)+,d1-d2
	rts
.hs_done:
	move.w	#SCSI_ICR,d0
	bsr	scsi_get
	move.w	d0,d1
	andi.w	#$00EF,d1		; Deassert ACK
	move.w	#SCSI_ICR,d0
	bsr	scsi_put
	moveq	#0,d0
	movem.l	(a7)+,d1-d2
	rts

;----------------------------------------
; SCSI_Transfer: Execute one SCSI-2 transaction via Falcon NCR 5380 ($FF8606/$FF8604).
; Input:
;   a0.l = CDB pointer (6 or 10 bytes)
;   a1.l = buffer pointer (ST-RAM < phystop if d1.w > 0, or PIO buffer if d1.w == 0)
;   d0.w = cmd_len (6 or 10)
;   d1.w = DMA sector count (0 = PIO using d2.b max bytes, 1..128 = Falcon DMA)
;   d2.w = bit 8 ($0100): 1=write, 0=read; bits 7..0: max PIO byte count (when d1==0)
; Output:
;   d0.l = SCSI Status byte (0 = GOOD, 2 = CHECK CONDITION, etc.), or -1 on timeout/select fail
;   sd_last_r1 = status byte (or $FF on timeout/select fail)
; Preserves d3-d7/a2-a6. Supervisor mode required.
;----------------------------------------
SCSI_Transfer:
	movem.l	d3-d7/a2-a5,-(a7)
	st	FLOCK.w			; Lock floppy VBL before touching $FF8604/$FF8606

	lea	DMA_DATA.w,a2
	lea	DMA_CTRL.w,a3
	movea.l	a0,a4			; a4 = CDB ptr
	movea.l	a1,a5			; a5 = data buffer ptr
	move.w	d0,d4			; d4.w = cmd_len
	move.w	d1,d5			; d5.w = dma_sectors
	move.w	d2,d6			; d6.w = flags / max_pio_len
	moveq	#-1,d7			; d7.l = status (-1 until STATUS phase)

	; Clear residual 5380 control state
	moveq	#0,d1
	move.w	#SCSI_TCR,d0
	bsr	scsi_put
	move.w	#SCSI_CSBS,d0
	bsr	scsi_put
	move.w	#SCSI_MR,d0
	bsr	scsi_put
	move.w	#SCSI_ICR,d0
	bsr	scsi_put

	; 1. Wait for Bus Free (BSY=0 and SEL=0)
	move.l	HZ_200.w,d3
.wait_free:
	move.w	#SCSI_CSBS,d0
	bsr	scsi_get
	andi.w	#$0042,d0		; BSY (bit 6) | SEL (bit 1)
	beq.s	.do_arb
	move.l	HZ_200.w,d1
	sub.l	d3,d1
	cmpi.l	#SCSI_SEL_TIMEOUT,d1
	blo.s	.wait_free
	bra	.scsi_fail

	; 2. Arbitration (Initiator ID 7 = $80)
.do_arb:
	move.w	#SCSI_ODR,d0
	move.w	#$0080,d1
	bsr	scsi_put
	move.w	#SCSI_ICR,d0
	moveq	#1,d1			; Assert Data Bus
	bsr	scsi_put
	move.w	#SCSI_MR,d0
	moveq	#1,d1			; Arbitrate = 1
	bsr	scsi_put

	move.l	HZ_200.w,d3
.wait_aip:
	move.w	#SCSI_ICR,d0
	bsr	scsi_get
	btst	#6,d0			; AIP (Arbitration In Progress)?
	bne.s	.got_aip
	move.l	HZ_200.w,d1
	sub.l	d3,d1
	cmpi.l	#10,d1
	blo.s	.wait_aip
	bra	.scsi_fail

.got_aip:
	btst	#5,d0			; LA (Lost Arbitration)?
	bne	.scsi_fail
	move.w	#SCSI_ODR,d0
	bsr	scsi_get
	cmpi.w	#$0080,d0		; Only ID 7 bit driving bus?
	bne	.scsi_fail

	; Assert SEL | BSY, clear Arbitrate
	move.w	#SCSI_ICR,d0
	moveq	#$0C,d1			; SEL | BSY
	bsr	scsi_put
	move.w	#SCSI_MR,d0
	moveq	#0,d1
	bsr	scsi_put

	; 3. Selection with ATN: ODR = $80 | (1 << scsi_id)
	move.w	#SCSI_ICR,d0
	moveq	#$0E,d1			; SEL | BSY | ATN
	bsr	scsi_put

	moveq	#0,d0
	move.b	cur_pun,d0
	andi.w	#$0007,d0
	move.w	#$0080,d1
	bset.l	d0,d1
	move.w	#SCSI_ODR,d0
	bsr	scsi_put

	move.w	#SCSI_ICR,d0
	moveq	#$0F,d1			; SEL | BSY | ATN | DATA
	bsr	scsi_put
	move.w	#SCSI_ICR,d0
	moveq	#$07,d1			; SEL | ATN | DATA (release BSY)
	bsr	scsi_put

	; Wait for target to assert BSY (bit 6 of CSBS)
	move.l	HZ_200.w,d3
.wait_sel_bsy:
	move.w	#SCSI_CSBS,d0
	bsr	scsi_get
	btst	#6,d0
	bne.s	.sel_ok
	move.l	HZ_200.w,d1
	sub.l	d3,d1
	cmpi.l	#SCSI_SEL_TIMEOUT,d1
	blo.s	.wait_sel_bsy
	bra	.scsi_fail

.sel_ok:
	; Clear SEL and DATA, keep ATN asserted for MSG OUT ($80)
	move.w	#SCSI_ICR,d0
	moveq	#$02,d1
	bsr	scsi_put
	move.w	#SCSI_TCR,d0
	moveq	#0,d1
	bsr	scsi_put
	move.w	#SCSI_RPI,d0
	bsr	scsi_get
	bsr	scsi_wait_phase_change
	bne	.scsi_fail

	; 4. SCSI Phase State Machine
.phase_loop:
	move.l	HZ_200.w,d3
.wait_ph_req:
	move.w	#SCSI_CSBS,d0
	bsr	scsi_get
	btst	#6,d0			; BSY=0 -> bus went free
	beq	.scsi_bus_free
	btst	#5,d0			; Wait REQ=1 so phase lines are valid
	bne.s	.have_phase
	move.l	HZ_200.w,d1
	sub.l	d3,d1
	cmpi.l	#SCSI_PHASE_TIMEOUT,d1
	blo.s	.wait_ph_req
	bra	.scsi_fail

.have_phase:
	lsr.w	#2,d0
	andi.w	#$0007,d0		; ph = (CSBS >> 2) & 7
	cmpi.w	#6,d0
	beq.s	.ph_msg_out
	cmpi.w	#2,d0
	beq	.ph_cmd
	cmpi.w	#1,d0
	beq	.ph_data_in
	cmpi.w	#0,d0
	beq	.ph_data_out
	cmpi.w	#3,d0
	beq	.ph_status
	cmpi.w	#7,d0
	beq	.ph_msg_in
	bra	.scsi_fail

	; --- MSG OUT (6): Send $80 (IDENTIFY LUN 0), deassert ATN before ACK ---
.ph_msg_out:
	move.w	#SCSI_TCR,d0
	moveq	#6,d1
	bsr	scsi_put
	move.w	#SCSI_ICR,d0
	bsr	scsi_get
	move.w	d0,d1
	ori.w	#$0001,d1		; assert Data Bus
	move.w	#SCSI_ICR,d0
	bsr	scsi_put
	move.w	#SCSI_RPI,d0
	bsr	scsi_get

	bsr	scsi_wait_req
	tst.l	d0
	bmi	.scsi_fail
	bne	.phase_loop

	move.w	#SCSI_ODR,d0
	move.w	#$0080,d1		; IDENTIFY LUN 0
	bsr	scsi_put

	move.w	#SCSI_ICR,d0
	bsr	scsi_get
	move.w	d0,d1
	andi.w	#$00FD,d1		; Deassert ATN before ACK
	move.w	#SCSI_ICR,d0
	bsr	scsi_put

	bsr	scsi_handshake
	bne	.scsi_fail
	bsr	scsi_wait_phase_change
	bne	.scsi_fail
	bra	.phase_loop

	; --- COMMAND (2): Send CDB bytes via REQ/ACK ---
.ph_cmd:
	move.w	#SCSI_TCR,d0
	moveq	#2,d1
	bsr	scsi_put
	move.w	#SCSI_ICR,d0
	bsr	scsi_get
	move.w	d0,d1
	ori.w	#$0001,d1		; Assert Data Bus
	move.w	#SCSI_ICR,d0
	bsr	scsi_put
	move.w	#SCSI_RPI,d0
	bsr	scsi_get
	move.w	d4,d3			; cmd_len remaining
.cmd_byte_lp:
	bsr	scsi_wait_req
	tst.l	d0
	bmi	.scsi_fail
	bne.s	.cmd_done		; Phase changed
	tst.w	d3
	beq	.scsi_fail
	moveq	#0,d1
	move.b	(a4)+,d1
	move.w	#SCSI_ODR,d0
	bsr	scsi_put
	bsr	scsi_handshake
	bne	.scsi_fail
	subq.w	#1,d3
	bra.s	.cmd_byte_lp
.cmd_done:
	move.w	#SCSI_ICR,d0
	bsr	scsi_get
	move.w	d0,d1
	andi.w	#$00FE,d1		; Release Data Bus
	move.w	#SCSI_ICR,d0
	bsr	scsi_put
	bra	.phase_loop

	; --- DATA IN (1): Falcon DMA (if d5 > 0) or PIO ---
.ph_data_in:
	move.w	#SCSI_TCR,d0
	moveq	#1,d1
	bsr	scsi_put
	move.w	#SCSI_ICR,d0
	bsr	scsi_get
	move.w	d0,d1
	andi.w	#$00FE,d1		; Release Data Bus
	move.w	#SCSI_ICR,d0
	bsr	scsi_put
	move.w	#SCSI_RPI,d0
	bsr	scsi_get

	tst.w	d5
	beq.s	.pio_in

	; Falcon DMA Read: MR |= $02, FIFO reset ($0190->$0090), addr, count, Start Init Recv ($8F), DMA_CTRL=$0000
	move.w	#SCSI_MR,d0
	bsr	scsi_get
	move.w	d0,d1
	ori.w	#$0002,d1
	move.w	#SCSI_MR,d0
	bsr	scsi_put

	move.l	a5,d0
	move.b	d0,DMA_BASE_L.w
	lsr.l	#8,d0
	move.b	d0,DMA_BASE_M.w
	lsr.w	#8,d0
	move.b	d0,DMA_BASE_H.w

	move.w	#$0190,(a3)
	move.w	#$0090,(a3)
	move.w	d5,(a2)
	move.w	#SCSI_RPI,d0
	moveq	#0,d1
	bsr	scsi_put
	move.w	#$0000,(a3)		; Enable Falcon DMA -> SCSI DRQ

	move.l	#SCSI_DMA_TIMEOUT,d0
	bsr	ACSI_WaitIrq
	bne	.scsi_fail

	move.w	#SCSI_RPI,d0
	bsr	scsi_get
	move.w	#SCSI_MR,d0
	moveq	#0,d1
	bsr	scsi_put
	move.w	#SCSI_ICR,d0
	moveq	#0,d1
	bsr	scsi_put
	bra	.phase_loop

.pio_in:
	move.w	d6,d3
	andi.w	#$00FF,d3		; Max PIO bytes to capture
.pio_in_lp:
	bsr	scsi_wait_req
	tst.l	d0
	bmi	.scsi_fail
	bne	.phase_loop		; Phase changed
	move.w	#SCSI_ODR,d0
	bsr	scsi_get
	tst.w	d3
	beq.s	.pio_in_hs
	move.b	d0,(a5)+
	subq.w	#1,d3
.pio_in_hs:
	bsr	scsi_handshake
	bne	.scsi_fail
	bra.s	.pio_in_lp

	; --- DATA OUT (0): Falcon DMA (if d5 > 0) or PIO ---
.ph_data_out:
	move.w	#SCSI_TCR,d0
	moveq	#0,d1
	bsr	scsi_put
	move.w	#SCSI_ICR,d0
	bsr	scsi_get
	move.w	d0,d1
	ori.w	#$0001,d1		; Assert Data Bus
	move.w	#SCSI_ICR,d0
	bsr	scsi_put
	move.w	#SCSI_RPI,d0
	bsr	scsi_get

	tst.w	d5
	beq.s	.pio_out

	; Falcon DMA Write: MR |= $02, FIFO reset ($0090->$0190), addr, count, Start DMA Send ($018D), DMA_CTRL=$0100
	move.w	#SCSI_MR,d0
	bsr	scsi_get
	move.w	d0,d1
	ori.w	#$0002,d1
	move.w	#SCSI_MR,d0
	bsr	scsi_put

	move.l	a5,d0
	move.b	d0,DMA_BASE_L.w
	lsr.l	#8,d0
	move.b	d0,DMA_BASE_M.w
	lsr.w	#8,d0
	move.b	d0,DMA_BASE_H.w

	move.w	#$0090,(a3)
	move.w	#$0190,(a3)
	move.w	d5,(a2)
	move.w	#(SCSI_BSR|$0100),d0
	moveq	#0,d1
	bsr	scsi_put
	move.w	#$0100,(a3)		; Enable Falcon DMA write -> SCSI DRQ

	move.l	#SCSI_DMA_TIMEOUT,d0
	bsr	ACSI_WaitIrq
	bne	.scsi_fail

	move.w	#SCSI_RPI,d0
	bsr	scsi_get
	move.w	#SCSI_MR,d0
	moveq	#0,d1
	bsr	scsi_put
	move.w	#SCSI_ICR,d0
	moveq	#0,d1
	bsr	scsi_put
	bra	.phase_loop

.pio_out:
	move.w	d6,d3
	andi.w	#$00FF,d3
.pio_out_lp:
	bsr	scsi_wait_req
	tst.l	d0
	bmi	.scsi_fail
	bne.s	.pio_out_done
	moveq	#0,d1
	tst.w	d3
	beq.s	.pio_out_wr
	move.b	(a5)+,d1
	subq.w	#1,d3
.pio_out_wr:
	move.w	#SCSI_ODR,d0
	bsr	scsi_put
	bsr	scsi_handshake
	bne	.scsi_fail
	bra.s	.pio_out_lp
.pio_out_done:
	move.w	#SCSI_ICR,d0
	bsr	scsi_get
	move.w	d0,d1
	andi.w	#$00FE,d1
	move.w	#SCSI_ICR,d0
	bsr	scsi_put
	bra	.phase_loop

	; --- STATUS (3): Read SCSI status byte ---
.ph_status:
	move.w	#SCSI_TCR,d0
	moveq	#3,d1
	bsr	scsi_put
	move.w	#SCSI_ICR,d0
	bsr	scsi_get
	move.w	d0,d1
	andi.w	#$00FE,d1
	move.w	#SCSI_ICR,d0
	bsr	scsi_put
	move.w	#SCSI_RPI,d0
	bsr	scsi_get

	bsr	scsi_wait_req
	tst.l	d0
	bmi	.scsi_fail
	bne	.phase_loop

	move.w	#SCSI_ODR,d0
	bsr	scsi_get
	moveq	#0,d7
	move.b	d0,d7			; Save status byte
	move.b	d7,sd_last_r1
	bsr	scsi_handshake
	bne	.scsi_fail
	bsr	scsi_wait_phase_change
	bne	.scsi_fail
	bra	.phase_loop

	; --- MSG IN (7): Read message byte ($00 = COMMAND COMPLETE) ---
.ph_msg_in:
	move.w	#SCSI_TCR,d0
	moveq	#7,d1
	bsr	scsi_put
	move.w	#SCSI_ICR,d0
	bsr	scsi_get
	move.w	d0,d1
	andi.w	#$00FE,d1
	move.w	#SCSI_ICR,d0
	bsr	scsi_put
	move.w	#SCSI_RPI,d0
	bsr	scsi_get

	bsr	scsi_wait_req
	tst.l	d0
	bmi.s	.scsi_fail
	bne	.phase_loop

	move.w	#SCSI_ODR,d0
	bsr	scsi_get
	move.w	d0,d3			; Save message byte
	bsr	scsi_handshake
	bne.s	.scsi_fail
	tst.b	d3			; $00 = COMMAND COMPLETE?
	beq.s	.scsi_done
	bsr	scsi_wait_phase_change
	bne.s	.scsi_fail
	bra	.phase_loop

.scsi_bus_free:
	tst.l	d7
	bmi.s	.scsi_fail
.scsi_done:
	move.w	#SCSI_RPI,d0
	bsr	scsi_get
	move.w	#SCSI_MR,d0
	moveq	#0,d1
	bsr	scsi_put
	move.w	#SCSI_ICR,d0
	moveq	#0,d1
	bsr	scsi_put
	move.w	#$0080,(a3)		; Restore FDC status register select before unlocking
	clr.w	FLOCK.w
	move.l	d7,d0
	movem.l	(a7)+,d3-d7/a2-a5
	rts

.scsi_fail:
	move.w	#SCSI_RPI,d0
	bsr	scsi_get
	move.w	#SCSI_MR,d0
	moveq	#0,d1
	bsr	scsi_put
	move.w	#SCSI_ICR,d0
	moveq	#0,d1
	bsr	scsi_put
	move.w	#$0080,(a3)
	move.b	#$FF,sd_last_r1
	clr.w	FLOCK.w
	moveq	#-1,d0
	movem.l	(a7)+,d3-d7/a2-a5
	rts

;----------------------------------------
; SCSI_RwChunk: Execute one SCSI DMA read/write chunk (1..128 sectors).
; Input: d6.l = physical LBA, d3.w = count (1..128), a0.l = ST-RAM buf, d7.w = $0000/$0100
; Output: d0.l = 0 on success, -1 on error. Preserves d3-d7/a3-a6.
;----------------------------------------
SCSI_RwChunk:
	movea.l	a0,a1
	lea	acsi_cmd_buf,a2

	cmpi.l	#$200000,d6
	bhs.s	.sc_10byte

	moveq	#$08,d0			; READ(6)
	tst.w	d7
	beq.s	.sc_op6
	moveq	#$0A,d0			; WRITE(6)
.sc_op6:
	move.b	d0,(a2)+
	move.l	d6,d0
	swap	d0
	andi.b	#$1F,d0
	move.b	d0,(a2)+
	move.l	d6,d0
	lsr.w	#8,d0
	move.b	d0,(a2)+
	move.b	d6,(a2)+
	move.b	d3,(a2)+
	clr.b	(a2)
	moveq	#6,d0
	bra.s	.sc_issue

.sc_10byte:
	moveq	#$28,d0			; READ(10)
	tst.w	d7
	beq.s	.sc_op10
	moveq	#$2A,d0			; WRITE(10)
.sc_op10:
	move.b	d0,(a2)+
	clr.b	(a2)+
	move.l	d6,d0
	rol.l	#8,d0
	move.b	d0,(a2)+
	rol.l	#8,d0
	move.b	d0,(a2)+
	rol.l	#8,d0
	move.b	d0,(a2)+
	rol.l	#8,d0
	move.b	d0,(a2)+
	clr.b	(a2)+
	clr.b	(a2)+
	move.b	d3,(a2)+
	clr.b	(a2)
	moveq	#10,d0

.sc_issue:
	movem.l	d4-d5/a4,-(a7)
	move.w	d0,d4
	movea.l	a1,a4
	moveq	#2,d5
.sc_retry:
	lea	acsi_cmd_buf,a0
	movea.l	a4,a1
	move.w	d4,d0
	move.w	d3,d1
	move.w	d7,d2
	bsr	SCSI_Transfer
	tst.l	d0
	beq.s	.sc_ok
	bmi.s	.sc_err
	subq.w	#1,d5
	bmi.s	.sc_err
	cmpi.b	#$02,d0
	bne.s	.sc_retry
	bsr.s	SCSI_RequestSense
	bra.s	.sc_retry
.sc_ok:
	movem.l	(a7)+,d4-d5/a4
	moveq	#0,d0
	rts
.sc_err:
	movem.l	(a7)+,d4-d5/a4
	moveq	#-1,d0
	rts

SCSI_RequestSense:
	lea	CMD_REQUEST_SENSE,a0
	lea	sense_buf,a1
	moveq	#6,d0
	moveq	#0,d1			; PIO read
	moveq	#16,d2
	bsr	SCSI_Transfer
	rts

;----------------------------------------
; SCSI_ProbeUnit: Probe current cur_pun ($08..$0E) via NCR 5380.
;----------------------------------------
SCSI_ProbeUnit:
	movem.l	d3-d4,-(a7)
	moveq	#1,d4
.sc_inq_try:
	lea	CMD_INQUIRY,a0
	lea	dma_bounce_buf,a1
	moveq	#6,d0
	moveq	#0,d1			; PIO read 32 bytes
	moveq	#32,d2
	bsr	SCSI_Transfer
	tst.l	d0
	bmi.s	.sc_probe_fail
	move.b	#1,probe_saw_dev
	tst.l	d0
	beq.s	.sc_inq_ok
	cmpi.b	#$02,d0
	bne.s	.sc_probe_fail
	bsr.s	SCSI_RequestSense
	subq.w	#1,d4
	bpl.s	.sc_inq_try
	bra.s	.sc_probe_fail
.sc_inq_ok:
	move.b	dma_bounce_buf,d0
	andi.b	#$1F,d0			; Direct-access block device (0) only
	bne.s	.sc_probe_fail

	moveq	#19,d3
.sc_tur_retry:
	lea	CMD_TEST_UNIT_READY,a0
	moveq	#6,d0
	moveq	#0,d1
	moveq	#0,d2
	bsr	SCSI_Transfer
	tst.l	d0
	beq.s	.sc_probe_ok
	bmi.s	.sc_probe_fail
	cmpi.b	#$02,d0
	bne.s	.sc_tur_wait
	bsr.s	SCSI_RequestSense
.sc_tur_wait:
	moveq	#4,d0
	bsr	Delay
	dbra	d3,.sc_tur_retry
.sc_probe_fail:
	moveq	#-1,d0
.sc_probe_ok:
	movem.l	(a7)+,d3-d4
	tst.l	d0
	rts

;----------------------------------------
; SCSI_ReadCapacity: Entered from SD_ReadCapacity with d1-d5/a0-a3 saved on stack.
;----------------------------------------
SCSI_ReadCapacity:
	lea	dma_bounce_buf,a1
	clr.l	(a1)
	clr.l	4(a1)

	lea	CMD_READ_CAPACITY+1,a0	; Pure 10-byte SCSI READ CAPACITY(10)
	moveq	#10,d0
	moveq	#0,d1			; PIO read 8 bytes
	moveq	#8,d2
	bsr	SCSI_Transfer
	tst.l	d0
	bne.s	.sc_cap_fail

	lea	dma_bounce_buf,a0
	cmpi.l	#512,4(a0)
	bne.s	.sc_cap_fail
	move.l	(a0),d0
	addq.l	#1,d0
	beq.s	.sc_cap_fail
	movem.l	(a7)+,d1-d5/a0-a3
	rts
.sc_cap_fail:
	moveq	#0,d0
	movem.l	(a7)+,d1-d5/a0-a3
	rts

	ENDC				; ENABLE_SCSI

;========================================>
; Atari IDE PIO Backend ($FFF00000)
;
	IFNE	ENABLE_IDE

;----------------------------------------
; IDE_SelectDrive: Select IDE Master ($E0) or Slave ($F0) with LBA[27:24] in d0.b.
; Satisfies ATA 400 ns settle time and sets nIEN=1 ($02) for polled operation.
; Clobbers d0. Supervisor mode required.
;----------------------------------------
IDE_SelectDrive:
	andi.b	#$0F,d0
	ori.b	#$E0,d0			; Master LBA ($E0)
	btst.b	#0,cur_pun
	beq.s	.sel_wr
	ori.b	#$10,d0			; Slave LBA ($F0)
.sel_wr:
	move.b	d0,IDE_HEAD
	tst.b	ide_has_altstat
	beq.s	.sel_no_cs1
	tst.b	IDE_ALTSTAT		; 4x ALTSTAT reads >= 400 ns settle delay
	tst.b	IDE_ALTSTAT
	tst.b	IDE_ALTSTAT
	tst.b	IDE_ALTSTAT
	move.b	#$02,IDE_DEVCTRL	; nIEN=1: disable IDE interrupts
	rts
.sel_no_cs1:
	tst.b	IDE_HEAD		; CS0-only ST-IDE: settle without touching $FFF00039
	tst.b	IDE_HEAD
	tst.b	IDE_HEAD
	tst.b	IDE_HEAD
	rts

;----------------------------------------
; IDE_Settle400ns: Read IDE_ALTSTAT if CS1 decoded, else IDE_HEAD, for 400 ns settle.
; Preserves all registers and flags. Supervisor mode required.
;----------------------------------------
IDE_Settle400ns:
	tst.b	ide_has_altstat
	beq.s	.s400_cs0
	tst.b	IDE_ALTSTAT
	rts
.s400_cs0:
	tst.b	IDE_HEAD
	rts

;----------------------------------------
; IDE_WaitReady: Poll IDE_STAT until BSY=0 and DRDY=1 with _hz_200 timeout.
; Input:  d0.l = timeout in 200 Hz ticks
; Output: d0.l = 0 (Z=1) ready, -1 (Z=0) on timeout or floating bus ($FF/$7F)
;----------------------------------------
IDE_WaitReady:
	movem.l	d1-d2,-(a7)
	move.l	HZ_200.w,d1
.wr_loop:
	move.b	IDE_STAT,d2
	cmpi.b	#$FF,d2
	beq.s	.wr_fail
	cmpi.b	#$7F,d2
	beq.s	.wr_fail
	andi.b	#(1<<IDE_STAT_BSY)|(1<<IDE_STAT_DRDY),d2
	cmpi.b	#(1<<IDE_STAT_DRDY),d2
	beq.s	.wr_ok
	move.l	HZ_200.w,d2
	sub.l	d1,d2
	cmp.l	d0,d2
	blo.s	.wr_loop
.wr_fail:
	moveq	#-1,d0
	movem.l	(a7)+,d1-d2
	rts
.wr_ok:
	moveq	#0,d0
	movem.l	(a7)+,d1-d2
	rts

;----------------------------------------
; IDE_WaitDrq: Poll IDE_STAT until BSY=0 and DRQ=1 (aborts on ERR/DF/$FF/$7F).
; Input:  d0.l = timeout in 200 Hz ticks
; Output: d0.l = 0 (Z=1) DRQ ready, -1 (Z=0) on error/timeout/floating bus
;----------------------------------------
IDE_WaitDrq:
	movem.l	d1-d2,-(a7)
	move.l	HZ_200.w,d1
.wd_loop:
	move.b	IDE_STAT,d2
	cmpi.b	#$FF,d2
	beq.s	.wd_fail
	cmpi.b	#$7F,d2
	beq.s	.wd_fail
	btst	#IDE_STAT_BSY,d2
	bne.s	.wd_tmo
	btst	#IDE_STAT_ERR,d2
	bne.s	.wd_fail
	btst	#IDE_STAT_DF,d2
	bne.s	.wd_fail
	btst	#IDE_STAT_DRQ,d2
	bne.s	.wd_ok
.wd_tmo:
	move.l	HZ_200.w,d2
	sub.l	d1,d2
	cmp.l	d0,d2
	blo.s	.wd_loop
.wd_fail:
	moveq	#-1,d0
	movem.l	(a7)+,d1-d2
	rts
.wd_ok:
	moveq	#0,d0
	movem.l	(a7)+,d1-d2
	rts

;----------------------------------------
; IDE_WaitNotBusy: Poll IDE_STAT until BSY=0 and ERR=0 and DF=0.
; Input:  d0.l = timeout in 200 Hz ticks
; Output: d0.l = 0 (Z=1) OK, -1 (Z=0) on error/timeout/floating bus
;----------------------------------------
IDE_WaitNotBusy:
	movem.l	d1-d2,-(a7)
	move.l	HZ_200.w,d1
.wb_loop:
	move.b	IDE_STAT,d2
	cmpi.b	#$FF,d2
	beq.s	.wb_fail
	cmpi.b	#$7F,d2
	beq.s	.wb_fail
	btst	#IDE_STAT_BSY,d2
	bne.s	.wb_tmo
	btst	#IDE_STAT_ERR,d2
	bne.s	.wb_fail
	btst	#IDE_STAT_DF,d2
	bne.s	.wb_fail
	moveq	#0,d0
	movem.l	(a7)+,d1-d2
	rts
.wb_tmo:
	move.l	HZ_200.w,d2
	sub.l	d1,d2
	cmp.l	d0,d2
	blo.s	.wb_loop
.wb_fail:
	moveq	#-1,d0
	movem.l	(a7)+,d1-d2
	rts

;----------------------------------------
; IDE_WaitBusFree: Wait until BSY=0 and DRQ=0 before writing IDE_HEAD.
; Treats floating bus ($FF) as free and ignores ERR/DF from previous commands.
; Input:  d0.l = timeout in 200 Hz ticks
; Output: d0.l = 0 (Z=1) free, -1 (Z=0) on timeout
;----------------------------------------
IDE_WaitBusFree:
	movem.l	d1-d2,-(a7)
	move.l	HZ_200.w,d1
.wbf_loop:
	move.b	IDE_STAT,d2
	cmpi.b	#$FF,d2
	beq.s	.wbf_ok			; floating bus: no drive holding BSY
	andi.b	#(1<<IDE_STAT_BSY)|(1<<IDE_STAT_DRQ),d2
	beq.s	.wbf_ok
	move.l	HZ_200.w,d2
	sub.l	d1,d2
	cmp.l	d0,d2
	blo.s	.wbf_loop
	moveq	#-1,d0
	movem.l	(a7)+,d1-d2
	rts
.wbf_ok:
	moveq	#0,d0
	movem.l	(a7)+,d1-d2
	rts

;----------------------------------------
; IDE_IsAtapiSig: Check LBA1/LBA2 for ATAPI signatures ($14/$EB or $69/$96).
; Output: Z=1 if ATAPI signature present, Z=0 otherwise. Clobbers d0-d1.
;----------------------------------------
IDE_IsAtapiSig:
	move.b	IDE_LBA1,d0
	move.b	IDE_LBA2,d1
	cmpi.b	#$14,d0
	bne.s	.chk_6996
	cmpi.b	#$EB,d1
	rts
.chk_6996:
	cmpi.b	#$69,d0
	bne.s	.not_atapi
	cmpi.b	#$96,d1
	rts
.not_atapi:
	moveq	#1,d0			; Z=0
	rts

;----------------------------------------
; IDE_SwapBuffer256: Byte-swap 256 16-bit words in place at a0.
; Output: a0 advanced by 512. Clobbers d0-d1/a0.
;----------------------------------------
IDE_SwapBuffer256:
	move.w	#255,d1
.swap_loop:
	move.w	(a0),d0
	ror.w	#8,d0
	move.w	d0,(a0)+
	dbra	d1,.swap_loop
	rts

;----------------------------------------
; IDE_ReadSector512: Read 256 words (512 bytes) from IDE_DATA (a2) to even buf a0.
; Input:  a0 = even 512-byte dest buffer, a2 = IDE_DATA, d4.b = byteswap flag
; Output: a0 advanced by 512. Clobbers d0-d1/a0.
;----------------------------------------
IDE_ReadSector512:
	moveq	#31,d1			; 32 * 8 = 256 words
	tst.b	d4
	bne.s	.irs_swap
.irs_raw:
	move.w	(a2),(a0)+
	move.w	(a2),(a0)+
	move.w	(a2),(a0)+
	move.w	(a2),(a0)+
	move.w	(a2),(a0)+
	move.w	(a2),(a0)+
	move.w	(a2),(a0)+
	move.w	(a2),(a0)+
	dbra	d1,.irs_raw
	rts
.irs_swap:
	move.w	(a2),d0
	ror.w	#8,d0
	move.w	d0,(a0)+
	move.w	(a2),d0
	ror.w	#8,d0
	move.w	d0,(a0)+
	move.w	(a2),d0
	ror.w	#8,d0
	move.w	d0,(a0)+
	move.w	(a2),d0
	ror.w	#8,d0
	move.w	d0,(a0)+
	move.w	(a2),d0
	ror.w	#8,d0
	move.w	d0,(a0)+
	move.w	(a2),d0
	ror.w	#8,d0
	move.w	d0,(a0)+
	move.w	(a2),d0
	ror.w	#8,d0
	move.w	d0,(a0)+
	move.w	(a2),d0
	ror.w	#8,d0
	move.w	d0,(a0)+
	dbra	d1,.irs_swap
	rts

;----------------------------------------
; IDE_WriteSector512: Write 256 words (512 bytes) from even buf a0 to IDE_DATA (a2).
; Input:  a0 = even 512-byte src buffer, a2 = IDE_DATA, d4.b = byteswap flag
; Output: a0 advanced by 512. Clobbers d0-d1/a0.
;----------------------------------------
IDE_WriteSector512:
	moveq	#31,d1			; 32 * 8 = 256 words
	tst.b	d4
	bne.s	.iws_swap
.iws_raw:
	move.w	(a0)+,(a2)
	move.w	(a0)+,(a2)
	move.w	(a0)+,(a2)
	move.w	(a0)+,(a2)
	move.w	(a0)+,(a2)
	move.w	(a0)+,(a2)
	move.w	(a0)+,(a2)
	move.w	(a0)+,(a2)
	dbra	d1,.iws_raw
	rts
.iws_swap:
	move.w	(a0)+,d0
	ror.w	#8,d0
	move.w	d0,(a2)
	move.w	(a0)+,d0
	ror.w	#8,d0
	move.w	d0,(a2)
	move.w	(a0)+,d0
	ror.w	#8,d0
	move.w	d0,(a2)
	move.w	(a0)+,d0
	ror.w	#8,d0
	move.w	d0,(a2)
	move.w	(a0)+,d0
	ror.w	#8,d0
	move.w	d0,(a2)
	move.w	(a0)+,d0
	ror.w	#8,d0
	move.w	d0,(a2)
	move.w	(a0)+,d0
	ror.w	#8,d0
	move.w	d0,(a2)
	move.w	(a0)+,d0
	ror.w	#8,d0
	move.w	d0,(a2)
	dbra	d1,.iws_swap
	rts

;----------------------------------------
; IDE_ProbeUnit: Probe current cur_pun ($10 Master / $11 Slave) with IDENTIFY ($EC).
; Caches LBA28 sector capacity in ide_capacity_l[0..1].
; Returns d0.l = 0 (Z=1) if ready, -1 (Z=0) otherwise. Preserves d3-d7/a2-a6.
;----------------------------------------
IDE_ProbeUnit:
	movem.l	d3-d4/a2,-(a7)
	move.l	#IDE_PROBE_TIMEOUT,d0
	bsr	IDE_WaitBusFree
	bne	.ide_probe_fail

	moveq	#0,d0
	bsr	IDE_SelectDrive

	move.b	IDE_STAT,d0
	cmpi.b	#$FF,d0			; Floating bus (pull-up)
	beq	.ide_probe_fail
	cmpi.b	#$7F,d0			; Floating bus (D7 low)
	beq	.ide_probe_fail
	tst.b	d0			; Pulled-down empty slot / ATAPI
	beq	.ide_probe_fail

	bsr	IDE_IsAtapiSig
	beq	.ide_probe_fail

	move.l	#IDE_PROBE_TIMEOUT,d0
	bsr	IDE_WaitReady
	bne	.ide_probe_fail

	bsr	IDE_IsAtapiSig
	beq	.ide_probe_fail

	move.b	#IDE_CMD_IDENTIFY,IDE_CMD
	bsr	IDE_Settle400ns		; 400 ns settle delay
	move.l	#IDE_PROBE_TIMEOUT,d0
	bsr	IDE_WaitDrq
	bne	.ide_probe_fail

	move.b	#1,probe_saw_dev	; IDE drive answered IDENTIFY DEVICE

	lea	IDE_DATA,a2
	lea	dma_bounce_buf,a0
	moveq	#0,d4			; raw 16-bit ATA words
	bsr	IDE_ReadSector512

	lea	dma_bounce_buf,a0
	move.w	98(a0),d0		; Word 49: Capabilities
	btst	#9,d0			; Bit 9: LBA supported?
	beq.s	.ide_probe_fail

	move.w	122(a0),d0		; Word 61: LBA28 total sectors [31:16]
	swap	d0
	move.w	120(a0),d0		; Word 60: LBA28 total sectors [15:0]
	tst.l	d0			; Test full 32-bit count (low word may be 0!)
	beq.s	.ide_probe_fail
	cmpi.l	#$0FFFFFFF,d0
	bls.s	.cap_clamped
	move.l	#$0FFFFFFF,d0
.cap_clamped:
	moveq	#0,d1
	move.b	cur_pun,d1
	andi.w	#1,d1
	lsl.w	#2,d1
	lea	ide_capacity_l,a1
	move.l	d0,0(a1,d1.w)

	moveq	#0,d0
	bra.s	.ide_probe_out
.ide_probe_fail:
	btst.b	#0,cur_pun		; Failed probing Slave ($11)?
	beq.s	.ide_probe_err
	move.b	#$E0,IDE_HEAD		; Re-park bus on Master ($E0) so $F0 isn't left floating
	bsr	IDE_Settle400ns
.ide_probe_err:
	moveq	#-1,d0
.ide_probe_out:
	movem.l	(a7)+,d3-d4/a2
	tst.l	d0
	rts

;----------------------------------------
; IDE_DetectByteSwap: Read sector 0 raw and set ide_byteswap[unit] if $55AA at +510.
; Preserves d3-d7/a2-a6. Clobbers d0-d2/a0-a1.
;----------------------------------------
IDE_DetectByteSwap:
	moveq	#0,d0
	move.b	cur_pun,d0
	andi.w	#1,d0
	lea	ide_byteswap,a0
	clr.b	0(a0,d0.w)
	moveq	#0,d0
	moveq	#1,d1
	lea	dma_bounce_buf,a0
	bsr	SD_ReadData
	tst.l	d0
	bne.s	.idbs_done
	lea	dma_bounce_buf+mbr_magic_word_w,a0
	bsr	LE_2_BE_W
	cmpi.w	#$55AA,d0
	bne.s	.idbs_done
	moveq	#0,d0
	move.b	cur_pun,d0
	andi.w	#1,d0
	lea	ide_byteswap,a0
	move.b	#1,0(a0,d0.w)
.idbs_done:
	rts

;----------------------------------------
; IDE_ReadCapacity: Entered from SD_ReadCapacity with d1-d5/a0-a3 saved on stack.
;----------------------------------------
IDE_ReadCapacity:
	moveq	#0,d0
	move.b	cur_pun,d0
	andi.w	#1,d0
	lsl.w	#2,d0
	lea	ide_capacity_l,a0
	move.l	0(a0,d0.w),d0
	bne.s	.ide_cap_ok
	bsr	IDE_ProbeUnit
	bne.s	.ide_cap_fail
	moveq	#0,d0
	move.b	cur_pun,d0
	andi.w	#1,d0
	lsl.w	#2,d0
	lea	ide_capacity_l,a0
	move.l	0(a0,d0.w),d0
.ide_cap_ok:
	movem.l	(a7)+,d1-d5/a0-a3
	rts
.ide_cap_fail:
	moveq	#0,d0
	movem.l	(a7)+,d1-d5/a0-a3
	rts

;----------------------------------------
; IDE_RwCommon: Entered from SD_RwCommon with d3-d7/a2-a4 saved on stack.
; Transfers directly to/from ST-RAM or FastRAM/TT-RAM; bounces only odd addresses.
;----------------------------------------
IDE_RwCommon:
	move.l	d0,d6			; d6.l = current LBA
	move.w	d1,d5			; d5.w = remaining sectors
	movea.l	a0,a4			; a4.l = caller buffer

	moveq	#0,d0
	move.b	cur_pun,d0
	andi.w	#1,d0
	lea	ide_byteswap,a0
	move.b	0(a0,d0.w),d4		; d4.b = unit byte-swap flag
	lea	IDE_DATA,a2

.ide_chunk_loop:
	move.w	d5,d3
	cmpi.w	#256,d3
	bls.s	.ide_cnt_ok
	move.w	#256,d3			; max 256 sectors per ATA command (SECCNT=0)
.ide_cnt_ok:
	moveq	#0,d0
	move.w	d3,d0
	add.l	d6,d0
	bcs	sd_rw_fail
	cmpi.l	#$10000000,d0		; LBA28 limit
	bhi	sd_rw_fail

	move.l	#IDE_TIMEOUT,d0
	bsr	IDE_WaitBusFree		; ATA protocol: BSY=0 & DRQ=0 before writing IDE_HEAD
	bne	sd_rw_fail

	move.l	d6,d0
	swap	d0
	lsr.w	#8,d0			; LBA[27:24]
	bsr	IDE_SelectDrive

	move.l	#IDE_TIMEOUT,d0
	bsr	IDE_WaitReady
	bne	sd_rw_fail

	move.b	d3,IDE_SECCNT		; 1..255, 0 = 256
	move.b	d6,IDE_LBA0		; LBA[7:0]
	move.l	d6,d0
	lsr.w	#8,d0
	move.b	d0,IDE_LBA1		; LBA[15:8]
	swap	d0
	move.b	d0,IDE_LBA2		; LBA[23:16]

	tst.w	d7
	bne.s	.ide_cmd_wr
	move.b	#IDE_CMD_READ,IDE_CMD
	bra.s	.ide_cmd_go
.ide_cmd_wr:
	move.b	#IDE_CMD_WRITE,IDE_CMD
.ide_cmd_go:
	bsr	IDE_Settle400ns		; 400 ns settle delay

	move.w	d3,d2
	subq.w	#1,d2			; sector dbra counter
.ide_sec_loop:
	move.l	#IDE_TIMEOUT,d0
	bsr	IDE_WaitDrq
	bne	sd_rw_fail

	move.l	a4,d0
	btst	#0,d0
	bne.s	.ide_sec_odd

	; Even buffer (ST-RAM or FastRAM/TT-RAM): direct PIO transfer
	movea.l	a4,a0
	tst.w	d7
	bne.s	.ide_even_wr
	bsr	IDE_ReadSector512
	bra.s	.ide_even_adv
.ide_even_wr:
	bsr	IDE_WriteSector512
.ide_even_adv:
	movea.l	a0,a4
	bra.s	.ide_sec_next

	; Odd caller buffer: 1-sector bounce through dma_bounce_buf
.ide_sec_odd:
	tst.w	d7
	bne.s	.ide_odd_wr
	lea	dma_bounce_buf,a0
	bsr	IDE_ReadSector512
	lea	dma_bounce_buf,a0
	movea.l	a4,a1
	bsr	Copy512Bytes
	movea.l	a1,a4
	bra.s	.ide_sec_next
.ide_odd_wr:
	movea.l	a4,a0
	lea	dma_bounce_buf,a1
	bsr	Copy512Bytes
	movea.l	a0,a4
	lea	dma_bounce_buf,a0
	bsr	IDE_WriteSector512

.ide_sec_next:
	dbra	d2,.ide_sec_loop

	tst.w	d7
	beq.s	.ide_chunk_next
	move.l	#IDE_TIMEOUT,d0
	bsr	IDE_WaitNotBusy		; Confirm last sector write committed cleanly
	bne	sd_rw_fail

.ide_chunk_next:
	moveq	#0,d0
	move.w	d3,d0
	add.l	d0,d6
	sub.w	d3,d5
	bne	.ide_chunk_loop
	bra	sd_rw_ok

	ENDC				; ENABLE_IDE

;----------------------------------------
; SD_Init: Discover first ready ACSI, SCSI, or IDE unit (respecting boot_pref).
; Sets cur_pun and sd_type (3=ACSI, 4=IDE, 5=SCSI) when ready.
; Returns d0.b = 0 OK, 1 error (sd_err set).
; Preserves d3-d7/a2-a6. Supervisor mode required.
;----------------------------------------
SD_Init:
	movem.l	d3-d6/a2,-(a7)
	clr.b	sd_type
	clr.b	probe_saw_dev

	tst.b	boot_pref
	bpl.s	.no_pref
	move.b	boot_pref,d0
	andi.b	#$1F,d0
	btst	#4,d0
	bne.s	.pref_ide
	btst	#3,d0
	bne.s	.pref_scsi
	IFNE	ENABLE_ACSI
	cmpi.w	#3,mch_type
	beq.s	.no_pref
	IFGE	ACSI_TARGET_ID
	cmpi.b	#ACSI_TARGET_ID,d0
	bne.s	.no_pref
	ENDC
	move.b	d0,cur_pun
	bsr	SD_ProbeUnit
	beq	.unit_ready
	ENDC
	bra.s	.no_pref
.pref_scsi:
	IFNE	ENABLE_SCSI
	cmpi.w	#3,mch_type
	bne.s	.no_pref
	cmpi.b	#$0E,d0
	bhi.s	.no_pref
	move.b	d0,cur_pun
	bsr	SD_ProbeUnit
	beq	.unit_ready
	ENDC
	bra.s	.no_pref
.pref_ide:
	IFNE	ENABLE_IDE
	tst.b	ide_present
	beq.s	.no_pref
	move.b	d0,cur_pun
	bsr	SD_ProbeUnit
	beq	.unit_ready
	ENDC
.no_pref:

	IFNE	ENABLE_ACSI
	cmpi.w	#3,mch_type
	beq.s	.init_acsi_done
	IFGE	ACSI_TARGET_ID
	moveq	#ACSI_TARGET_ID,d4
	moveq	#ACSI_TARGET_ID,d5
	ELSE
	moveq	#0,d4			; scan ACSI PUN 0..7
	moveq	#7,d5
	ENDC
.scan_id:
	move.b	d4,cur_pun
	bsr	SD_ProbeUnit
	beq	.unit_ready
	addq.b	#1,d4
	cmp.b	d5,d4
	ble.s	.scan_id
.init_acsi_done:
	ENDC

	IFNE	ENABLE_SCSI
	cmpi.w	#3,mch_type
	bne.s	.init_scsi_done
	moveq	#$08,d4			; scan SCSI PUN $08..$0E (IDs 0..6)
.scan_scsi_init:
	move.b	d4,cur_pun
	bsr	SD_ProbeUnit
	beq	.unit_ready
	addq.b	#1,d4
	cmpi.b	#$0E,d4
	ble.s	.scan_scsi_init
.init_scsi_done:
	ENDC

	IFNE	ENABLE_IDE
	tst.b	ide_present
	beq.s	.init_ide_done
	moveq	#$10,d4			; scan IDE PUN $10..$11
.scan_ide_init:
	move.b	d4,cur_pun
	bsr	SD_ProbeUnit
	beq.s	.unit_ready
	addq.b	#1,d4
	cmpi.b	#$11,d4
	ble.s	.scan_ide_init
.init_ide_done:
	ENDC

	; No ready target found
	clr.b	sd_type
	tst.b	probe_saw_dev
	bne.s	.not_ready
	move.b	#ERR_CMD0,sd_err	; no ACSI/SCSI/IDE device responded
	bra.s	.init_err
.not_ready:
	move.b	#ERR_ACMD41,sd_err	; target present, medium/unit not ready
.init_err:
	moveq	#1,d0
	movem.l	(a7)+,d3-d6/a2
	rts

.unit_ready:
	clr.b	sd_err
	btst.b	#4,cur_pun
	bne.s	.ready_ide
	btst.b	#3,cur_pun
	bne.s	.ready_scsi
	move.b	#3,sd_type		; ACSI block-addressed unit ready
	bra.s	.ready_done
.ready_scsi:
	move.b	#5,sd_type		; SCSI-2 unit ready
	bra.s	.ready_done
.ready_ide:
	move.b	#4,sd_type		; IDE LBA28 unit ready
	IFNE	ENABLE_IDE
	bsr	IDE_DetectByteSwap
	ENDC
.ready_done:
	moveq	#0,d0
	movem.l	(a7)+,d3-d6/a2
	rts

;----------------------------------------
; SD_SelectTarget: Query ready units or select active ACSI/SCSI/IDE PUN (API v1.10+, +50)
; Input:  d0.w = -1 (scan PUNs 0..7, 8..14, and 16..17 without changing active unit)
;              or 0..7 (ACSI) / 8..14 (SCSI 0..6) / 16..17 (IDE Master/Slave) to probe and select
; Output: If d0.w < 0:
;           d0.l = 32-bit bitmask of ready units (0..7 ACSI, 8..14 SCSI, 16..17 IDE)
;           d1.w = current active PUN (0..7, 8..14, or 16..17) or -1 if none (sd_type == 0)
;         If d0.w >= 0:
;           d0.l = 0 on success (cur_pun & sd_type updated)
;                  -1 on error (previous cur_pun and sd_type preserved)
; Preserves d2-d7/a2-a6. Supervisor mode required.
;----------------------------------------
SD_SelectTarget:
	movem.l	d2-d7/a2-a6,-(a7)
	move.b	cur_pun,d7		; save previous cur_pun
	move.b	sd_type,d6		; save previous sd_type

	tst.w	d0
	bmi	.scan_all

	cmpi.w	#7,d0
	bls.s	.sel_acsi
	cmpi.w	#14,d0
	bls.s	.sel_scsi
	cmpi.w	#16,d0
	blo	.sel_fail
	cmpi.w	#17,d0
	bhi	.sel_fail

	; Select IDE Master (16) or Slave (17)
	IFNE	ENABLE_IDE
	tst.b	ide_present
	beq	.sel_fail
	move.b	d0,cur_pun
	bsr	SD_ProbeUnit
	tst.l	d0
	bne.s	.sel_restore
	move.b	#4,sd_type
	bsr	IDE_DetectByteSwap
	clr.b	sd_err
	moveq	#0,d0
	movem.l	(a7)+,d2-d7/a2-a6
	rts
	ELSE
	bra.s	.sel_fail
	ENDC

.sel_scsi:
	IFNE	ENABLE_SCSI
	cmpi.w	#3,mch_type
	bne.s	.sel_fail
	move.b	d0,cur_pun
	bsr	SD_ProbeUnit
	tst.l	d0
	bne.s	.sel_restore
	move.b	#5,sd_type
	clr.b	sd_err
	moveq	#0,d0
	movem.l	(a7)+,d2-d7/a2-a6
	rts
	ELSE
	bra.s	.sel_fail
	ENDC

.sel_acsi:
	IFNE	ENABLE_ACSI
	cmpi.w	#3,mch_type
	beq.s	.sel_fail
	IFGE	ACSI_TARGET_ID
	cmpi.w	#ACSI_TARGET_ID,d0
	bne.s	.sel_fail
	ENDC
	move.b	d0,cur_pun
	bsr	SD_ProbeUnit
	tst.l	d0
	bne.s	.sel_restore
	move.b	#3,sd_type
	clr.b	sd_err
	moveq	#0,d0
	movem.l	(a7)+,d2-d7/a2-a6
	rts
	ELSE
	bra.s	.sel_fail
	ENDC

.sel_restore:
	move.b	d7,cur_pun
	move.b	d6,sd_type
.sel_fail:
	moveq	#-1,d0
	movem.l	(a7)+,d2-d7/a2-a6
	rts

.scan_all:
	moveq	#0,d5			; d5.l = 32-bit ready bitmask

	IFNE	ENABLE_ACSI
	cmpi.w	#3,mch_type
	beq.s	.scan_acsi_skip
	IFGE	ACSI_TARGET_ID
	moveq	#ACSI_TARGET_ID,d4
	moveq	#ACSI_TARGET_ID,d3
	ELSE
	moveq	#0,d4
	moveq	#7,d3
	ENDC
.scan_tgt_loop:
	move.b	d4,cur_pun
	bsr	SD_ProbeUnit
	tst.l	d0
	bne.s	.scan_tgt_next
	bset.l	d4,d5
.scan_tgt_next:
	addq.w	#1,d4
	cmp.w	d3,d4
	ble.s	.scan_tgt_loop
.scan_acsi_skip:
	ENDC

	IFNE	ENABLE_SCSI
	cmpi.w	#3,mch_type
	bne.s	.scan_scsi_skip
	moveq	#$08,d4
.scan_scsi_loop:
	move.b	d4,cur_pun
	bsr	SD_ProbeUnit
	tst.l	d0
	bne.s	.scan_scsi_next
	bset.l	d4,d5
.scan_scsi_next:
	addq.w	#1,d4
	cmpi.w	#$0E,d4
	ble.s	.scan_scsi_loop
.scan_scsi_skip:
	ENDC

	IFNE	ENABLE_IDE
	tst.b	ide_present
	beq.s	.scan_ide_skip
	moveq	#$10,d4
.scan_ide_loop:
	move.b	d4,cur_pun
	bsr	SD_ProbeUnit
	tst.l	d0
	bne.s	.scan_ide_next
	bset.l	d4,d5
.scan_ide_next:
	addq.w	#1,d4
	cmpi.w	#$11,d4
	ble.s	.scan_ide_loop
.scan_ide_skip:
	ENDC

	move.b	d7,cur_pun		; restore caller's active target
	move.b	d6,sd_type
	moveq	#-1,d1
	tst.b	d6
	beq.s	.scan_out
	moveq	#0,d1
	move.b	d7,d1
	andi.w	#$1F,d1
.scan_out:
	move.l	d5,d0
	movem.l	(a7)+,d2-d7/a2-a6
	rts

;========================================>
; BIOS Vectors
;

HookupXbiosVectors:
	move.l	$472.w,old_hdv_bpb_vec
	move.l	#hdv_bpb,$472.w

	move.l	$476.w,old_hdv_rw_vec
	move.l	#hdv_rw,$476.w

	move.l	$47E.w,old_hdv_mediach_vec
	move.l	#hdv_mediach,$47E.w
	rts

;----------------------------------------
; InstallFloppyDeselectVbl
; Hooks FloppyDeselVbl into the first free slot in _vblqueue ($456).
;----------------------------------------
InstallFloppyDeselectVbl:
	movem.l	d0/a0-a2,-(a7)
	clr.b	floppy_sel_active
	move.w	NVBLS.w,d0
	cmpi.w	#2,d0
	blo.s	.vbl_done		; Need >= 2 slots (slot 0 is reserved by VDI)
	movea.l	VBLQUEUE.w,a0
	addq.l	#4,a0			; Skip slot 0 (VDI overwrites ($456) on open_wk)
	lea	FloppyDeselVbl(pc),a1
	suba.l	a2,a2			; First empty slot
	subq.w	#2,d0
.scan:
	cmpa.l	(a0),a1
	beq.s	.vbl_done		; Already installed
	tst.l	(a0)
	bne.s	.next
	cmpa.w	#0,a2
	bne.s	.next
	movea.l	a0,a2
.next:
	addq.l	#4,a0
	dbra	d0,.scan
	cmpa.w	#0,a2
	beq.s	.vbl_done
	move.l	a1,(a2)
.vbl_done:
	movem.l	(a7)+,d0/a0-a2
	rts

;----------------------------------------
; FloppyDeselVbl
; On TOS 1.00-1.62, flopvbl refuses to deselect Drive A/B while WD1772 MOTOR ON
; (bit 7) stays set, which never clears without a disk (leaving PSG Port A
; selecting Drive A and the floppy LED lit until A: is accessed). Runs after
; slot 0 (flopvbl): if FLOCK==0 and Drive A or B remains selected continuously
; for FLOPPY_DESEL_TICKS (2.5 s), deselects both drives via PSG Port A.
;----------------------------------------
FloppyDeselVbl:
	tst.w	FLOCK.w
	beq.s	.check_porta
	clr.b	floppy_sel_active
	rts

.check_porta:
	movem.l	d0-d1,-(a7)
	move.w	sr,-(a7)
	ori.w	#$0700,sr
	move.b	#$0E,PSG_REG_SEL.w
	move.b	PSG_REG_SEL.w,d0
	move.b	d0,d1
	andi.b	#$06,d1			; Bits 1..2: /DS0, /DS1 (0 = selected)
	cmpi.b	#$06,d1
	beq.s	.none_selected

	tst.b	floppy_sel_active
	bne.s	.check_timeout
	move.b	#1,floppy_sel_active
	move.l	HZ_200.w,d0
	addi.l	#FLOPPY_DESEL_TICKS,d0
	move.l	d0,floppy_desel_deadline
	bra.s	.keep_waiting

.check_timeout:
	move.l	HZ_200.w,d1
	sub.l	floppy_desel_deadline,d1
	bmi.s	.keep_waiting
	ori.b	#$07,d0			; SIDE0=1, /DS0=1, /DS1=1 (deselect floppies)
	move.b	#$0E,PSG_REG_SEL.w
	move.b	d0,PSG_REG_WR.w
.none_selected:
	clr.b	floppy_sel_active
.keep_waiting:
	move.w	(a7)+,sr
	movem.l	(a7)+,d0-d1
	rts

;----------------------------------------
; InstallTrap1Fix
; Hooks GEMDOS TRAP #1 ($84.w) on TOS 1.00/1.02 to mask bogus $FFFF
; upper-word sign-extension in Dfree ($36) DISKINFO results.
;----------------------------------------
InstallTrap1Fix:
	move.l	$84.w,old_trap1_vec
	move.l	#trap1_handler,$84.w
	rts

	even
	dc.b	"XBRA"
	dc.b	"HDAC"
old_trap1_vec:
	dc.l	0
trap1_handler:
	move.l	a0,-(a7)
	btst.b	#5,4(a7)		; caller in supervisor mode?
	beq.s	.from_user
	lea	10(a7),a0		; TOS 1.00/1.02 68000 exception frame (saved a0 + SR + PC)
	bra.s	.check_fn
.from_user:
	move.l	usp,a0
.check_fn:
	cmpi.w	#$36,(a0)		; GEMDOS Dfree?
	bne.s	.pass_through

	move.l	2(a0),-(a7)		; keep buf for post-call fixup
	move.w	6(a0),-(a7)		; Dfree arg: drv
	move.l	2(a0),-(a7)		; Dfree arg: buf
	move.w	#$36,-(a7)		; Dfree opcode
	pea	.dfree_ret(pc)
	move.w	sr,-(a7)		; supervisor bit set for TOS _enter
	bra.s	.jump_old

.dfree_ret:
	addq.l	#8,a7			; pop Dfree args
	movea.l	(a7)+,a0		; pop buf
	tst.l	d0			; Dfree succeeded?
	bne.s	.dfree_exit
	cmpa.w	#0,a0			; non-NULL buf?
	beq.s	.dfree_exit
	clr.w	(a0)			; b_free   &= $0000FFFF
	clr.w	4(a0)			; b_total  &= $0000FFFF
	clr.w	8(a0)			; b_secsiz &= $0000FFFF
	clr.w	12(a0)			; b_clsiz  &= $0000FFFF
.dfree_exit:
	movea.l	(a7)+,a0		; restore caller's a0
	rte

.pass_through:
	movea.l	(a7)+,a0
.jump_old:
	move.l	old_trap1_vec(pc),-(a7)
	rts

	; hdv_bpb preserves -14(SD_API_Table) / -10(INSTALL_MARKER) public API ABI
	dc.l	SD_API_Table		; -14(hdv_bpb): Pointer to API table
	dc.l	INSTALL_MARKER		; -10(hdv_bpb): Magic marker
old_hdv_bpb:
	move.l	old_hdv_bpb_vec(pc),-(a7)
	rts
hdv_bpb:
	cmp.w	#0,4(a7)
	beq.s	old_hdv_bpb
	cmp.w	#1,4(a7)
	beq.s	old_hdv_bpb
	lea	sd_drive,a0
	lea	tos_bpb,a1
	lea	sd_mediach_flag,a2
	moveq	#MAX_MOUNTED_PARTS-1,d1
.next:
	move.w	(a0)+,d0
	cmp.w	4(a7),d0
	beq.s	.ok
	lea	bpb_size_b(a1),a1
	addq.l	#1,a2
	dbra	d1,.next
	bra.s	old_hdv_bpb
.ok:
	moveq	#MAX_MOUNTED_PARTS-1,d0
	sub.w	d1,d0
	lea	part_is_fat32,a0
	tst.b	0(a0,d0.w)
	bne.s	.bpb_fat32
	clr.b	(a2)			; Acknowledge media change on Getbpb
	move.l	a1,d0
	rts
.bpb_fat32:
	clr.b	(a2)			; Acknowledge media change even on non-TOS (FAT32/LNX)
	moveq	#0,d0			; No native TOS BPB without FAT32.PRG/EXT2.XFS
	rts
	even
old_hdv_bpb_vec:
	dc.l	0

	even
	dc.b	"XBRA"
	dc.b	"HDAC"
old_hdv_rw_vec:
	dc.l	0
hdv_rw:
	btst.b	#3,5(a7)		; rwflag bit 3 = AHDI 3.0+ physical mode
	bne.s	.phys_rw
	cmp.w	#0,14(a7)
	beq.w	.pass_rw
	cmp.w	#1,14(a7)
	beq.w	.pass_rw
	lea	sd_drive,a0
	lea	sd_first_sector,a1
	lea	part_info,a2
	moveq	#MAX_MOUNTED_PARTS-1,d1
.next:
	move.w	(a0)+,d0
	cmp.w	14(a7),d0
	beq.s	.DevOK
	addq.l	#4,a1
	adda.w	#PART_INFO_SIZE,a2
	dbra	d1,.next
	bra.w	.pass_rw
.phys_rw:
	move.w	14(a7),d0		; dev_phys = 2 + PUN (2..9 ACSI, 18..19 IDE)
	subq.w	#2,d0
	cmpi.w	#17,d0
	bhi.w	.pass_rw
	move.l	pun_device_mask,d1
	btst.l	d0,d1
	beq.w	.pass_rw
	tst.l	6(a7)
	beq.w	.mediach_noop
	tst.w	10(a7)
	ble.w	.mediach_noop
	move.b	cur_pun,-(a7)		; +2 bytes on stack: preserve active PUN
	move.b	d0,cur_pun
	move.l	6+2(a7),a0
	move.w	10+2(a7),d1
	moveq	#0,d0
	move.w	12+2(a7),d0
	cmpi.w	#-1,d0
	bne.s	.rw_unscaled_exec
	move.l	16+2(a7),d0
	bra.s	.rw_unscaled_exec
.DevOK:
	moveq	#MAX_MOUNTED_PARTS-1,d0
	sub.w	d1,d0			; d0.w = mounted slot index
	lea	sd_mediach_flag,a0
	tst.l	6(a7)
	bne.s	.has_buf
	move.b	11(a7),0(a0,d0.w)	; Rwabs(rw, NULL, mode, ...) updates mediach state
	bra.w	.mediach_noop
.has_buf:
	btst.b	#1,5(a7)		; rwflag bit 1: ignore media change?
	bne.s	.chk_ok
	tst.b	0(a0,d0.w)
	beq.s	.chk_ok
	moveq	#-14,d0			; E_CHNG: force TOS re-login + cache invalidation
	rts
.chk_ok:
	tst.w	10(a7)
	ble.w	.mediach_noop
	lea	part_is_fat32,a0
	tst.b	0(a0,d0.w)
	bne.s	.fat32_logical_err

	lea	part_pun_id,a0
	move.b	cur_pun,-(a7)		; +2 bytes on stack: preserve active PUN
	move.b	0(a0,d0.w),cur_pun	; route I/O to this partition's PUN

	move.l	6+2(a7),a0
	move.w	10+2(a7),d1
	moveq	#0,d0
	move.w	12+2(a7),d0
	cmpi.w	#-1,d0
	bne.s	.ok
	move.l	16+2(a7),d0
.ok:
	cmpi.w	#1,p_scale_w(a2)
	bne.s	.scaled_rw
	add.l	(a1),d0
.rw_unscaled_exec:
	btst.b	#0,5+2(a7)
	bne.s	.write
	bsr	SD_ReadData
	move.b	(a7)+,cur_pun
	tst.l	d0
	beq.s	.done
	moveq	#-11,d0			; EREADF
	rts
.write:
	bsr	SD_WriteData
	move.b	(a7)+,cur_pun
	tst.l	d0
	beq.s	.done
	moveq	#-10,d0			; EWRITF
.done:
	rts
.fat32_logical_err:
	btst.b	#0,5(a7)
	bne.s	.fat32_wr_err
	moveq	#-11,d0			; EREADF
	rts
.fat32_wr_err:
	moveq	#-10,d0			; EWRITF
	rts

.scaled_rw:
	movem.l	d3-d7/a3-a5,-(a7)
	btst.b	#0,5+34(a7)		; rwflag bit 0 (2 + 32 bytes pushed)
	sne	d4			; d4.b: $FF=write, 0=read
	move.w	d1,d5			; d5.w = remaining logical count
	move.l	d0,d7			; d7.l = current logical recno
	movea.l	(a1),a3			; a3 = partition start physical LBA
	movea.l	a0,a4			; a4 = current DMA buffer
	move.w	p_shift_w(a2),d2
	move.l	#512,d6
	lsl.l	d2,d6			; d6.l = logical recsiz in bytes

.srw_loop:
	cmp.l	p_l_data_l(a2),d7
	bcs.s	.srw_meta

	; Bulk DATA transfer: chunk <= 256 logical sectors so (d3 * S) <= 8192
.srw_bulk_loop:
	move.w	d5,d3
	cmpi.w	#256,d3
	bls.s	.srw_bulk_cnt_ok
	move.w	#256,d3
.srw_bulk_cnt_ok:
	move.l	d7,d0
	sub.l	p_l_data_l(a2),d0
	move.w	p_shift_w(a2),d2
	lsl.l	d2,d0
	add.l	p_data_off_l(a2),d0
	add.l	a3,d0
	move.w	d3,d1
	lsl.w	d2,d1			; phys count = chunk * S
	movea.l	a4,a0
	tst.b	d4
	bne.s	.srw_bulk_wr
	bsr	SD_ReadData
	tst.l	d0
	bne	.srw_read_err
	bra.s	.srw_bulk_next
.srw_bulk_wr:
	bsr	SD_WriteData
	tst.l	d0
	bne	.srw_write_err
.srw_bulk_next:
	moveq	#0,d0
	move.w	d3,d0
	add.l	d0,d7			; advance logical recno
	move.w	d6,d0
	mulu.w	d3,d0			; chunk * recsiz (32-bit unsigned)
	adda.l	d0,a4			; advance DMA buffer
	sub.w	d3,d5
	bne.s	.srw_bulk_loop
	bra	.srw_ok

.srw_meta:
	; Single logical record inside BOOT / FAT1 / FAT2 / ROOT
	move.w	p_shift_w(a2),d2
	tst.l	d7
	bne.s	.not_boot
	moveq	#0,d0			; phys_off = 0
	moveq	#0,d1
	move.w	p_fat1_off_w(a2),d1	; phys_end = resvd_phys
	bra.s	.meta_xfer
.not_boot:
	cmp.l	p_l_fat2_l(a2),d7
	bcc.s	.not_fat1
	move.l	d7,d0
	subq.l	#1,d0
	lsl.l	d2,d0
	moveq	#0,d1
	move.w	p_fat1_off_w(a2),d1
	add.l	d1,d0
	move.w	p_fat1_end_w(a2),d1
	bra.s	.meta_xfer
.not_fat1:
	cmp.l	p_l_root_l(a2),d7
	bcc.s	.is_root
	move.l	d7,d0
	sub.l	p_l_fat2_l(a2),d0
	lsl.l	d2,d0
	moveq	#0,d1
	move.w	p_fat2_off_w(a2),d1
	add.l	d1,d0
	move.w	p_fat2_end_w(a2),d1
	bra.s	.meta_xfer
.is_root:
	move.l	d7,d0
	sub.l	p_l_root_l(a2),d0
	lsl.l	d2,d0
	moveq	#0,d1
	move.w	p_root_off_w(a2),d1
	add.l	d1,d0
	move.w	p_root_end_w(a2),d1

.meta_xfer:
	; d0.l = phys_off, d1.l = phys_end -> avail = d1 - d0
	sub.l	d0,d1
	bgt.s	.avail_pos
	moveq	#0,d1
.avail_pos:
	moveq	#0,d3
	move.w	p_scale_w(a2),d3
	cmp.l	d3,d1
	bls.s	.cnt_clamped
	move.l	d3,d1
.cnt_clamped:
	; d1.w = to_xfer (0..S), d3.w = S, d0.l = phys_off
	add.l	a3,d0			; absolute SD LBA
	movea.l	a4,a0			; buf
	tst.b	d4
	bne.s	.meta_write

	; Read metadata record + zero-pad trailing unmapped sectors
	tst.w	d1
	beq.s	.meta_pad
	movem.l	d1/d3/d7,-(a7)
	bsr	SD_ReadData
	movem.l	(a7)+,d1/d3/d7
	tst.l	d0
	bne.s	.srw_read_err
.meta_pad:
	sub.w	d1,d3			; pad_sectors = S - to_xfer
	beq.s	.meta_next
	moveq	#9,d0
	lsl.l	d0,d1
	movea.l	a4,a0
	adda.l	d1,a0
	lsl.w	d0,d3
	subq.w	#1,d3
.pad_clr:
	clr.b	(a0)+
	dbra	d3,.pad_clr
	bra.s	.meta_next

.meta_write:
	tst.w	d1
	beq.s	.meta_next
	move.l	d7,-(a7)
	bsr	SD_WriteData
	move.l	(a7)+,d7
	tst.l	d0
	bne.s	.srw_write_err

.meta_next:
	adda.l	d6,a4
	addq.l	#1,d7
	subq.w	#1,d5
	bne	.srw_loop

.srw_ok:
	movem.l	(a7)+,d3-d7/a3-a5
	move.b	(a7)+,cur_pun
	moveq	#0,d0
	rts
.srw_read_err:
	movem.l	(a7)+,d3-d7/a3-a5
	move.b	(a7)+,cur_pun
	moveq	#-11,d0			; EREADF
	rts
.srw_write_err:
	movem.l	(a7)+,d3-d7/a3-a5
	move.b	(a7)+,cur_pun
	moveq	#-10,d0			; EWRITF
	rts
.mediach_noop:
	moveq	#0,d0
	rts
.pass_rw:
	move.l	old_hdv_rw_vec(pc),-(a7)
	rts

	even
	dc.b	"XBRA"
	dc.b	"HDAC"
old_hdv_mediach_vec:
	dc.l	0
hdv_mediach:
	cmp.w	#0,4(a7)
	beq.s	.pass_mediach
	cmp.w	#1,4(a7)
	beq.s	.pass_mediach
	lea	sd_drive,a0
	lea	sd_mediach_flag,a1
	moveq	#MAX_MOUNTED_PARTS-1,d1
.next:
	move.w	(a0)+,d0
	cmp.w	4(a7),d0
	beq.s	.ok
	addq.l	#1,a1
	dbra	d1,.next
	bra.s	.pass_mediach
.ok:
	moveq	#0,d0
	move.b	(a1),d0			; Returns 2 (MEDIACHANGE) until Getbpb clears it
	rts
.pass_mediach:
	move.l	old_hdv_mediach_vec(pc),-(a7)
	rts

;----------------------------------------
; UpdatePunInfo: Maintain Atari AHDI 3.0+ PUN_INFO struct at pun_ptr ($516.w).
; Preserves all registers. Supervisor mode required.
;----------------------------------------
PUN_PTR		equ	$0516
PUN_MAGIC	equ	$41484449	; 'AHDI'
PUN_INFO_SIZE	equ	158		; 2 + 16 + 64 + 4 + 4 + 2 + 2 + 64

UpdatePunInfo:
	movem.l	d0-d5/a0-a5,-(a7)
	movea.l	PUN_PTR.w,a5
	cmpa.w	#0,a5
	beq.s	.init_ours
	cmpa.l	#pun_info,a5
	beq.s	.have_pun
	cmpi.l	#PUN_MAGIC,82(a5)
	bne.s	.init_ours
	lea	82(a5),a0
	cmpa.l	86(a5),a0
	beq.s	.have_pun

.init_ours:
	lea	pun_info,a5
	movea.l	a5,a0
	moveq	#(PUN_INFO_SIZE/2)-1,d0
.clr_pi:
	clr.w	(a0)+
	dbra	d0,.clr_pi
	lea	2(a5),a0
	moveq	#15,d0
.fill_ff:
	move.b	#$FF,(a0)+
	dbra	d0,.fill_ff
	move.l	#PUN_MAGIC,82(a5)
	lea	82(a5),a0
	move.l	a0,86(a5)
	move.w	#$0300,90(a5)
	move.w	#512,92(a5)
	move.l	a5,PUN_PTR.w

.have_pun:
	move.w	pun_owned_mask,d3
	moveq	#2,d1
.clr_owned:
	btst.l	d1,d3
	beq.s	.next_clr
	move.b	#$FF,2(a5,d1.w)
	move.w	d1,d0
	lsl.w	#2,d0
	clr.l	18(a5,d0.w)
.next_clr:
	addq.w	#1,d1
	cmpi.w	#16,d1
	blo.s	.clr_owned

	clr.w	d3
	move.w	#512,d4
	tst.b	is_emutos
	bne.s	.scan_slots
	move.w	max_log_scale,d0
	moveq	#9,d1
	lsl.w	d1,d0
	cmp.w	d4,d0
	bls.s	.scan_slots
	move.w	d0,d4
.scan_slots:
	lea	sd_drive,a0
	lea	sd_first_sector,a1
	lea	part_pun_id,a2
	lea	tos_bpb,a3
	moveq	#MAX_MOUNTED_PARTS-1,d2
.slot_loop:
	move.w	(a0)+,d1
	bmi.s	.slot_skip
	cmpi.w	#16,d1
	bhs.s	.slot_skip
	bset.l	d1,d3
	move.b	(a2),2(a5,d1.w)		; Copy AHDI PUN ($00..$07 or $10..$11) directly
	move.w	d1,d0
	lsl.w	#2,d0
	move.l	(a1),18(a5,d0.w)
	move.w	(a3),d0
	cmp.w	d4,d0
	bls.s	.slot_skip
	move.w	d0,d4
.slot_skip:
	addq.l	#4,a1
	addq.l	#1,a2
	lea	bpb_size_b(a3),a3
	dbra	d2,.slot_loop

	move.w	d3,pun_owned_mask
	cmp.w	92(a5),d4
	bls.s	.count_puns
	move.w	d4,92(a5)

.count_puns:
	moveq	#0,d3
	moveq	#2,d1
.cnt_drv:
	move.b	2(a5,d1.w),d0
	bmi.s	.cnt_next
	andi.w	#$1F,d0			; Keep ACSI/SCSI/IDE PUN bits (0..17)
	bset.l	d0,d3
.cnt_next:
	addq.w	#1,d1
	cmpi.w	#16,d1
	blo.s	.cnt_drv
	moveq	#0,d4
	moveq	#17,d2			; Count unique physical units across PUN 0..17
.pop_cnt:
	btst.l	d2,d3
	beq.s	.pop_next
	addq.w	#1,d4
.pop_next:
	dbra	d2,.pop_cnt
	move.w	d4,(a5)

	movem.l	(a7)+,d0-d5/a0-a5
	rts

;========================================>
; XHDI 1.30 Cookie & Handler (FreeMiNT / MagiC / EXT2 / NEWFATFS support)
;========================================>

XHDI_COOKIE	equ	$58484449	; 'XHDI'
XHDI_MAGIC	equ	$27011992	; Mandatory longword at -4(XHDI_Entry)
XHDI_VERSION	equ	$0130		; XHDI 1.30
P_COOKIES	equ	$05A0

;----------------------------------------
; InstallXhdiCookie: Install ('XHDI', #XHDI_Entry) into _p_cookies ($5A0.w).
; Preserves all registers. Supervisor mode required.
;----------------------------------------
InstallXhdiCookie:
	movem.l	d0-d2/a0-a1,-(a7)
	movea.l	P_COOKIES.w,a0
	cmpa.w	#0,a0
	bne.s	.scan_jar
	; TOS 1.00/1.02 with no cookie jar: install resident 8-slot fallback jar
	lea	xhdi_cookie_jar,a0
	move.l	#XHDI_COOKIE,(a0)
	move.l	#XHDI_Entry,4(a0)
	clr.l	8(a0)
	move.l	#8,12(a0)
	move.l	a0,P_COOKIES.w
	bra.s	.ck_done
.scan_jar:
	moveq	#0,d1			; used slot count (excluding terminator)
.ck_loop:
	move.l	(a0),d0
	beq.s	.ck_end
	cmpi.l	#XHDI_COOKIE,d0
	beq.s	.ck_replace
	addq.l	#1,d1
	addq.l	#8,a0
	bra.s	.ck_loop
.ck_replace:
	move.l	#XHDI_Entry,4(a0)
	bra.s	.ck_done
.ck_end:
	move.l	4(a0),d2		; total jar capacity (in entries)
	addq.l	#2,d1			; need used + new + terminator <= capacity
	cmp.l	d2,d1
	bhi.s	.ck_done		; jar full: skip safely
	move.l	#XHDI_COOKIE,(a0)
	move.l	#XHDI_Entry,4(a0)
	clr.l	8(a0)
	move.l	d2,12(a0)
.ck_done:
	movem.l	(a7)+,d0-d2/a0-a1
	rts

;----------------------------------------
; XHDI_Entry: CDECL dispatcher for XHDI 1.30.
; Stack at entry: (sp)=retaddr, 4(sp)=opcode.w, 6(sp)..=args.
; Preserves d1-d7/a0-a6; returns result in d0.l.
;----------------------------------------
	even
	dc.l	XHDI_MAGIC		; -4(XHDI_Entry): mandatory XHDI magic
XHDI_Entry:
	movem.l	d1-d7/a0-a6,-(a7)	; 14 regs = 56 bytes
	lea	60(a7),a5		; a5 -> opcode.w, 2(a5) -> first arg
	moveq	#0,d0
	move.w	(a5),d0
	cmpi.w	#19,d0
	bhi.s	.xh_einvfn
	add.w	d0,d0
	move.w	.xh_jtbl(pc,d0.w),d0
	jmp	.xh_jtbl(pc,d0.w)

.xh_jtbl:
	dc.w	.xh_getversion-.xh_jtbl		; 0:  XHGetVersion
	dc.w	.xh_inqtarget-.xh_jtbl		; 1:  XHInqTarget
	dc.w	.xh_ok-.xh_jtbl			; 2:  XHReserve
	dc.w	.xh_ok-.xh_jtbl			; 3:  XHLock
	dc.w	.xh_ok-.xh_jtbl			; 4:  XHStop
	dc.w	.xh_einvfn-.xh_jtbl		; 5:  XHEject
	dc.w	.xh_drvmap-.xh_jtbl		; 6:  XHDrvMap
	dc.w	.xh_inqdev-.xh_jtbl		; 7:  XHInqDev
	dc.w	.xh_inqdriver-.xh_jtbl		; 8:  XHInqDriver
	dc.w	.xh_einvfn-.xh_jtbl		; 9:  XHNewCookie
	dc.w	.xh_readwrite-.xh_jtbl		; 10: XHReadWrite
	dc.w	.xh_inqtarget2-.xh_jtbl		; 11: XHInqTarget2
	dc.w	.xh_inqdev2-.xh_jtbl		; 12: XHInqDev2
	dc.w	.xh_einvfn-.xh_jtbl		; 13: XHDriverSpecial
	dc.w	.xh_getcapacity-.xh_jtbl	; 14: XHGetCapacity
	dc.w	.xh_ok-.xh_jtbl			; 15: XHMediumChanged (0 = unchanged)
	dc.w	.xh_einvfn-.xh_jtbl		; 16: XHMiNTInfo
	dc.w	.xh_doslimits-.xh_jtbl		; 17: XHDOSLimits
	dc.w	.xh_einvfn-.xh_jtbl		; 18: XHLastAccess
	dc.w	.xh_einvfn-.xh_jtbl		; 19: XHReaccess

.xh_ok:
	moveq	#0,d0
.xh_ret:
	movem.l	(a7)+,d1-d7/a0-a6
	rts
.xh_einvfn:
	moveq	#-32,d0			; EINVFN
	bra.s	.xh_ret
.xh_eundev:
	moveq	#-15,d0			; EUNDEV
	bra.s	.xh_ret
.xh_edrive:
	moveq	#-46,d0			; EDRIVE
	bra.s	.xh_ret

; 0: XHGetVersion() -> $0130
.xh_getversion:
	move.l	#XHDI_VERSION,d0
	bra.s	.xh_ret

; Validate major/minor at 2(a5)/4(a5): returns d1.w = major if valid, else pops to .xh_eundev
.xh_check_unit:
	tst.w	4(a5)			; minor must be 0
	bne.s	.xh_cu_bad
	move.w	2(a5),d1		; major
	cmpi.w	#17,d1
	bhi.s	.xh_cu_bad
	move.l	pun_device_mask,d0
	btst.l	d1,d0
	beq.s	.xh_cu_bad
	rts
.xh_cu_bad:
	addq.l	#4,a7			; drop return address
	bra.s	.xh_eundev

; 1: XHInqTarget(major, minor, *blocksize, *flags, *product_name)
.xh_inqtarget:
	moveq	#33,d3			; max product_name length (incl. NUL)
	bra.s	.xh_inqtarget_common
; 11: XHInqTarget2(major, minor, *blocksize, *flags, *product_name, stringlen)
.xh_inqtarget2:
	move.w	18(a5),d3
.xh_inqtarget_common:
	bsr.s	.xh_check_unit		; d1.w = major (0..17)
	movea.l	6(a5),a0		; *blocksize
	cmpa.w	#0,a0
	beq.s	.xh_it_no_bs
	move.l	#512,(a0)
.xh_it_no_bs:
	movea.l	10(a5),a0		; *device_flags
	cmpa.w	#0,a0
	beq.s	.xh_it_no_fl
	clr.l	(a0)
.xh_it_no_fl:
	movea.l	14(a5),a0		; *product_name
	cmpa.w	#0,a0
	beq.s	.xh_ok
	tst.w	d3
	beq.s	.xh_ok
	lea	XhProdIDE(pc),a1
	cmpi.w	#16,d1
	bhs.s	.xh_it_copy
	lea	XhProdSCSI(pc),a1
	cmpi.w	#8,d1
	bhs.s	.xh_it_copy
	lea	XhProdACSI(pc),a1
.xh_it_copy:
	bsr	.xh_strncpy
	bra	.xh_ok

; 6: XHDrvMap() -> 32-bit bitmask of BIOS drives managed by HDACSIST
.xh_drvmap:
	moveq	#0,d0
	lea	sd_drive,a0
	moveq	#MAX_MOUNTED_PARTS-1,d2
.xh_dm_lp:
	move.w	(a0)+,d1
	bmi.s	.xh_dm_nx
	cmpi.w	#32,d1
	bhs.s	.xh_dm_nx
	bset.l	d1,d0
.xh_dm_nx:
	dbra	d2,.xh_dm_lp
	bra	.xh_ret

; Find mounted slot for bios_device at 2(a5). Returns d2.w = slot (0..13), else jumps to .xh_edrive
.xh_find_slot:
	move.w	2(a5),d1		; bios_device
	lea	sd_drive,a0
	moveq	#0,d2
.xh_fs_lp:
	cmp.w	(a0)+,d1
	beq.s	.xh_fs_ok
	addq.w	#1,d2
	cmpi.w	#MAX_MOUNTED_PARTS,d2
	blo.s	.xh_fs_lp
	addq.l	#4,a7
	bra	.xh_edrive
.xh_fs_ok:
	rts

; 7: XHInqDev(bios_dev, *major, *minor, *start_sector, *bpb)
.xh_inqdev:
	moveq	#0,d4			; flag: XHInqDev (not Dev2)
	bra.s	.xh_inqdev_common
; 12: XHInqDev2(bios_dev, *major, *minor, *start_sector, *bpb, *blocks, *partid)
.xh_inqdev2:
	moveq	#1,d4			; flag: XHInqDev2
.xh_inqdev_common:
	bsr.s	.xh_find_slot		; d2.w = slot index
	movea.l	4(a5),a0		; *major
	cmpa.w	#0,a0
	beq.s	.xh_id_no_maj
	lea	part_pun_id,a1
	moveq	#0,d0
	move.b	0(a1,d2.w),d0
	move.w	d0,(a0)
.xh_id_no_maj:
	movea.l	8(a5),a0		; *minor
	cmpa.w	#0,a0
	beq.s	.xh_id_no_min
	clr.w	(a0)
.xh_id_no_min:
	move.w	d2,d3
	lsl.w	#2,d3			; d3 = slot * 4
	movea.l	12(a5),a0		; *start_sector
	cmpa.w	#0,a0
	beq.s	.xh_id_no_st
	lea	sd_first_sector,a1
	move.l	0(a1,d3.w),(a0)
.xh_id_no_st:
	movea.l	16(a5),a0		; *bpb
	cmpa.w	#0,a0
	beq.s	.xh_id_no_bpb
	lea	part_is_fat32,a1
	tst.b	0(a1,d2.w)
	bne.s	.xh_id_zero_bpb
	move.w	d2,d0
	mulu.w	#bpb_size_b,d0
	lea	tos_bpb,a1
	adda.w	d0,a1
	moveq	#bpb_size-1,d0
.xh_id_cpbpb:
	move.w	(a1)+,(a0)+
	dbra	d0,.xh_id_cpbpb
	bra.s	.xh_id_no_bpb
.xh_id_zero_bpb:
	moveq	#bpb_size-1,d0
.xh_id_zrbpb:
	clr.w	(a0)+
	dbra	d0,.xh_id_zrbpb
.xh_id_no_bpb:
	tst.w	d4
	beq	.xh_ok
	; XHInqDev2 extra outputs: 20(a5) = *blocks, 24(a5) = *partid
	movea.l	20(a5),a0		; *blocks
	cmpa.w	#0,a0
	beq.s	.xh_id_no_blk
	lea	part_num_sectors,a1
	move.l	0(a1,d3.w),(a0)
.xh_id_no_blk:
	movea.l	24(a5),a0		; *partid (3 bytes, NOT NUL-terminated)
	cmpa.w	#0,a0
	beq	.xh_ok
	lea	part_mbr_type,a1
	move.b	0(a1,d2.w),d0
	cmpi.b	#$83,d0
	beq.s	.xh_id_lnx
	clr.b	(a0)+			; Official XHDI DOS MBR ID: 0, 'D', ptype
	move.b	#'D',(a0)+
	move.b	d0,(a0)
	bra	.xh_ok
.xh_id_lnx:
	move.b	#'L',(a0)+
	move.b	#'N',(a0)+
	move.b	#'X',(a0)
	bra	.xh_ok

; 8: XHInqDriver(bios_dev, *name, *version, *company, *ahdi_version, *maxIPL)
.xh_inqdriver:
	bsr	.xh_find_slot
	movea.l	4(a5),a0		; *name (max 17)
	cmpa.w	#0,a0
	beq.s	.xh_idr_v
	lea	XhDrvName(pc),a1
	moveq	#17,d3
	bsr.s	.xh_strncpy
.xh_idr_v:
	movea.l	8(a5),a0		; *version (max 7)
	cmpa.w	#0,a0
	beq.s	.xh_idr_c
	lea	XhDrvVer(pc),a1
	moveq	#7,d3
	bsr.s	.xh_strncpy
.xh_idr_c:
	movea.l	12(a5),a0		; *company (max 17)
	cmpa.w	#0,a0
	beq.s	.xh_idr_a
	lea	XhDrvName(pc),a1
	moveq	#17,d3
	bsr.s	.xh_strncpy
.xh_idr_a:
	movea.l	16(a5),a0		; *ahdi_version
	cmpa.w	#0,a0
	beq.s	.xh_idr_i
	move.w	#$0300,(a0)
.xh_idr_i:
	movea.l	20(a5),a0		; *maxIPL
	cmpa.w	#0,a0
	beq	.xh_ok
	move.w	#5,(a0)
	bra	.xh_ok

; Copy NUL-terminated string from a1 to a0, max d3.w bytes (including NUL). Clobbers d0/d3/a0/a1.
.xh_strncpy:
	subq.w	#1,d3
	ble.s	.xh_sc_end
.xh_sc_lp:
	move.b	(a1)+,d0
	beq.s	.xh_sc_end
	move.b	d0,(a0)+
	subq.w	#1,d3
	bne.s	.xh_sc_lp
.xh_sc_end:
	clr.b	(a0)
	rts

; 10: XHReadWrite(major, minor, rwflag, recno, count, buf)
.xh_readwrite:
	bsr	.xh_check_unit		; d1.w = major
	move.w	12(a5),d2		; count
	beq	.xh_ok
	move.b	cur_pun,-(a7)
	move.b	d1,cur_pun
	move.l	8(a5),d0		; recno (LBA)
	move.w	d2,d1			; count
	movea.l	14(a5),a0		; buf
	btst.b	#0,7(a5)		; rwflag bit 0: 0=read, 1=write
	bne.s	.xh_rw_wr
	bsr	SD_ReadData
	move.b	(a7)+,cur_pun
	tst.l	d0
	beq	.xh_ok
	moveq	#-11,d0			; EREADF
	bra	.xh_ret
.xh_rw_wr:
	bsr	SD_WriteData
	move.b	(a7)+,cur_pun
	tst.l	d0
	beq	.xh_ok
	moveq	#-10,d0			; EWRITF
	bra	.xh_ret

; 14: XHGetCapacity(major, minor, *blocks, *blocksize)
.xh_getcapacity:
	bsr	.xh_check_unit		; d1.w = major
	move.b	cur_pun,-(a7)
	move.b	d1,cur_pun
	bsr	SD_ReadCapacity		; d0.l = total 512-byte sectors (0 on error)
	move.b	(a7)+,cur_pun
	tst.l	d0
	beq	.xh_eundev
	movea.l	6(a5),a0		; *blocks
	cmpa.w	#0,a0
	beq.s	.xh_gc_bs
	move.l	d0,(a0)
.xh_gc_bs:
	movea.l	10(a5),a0		; *blocksize
	cmpa.w	#0,a0
	beq	.xh_ok
	move.l	#512,(a0)
	bra	.xh_ok

; 17: XHDOSLimits(which, limit)
.xh_doslimits:
	tst.l	4(a5)			; limit != 0 -> setting limits not supported
	bne	.xh_einvfn
	move.w	2(a5),d1		; which
	cmpi.w	#14,d1
	bhi	.xh_einvfn
	lsl.w	#2,d1
	move.l	.xh_dl_tbl(pc,d1.w),d0
	bra	.xh_ret
.xh_dl_tbl:
	dc.l	16384			; 0:  XH_DL_SECSIZ
	dc.l	1			; 1:  XH_DL_MINFAT
	dc.l	2			; 2:  XH_DL_MAXFAT
	dc.l	1			; 3:  XH_DL_MINSPC
	dc.l	64			; 4:  XH_DL_MAXSPC
	dc.l	32767			; 5:  XH_DL_CLUSTS
	dc.l	$7FFFFFFF		; 6:  XH_DL_MAXSEC
	dc.l	16			; 7:  XH_DL_DRIVES
	dc.l	32768			; 8:  XH_DL_CLSIZB
	dc.l	512			; 9:  XH_DL_RDLEN
	dc.l	-32			; 10: reserved
	dc.l	-32			; 11: reserved
	dc.l	4084			; 12: XH_DL_CLUSTS12
	dc.l	$0FFFFFF6		; 13: XH_DL_CLUSTS32
	dc.l	1			; 14: XH_DL_BFLAGS

XhDrvName:	dc.b	"HDACSIST",0
XhDrvVer:	dc.b	"1.4.1",0
XhProdACSI:	dc.b	"HDACSIST ACSI Disk",0
XhProdSCSI:	dc.b	"HDACSIST SCSI Disk",0
XhProdIDE:	dc.b	"HDACSIST IDE Disk",0
	even

;========================================>
; Utils

PrintMsg:
	move.l	a0,-(a7)
	move.w	#$09,-(a7)
	trap	#1
	addq.l	#6,a7
	rts

;----------------------------------------
; Delay: d0.l = ticks at 200 Hz (5 ms each). Clobbers d0.
; Supervisor mode required (_hz_200).
;----------------------------------------
Delay:
	movem.l	d1-d2,-(a7)
	move.l	HZ_200.w,d1		; start tick
.w:
	move.l	HZ_200.w,d2
	sub.l	d1,d2			; wrap-safe elapsed ticks
	cmp.l	d0,d2
	blo.s	.w
	movem.l	(a7)+,d1-d2
	rts

LE_2_BE_W:
	move.b	1(a0),d0
	lsl.w	#8,d0
	move.b	(a0),d0
	rts

LE_2_BE_L:
	addq.l	#4,a0
	move.b	-(a0),d0
	lsl.w	#8,d0
	move.b	-(a0),d0
	swap	d0
	move.b	-(a0),d0
	lsl.w	#8,d0
	move.b	-(a0),d0
	rts

DivU32ByPowerOfTwo:
	moveq	#0,d2
	moveq	#1,d3
.again:
	cmp.w	d1,d3
	bge.s	.found
	addq.w	#1,d2
	add.w	d3,d3
	bne.s	.again
.found:
	lsr.l	d2,d0
	rts

;========================================>

	section	data
	even

	IFNE	ENABLE_ACSI+ENABLE_SCSI
CMD_TEST_UNIT_READY:
	dc.b	$00,$00,$00,$00,$00,$00
CMD_REQUEST_SENSE:
	dc.b	$03,$00,$00,$00,$10,$00
CMD_INQUIRY:
	dc.b	$12,$00,$00,$00,$20,$00
CMD_READ_CAPACITY:
	dc.b	$1F,$25,$00,$00,$00,$00,$00,$00,$00,$00,$00
	ENDC

MsgInit:
	dc.b	$0D,$0A,$1B,$70
	dc.b	"HDACSIST - Atari ST/Falcon Disk Driver"
	dc.b	$0D,$0A,$1B,$71
	dc.b	"MBR + FAT12/16/32 TOS Driver",$0D,$0A
	IFNE	ENABLE_ACSI+ENABLE_IDE+ENABLE_SCSI
	dc.b	"Driver v1.4.1 ("
	IFNE	ENABLE_ACSI
	dc.b	"ACSI"
	IFNE	ENABLE_IDE+ENABLE_SCSI
	dc.b	"+"
	ENDC
	ENDC
	IFNE	ENABLE_IDE
	dc.b	"IDE"
	IFNE	ENABLE_SCSI
	dc.b	"+"
	ENDC
	ENDC
	IFNE	ENABLE_SCSI
	dc.b	"SCSI"
	ENDC
	dc.b	"+XHDI)",$0D,$0A
	ELSE
	dc.b	"Driver v1.4.1 (XHDI)",$0D,$0A
	ENDC
	dc.b	"Disk Init...",$0D,$0A,0

MsgAlreadyInstalled:	dc.b	"Driver already installed !",$0D,$0A,0
MsgOK:		dc.b	"OK",$0D,$0A,0
MsgUnitACSI:	dc.b	"ACSI ",0
MsgUnitSCSI:	dc.b	"SCSI ",0
MsgUnitIDE:	dc.b	"IDE ",0
MsgColonSpace:	dc.b	": ",0
MsgUnformatted:	dc.b	"Unformatted (no MBR/FAT)",$0D,$0A,0
MsgEmptyMBR:	dc.b	"Empty MBR (no parts)",$0D,$0A,0
MsgReadErr:	dc.b	"Read error",$0D,$0A,0
MsgBadBPB:	dc.b	"Invalid BPB",$0D,$0A,0
MsgNoDisk:	dc.b	"No disk found",$0D,$0A,0
MsgNotReady:	dc.b	"Drive not ready",$0D,$0A,0
MsgNoParts:	dc.b	"No valid partitions",$0D,$0A,0
MsgF32:		dc.b	"FAT32",$0D,$0A,0
MsgLinux:	dc.b	"Linux (LNX)",$0D,$0A,0
MsgNotF16:	dc.b	"Error: Not "
MsgF16:		dc.b	"FAT16",$0D,$0A,0
MsgF12:		dc.b	"FAT12",$0D,$0A,0
MsgHook:	dc.b	"Initializing...",$0D,$0A,0
MsgBPB:		dc.b	"Reading BPB: ",0
MsgAltSkipped:	dc.b	$0D,$0A,"HDACSIST skipped (Alt)",$0D,$0A,0
MsgCtrlBootA:	dc.b	"Booting from A: (Ctrl)",$0D,$0A,0

	section	bss
	even

GlobalProgramSize:	ds.l	1
sstack:			ds.l	1
sd_drive:		ds.w	MAX_MOUNTED_PARTS
sd_first_sector:	ds.l	MAX_MOUNTED_PARTS
part_num_sectors:	ds.l	MAX_MOUNTED_PARTS
cur_first_sector:	ds.l	mbr_n_partitions
cur_part_sectors:	ds.l	mbr_n_partitions
tmp_part_sectors:	ds.l	1
ext_base_lba:		ds.l	1
cur_ebr_lba:		ds.l	1
next_ebr_lba:		ds.l	1
pun_device_mask:	ds.l	1		; 32-bit mask: 0..7 ACSI, 8..14 SCSI, 16..17 IDE
	IFNE	ENABLE_IDE
ide_capacity_l:		ds.l	2		; Cached LBA28 total sectors [Master, Slave]
	ENDC
sd_good_partition:	ds.b	MAX_MOUNTED_PARTS
sd_mediach_flag:	ds.b	MAX_MOUNTED_PARTS
part_pun_id:		ds.b	MAX_MOUNTED_PARTS
part_is_fat32:		ds.b	MAX_MOUNTED_PARTS
part_mbr_type:		ds.b	MAX_MOUNTED_PARTS
cur_part_type:		ds.b	mbr_n_partitions
tmp_part_type:		ds.b	1
	even
xhdi_cookie_jar:	ds.l	16		; Fallback 8-entry jar for TOS 1.00/1.02
	IFNE	ENABLE_IDE
ide_byteswap:		ds.b	2		; 1 = byte-swap 16-bit PIO words [Master, Slave]
	ENDC
	even
data:			ds.b	512
	even
dma_bounce_buf:		ds.b	512
	IFNE	ENABLE_ACSI+ENABLE_SCSI
sense_buf:		ds.b	32
acsi_cmd_buf:		ds.b	12
	ENDC
pun_info:		ds.b	PUN_INFO_SIZE
	even
pun_owned_mask:		ds.w	1
mch_type:		ds.w	1		; _MCH upper word: 0=ST, 1=STe, 2=TT, 3=Falcon
tos_bpb:		ds.w	bpb_size*MAX_MOUNTED_PARTS
cur_pun:		ds.b	1		; Current PUN: $00..$07 ACSI, $08..$0E SCSI, $10..$11 IDE
boot_pref:		ds.b	1		; Bit 7 = valid flag, bits 4..0 = boot PUN
sd_type:		ds.b	1
boot_verbose:		ds.b	1
sd_err:			ds.b	1
sd_last_r1:		ds.b	1
is_emutos:		ds.b	1
ide_present:		ds.b	1
ide_has_altstat:	ds.b	1
probe_saw_dev:		ds.b	1
mount_saw_ready:	ds.b	1
mount_first_tgt:	ds.b	1
mount_boot_id:		ds.b	1
floppy_sel_active:	ds.b	1
	even
floppy_desel_deadline:	ds.l	1
max_log_scale:		ds.w	1
part_info:		ds.b	(PART_INFO_SIZE*MAX_MOUNTED_PARTS)
foldr_pool:		ds.b	FOLDR_POOL_BYTES
bcb_pool:		ds.b	(BCB_STRUCT_SIZE*4)
bcb_data:		ds.b	MAX_BCB_POOL_BYTES
	even
