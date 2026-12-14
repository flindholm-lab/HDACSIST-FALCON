;
; SD card driver for Atari STe extended Joystick Port A
;
; by Orion_ April / May / August / September 2020
; Bugfixed & hardened version (ABI, SDHC multi-block, ROM-safe commands, bounds-safe CRC)
;
; Extended Joystick Port: Computer Side
;    _______________________________
;    \   5   4    3    2    1      /
;     \     10   9    8    7   6  /
;      \ 15  14   13  12   11    /
;       \_______________________/
;
; 4 - MOSI
; 3 - SCK
; 2 - CS
; 6 - MISO
; 7 - VCC
; 9 - GND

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

JOY_ADRS_OUTPUT		equ	$FF9202
JOY_SPI_CS_HIGH		equ	%1111111111111100
JOY_SPI_CS_LOW		equ	%1111111111111000
JOY_SPI_SCK_HIGH	equ	%0000000000000010
JOY_SPI_SCK_LOW		equ	%0000000000000000
JOY_SPI_DATA_1		equ	%0000000000000001
JOY_SPI_DATA_0		equ	%0000000000000000

JOY_ADRS_INPUT_b	equ	$FF9201
JOY_SPI_MISO_BIT	equ	0

mbr_partition_offset		equ	446
mbr_partition_next		equ	16
mbr_n_partitions		equ	4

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
bpb_size			equ	9
bpb_size_b			equ	(bpb_size*2)

MAX_FAT16_CLUSTERS		equ	65524
MAX_FAT12_CLUSTERS		equ	4084

DATA_RES_MASK			equ	$1F
DATA_RES_ACCEPTED		equ	$05

INSTALL_MARKER			equ	$CEDBCEDB

; Logical sector scaling / BIOS BCB extension (Atari TOS 1.x/2.x >32MB support)
MAX_BCB_SIZE_1MB		equ	16384	; 4 * 16KB = 64KB (supports up to 510MB signed)
MAX_BCB_SIZE_512K		equ	8192	; 4 * 8KB  = 32KB (for 512KB machines)
MAX_BCB_POOL_BYTES		equ	(MAX_BCB_SIZE_1MB*4)
BCB_STRUCT_SIZE			equ	20	; Atari TOS BCB struct size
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
ERR_CMD0			equ	1	; no response to CMD0 (card absent / no power / bad contact)
ERR_CMD8			equ	2	; invalid CMD8 (SEND_IF_COND) response
ERR_ACMD41			equ	3	; ACMD41 never left idle (card not ready)
ERR_CMD58			equ	4	; READ_OCR failed
ERR_MBR_READ			equ	5	; could not read sector 0
ERR_NO_FAT			equ	6	; no MBR and sector 0 is not a FAT16 boot sector
ERR_NO_PART			equ	7	; MBR found but no valid FAT12/16 partition

	section	text

	move.l	4(a7),a0
	move.l	24(a0),a1
	adda.l	28(a0),a1
	suba.l	a0,a1
	move.l	a1,GlobalProgramSize

	move.l	a1,-(a7)
	move.l	a0,-(a7)
	clr.w	-(a7)
	move.w	#$4A,-(a7)		; Mshrink
	trap	#1
	lea	12(a7),a7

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

	; Initialize all drive slots to -1 (unassigned)
	lea	sd_drive,a0
	move.w	#-1,(a0)+
	move.w	#-1,(a0)+
	move.w	#-1,(a0)+
	move.w	#-1,(a0)+

	bsr	spi_cs_high		; idle state: CS high, MOSI high, SCK low

	; Hook BIOS vectors immediately so ACC/PRG can locate driver
	bsr	HookupXbiosVectors

	; Mount card at boot
	move.b	#1,boot_verbose
	bsr	SD_Mount
	clr.b	boot_verbose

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

;========================================>
; Public API Table & Routines
; Located via pointer at -14(hdv_bpb)
; All API calls must be made in supervisor mode.
;

SD_API_Table:
	dc.l	INSTALL_MARKER		; +0: Magic
	dc.w	$0108			; +4: Version 1.8
	dc.l	SD_Mount		; +6: Mount / Remount card -> d0.l = partition count
	dc.l	SD_Unmount		; +10: Unmount all SD drives -> d0.l = 0
	dc.l	SD_ReadData		; +14: d0=sector, d1=count, a0=buf -> d0.l
	dc.l	SD_WriteData		; +18: d0=sector, d1=count, a0=buf -> d0.l
	dc.l	SD_ReadCapacity		; +22: -> d0.l = total sectors (0 on error)
	dc.l	sd_drive		; +26: Pointer to 4 words of drive numbers
	dc.l	sd_first_sector		; +30: Pointer to 4 longs of partition start sectors
	dc.l	sd_good_partition	; +34: Pointer to 4 bytes of active flags
	dc.l	sd_type			; +38: Pointer to card type byte (0=none,1=SD1,2=SD2,3=SDHC)
	dc.l	sd_err			; +42: Pointer to last error byte (ERR_* above), v1.5+
	dc.l	sd_last_r1		; +46: Pointer to last CMD0 response byte, v1.6+

;----------------------------------------
; SD_Unmount: Unmounts active SD partitions from _drvbits
;----------------------------------------
SD_Unmount:
	movem.l	d1-d2/a0-a2,-(a7)
	lea	sd_drive,a0
	lea	sd_good_partition,a1
	lea	sd_mediach_flag,a2
	move.l	$4C2.w,d0		; _drvbits
	moveq	#mbr_n_partitions-1,d2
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
	clr.b	sd_type
	bsr	spi_cs_high		; park CS/MOSI high, SCK low
	bsr	spi_recv_byte		; 8 trailing clocks to release MISO
	movem.l	(a7)+,d1-d2/a0-a2
	moveq	#0,d0
	rts

;----------------------------------------
; SD_Mount: Scans card, parses MBR/BPBs, assigns _drvbits
; Returns d0.l = number of mounted partitions (0 if failed, see sd_err)
;----------------------------------------
SD_Mount:
	movem.l	d1-d7/a0-a6,-(a7)

	bsr	SD_Unmount		; Reset previous state
	clr.b	sd_err

	bsr	SD_Init			; sets sd_err on failure
	tst.b	d0
	bne	.mount_fail

	tst.b	boot_verbose
	beq.s	.no_msg1
	lea	MsgOK,a0
	bsr	PrintMsg
	lea	MsgMBR,a0
	bsr	PrintMsg
.no_msg1:

	clr.l	sd_good_partition

	moveq	#0,d0
	move.l	d0,sd_first_sector
	moveq	#1,d1
	lea	data,a0
	bsr	SD_ReadData
	tst.l	d0
	beq.s	.mbr_read_ok
	move.b	#ERR_MBR_READ,sd_err
	bra	.mount_fail
.mbr_read_ok:

	lea	data,a1
	lea	mbr_magic_word_w(a1),a0
	bsr	LE_2_BE_W
	cmpi.w	#$AA55,d0
	bne	.MBRfail

	lea	mbr_partition_offset(a1),a1
	lea	sd_first_sector,a2
	moveq	#0,d2
	moveq	#mbr_n_partitions-1,d1
.checkPartition:
	clr.l	(a2)

	lea	mbr_totalSectors_l(a1),a0
	bsr	LE_2_BE_L
	cmpi.l	#100,d0
	blt.s	.partfail

	move.b	mbr_boot_type_b(a1),d0
	andi.b	#$7F,d0
	bne.s	.partfail

	lea	mbr_firstSector_l(a1),a0
	bsr	LE_2_BE_L
	move.l	d0,(a2)
	add.l	d0,d2

.partfail:
	addq.l	#4,a2
	lea	mbr_partition_next(a1),a1
	dbra	d1,.checkPartition

	tst.l	d2
	beq	.MBRfail

	tst.b	boot_verbose
	beq.s	.no_msg2
	lea	MsgOK,a0
	bsr	PrintMsg
.no_msg2:

	lea	sd_first_sector,a3
	lea	tos_bpb,a4
	lea	sd_good_partition,a5
	moveq	#0,d6
	moveq	#mbr_n_partitions-1,d7
.readBPBs:
	move.l	(a3)+,d0
	beq.s	.nextPart
	moveq	#1,d1
	lea	data,a0
	bsr	SD_ReadData
	tst.l	d0
	bne.s	.nextPart
	bsr	CheckBPB
	add.b	d0,d6
	move.b	d0,(a5)
.nextPart:
	addq.l	#1,a5
	lea	bpb_size_b(a4),a4
	dbra	d7,.readBPBs

	tst.b	d6
	bne	.AssignDrives
	move.b	#ERR_NO_PART,sd_err
	bra	.mount_fail

.MBRfail:
	tst.b	boot_verbose
	beq.s	.no_msg3
	lea	MsgErr,a0
	bsr	PrintMsg
.no_msg3:
	lea	tos_bpb,a4
	bsr	CheckBPB
	tst.b	d0
	bne.s	.superfloppy
	move.b	#ERR_NO_FAT,sd_err
	bra	.mount_fail
.superfloppy:
	move.b	#1,sd_good_partition
	moveq	#1,d6

.AssignDrives:
	lea	sd_drive,a0
	lea	sd_good_partition,a1
	lea	sd_mediach_flag,a2

	move.l	$4C2.w,d0		; _drvbits
	moveq	#2,d1			; Assign starting from C: (2)
	moveq	#mbr_n_partitions-1,d2
.next_part:
	tst.b	(a1)+
	bne.s	.next_drive
	move.w	#-1,(a0)+
	clr.b	(a2)+
	bra.s	.nxt
.next_drive:
	btst.l	d1,d0
	beq.s	.drive_available
	addq.b	#1,d1
	bra.s	.next_drive
.drive_available:
	move.w	d1,(a0)+
	bset.l	d1,d0
	move.b	#2,(a2)+		; Set MEDIAMAYBECHANGED (2)
	addq.b	#1,d1
.nxt:
	dbra	d2,.next_part

	move.l	d0,$4C2.w

	tst.b	boot_verbose
	beq.s	.done_mount
	lea	MsgHook,a0
	bsr	PrintMsg
.done_mount:
	moveq	#0,d0
	move.b	d6,d0
	movem.l	(a7)+,d1-d7/a0-a6
	rts

.mount_fail:
	tst.b	boot_verbose
	beq.s	.silent_fail
	lea	MsgErr,a0
	bsr	PrintMsg
.silent_fail:
	clr.b	sd_type
	bsr	spi_cs_high
	bsr	spi_recv_byte
	moveq	#0,d0
	movem.l	(a7)+,d1-d7/a0-a6
	rts

;----------------------------------------
; SD_ReadCapacity: Reads CSD (CMD9) -> d0.l = total sectors
;----------------------------------------
SD_ReadCapacity:
	movem.l	d1-d5/a0-a3,-(a7)
	tst.b	sd_type
	bne.s	.inited
	bsr	SD_Init
	tst.b	d0
	bne	.cap_fail
.inited:
	bsr	spi_wake
	lea	CMD_SEND_CSD,a0
	moveq	#6,d0
	bsr	SD_cardCommand
	tst.b	d0
	bne	.cap_fail_cs

	move.w	#2000,d3
.wait_token:
	bsr	spi_recv_byte
	cmpi.b	#$FE,d0
	beq.s	.got_token
	dbra	d3,.wait_token
	bra	.cap_fail_cs

.got_token:
	lea	csd_buf,a3
	moveq	#15,d3
.read_csd:
	bsr	spi_recv_byte
	move.b	d0,(a3)+
	dbra	d3,.read_csd

	bsr	spi_recv_byte		; CRC byte 1
	bsr	spi_recv_byte		; CRC byte 2
	bsr	spi_cs_high
	bsr	spi_recv_byte		; 8 release clocks

	lea	csd_buf,a0
	move.b	(a0),d0
	andi.b	#$C0,d0
	cmpi.b	#$40,d0			; CSD v2.0 (SDHC)?
	bne.s	.csd_v1

	; CSD v2: sectors = (C_SIZE + 1) * 1024
	moveq	#0,d0
	move.b	7(a0),d0
	andi.b	#$3F,d0
	swap	d0
	moveq	#0,d1
	move.b	8(a0),d1
	lsl.w	#8,d1
	move.b	9(a0),d1
	or.l	d1,d0
	addq.l	#1,d0
	lsl.l	#8,d0
	lsl.l	#2,d0
	movem.l	(a7)+,d1-d5/a0-a3
	rts

.csd_v1:
	moveq	#0,d1
	move.b	6(a0),d1
	andi.w	#$03,d1
	lsl.w	#8,d1
	lsl.w	#2,d1
	moveq	#0,d2
	move.b	7(a0),d2
	lsl.w	#2,d2
	or.w	d2,d1
	moveq	#0,d2
	move.b	8(a0),d2
	lsr.b	#6,d2
	or.w	d2,d1
	addq.l	#1,d1			; C_SIZE + 1

	moveq	#0,d2
	move.b	9(a0),d2
	andi.b	#$03,d2
	add.b	d2,d2
	move.b	10(a0),d3
	lsr.b	#7,d3
	or.b	d3,d2
	addq.b	#2,d2			; C_SIZE_MULT + 2

	move.b	5(a0),d3
	andi.b	#$0F,d3			; READ_BL_LEN
	add.b	d3,d2
	subi.b	#9,d2
	move.l	d1,d0
	lsl.l	d2,d0
	movem.l	(a7)+,d1-d5/a0-a3
	rts

.cap_fail_cs:
	bsr	spi_cs_high
	bsr	spi_recv_byte		; 8 release clocks
.cap_fail:
	moveq	#0,d0
	movem.l	(a7)+,d1-d5/a0-a3
	rts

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

	; Compute partition index 0..3 from a4 -> part_info pointer a3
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
	cmpi.w	#64,d3			; clsizb <= 32768 (fits 16-bit BPB.clsizb)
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

	moveq	#0,d0
	lea	bpb_rootDirEntryCount_w(a1),a0
	bsr	LE_2_BE_W
	tst.w	d0
	beq	.BPBfail
	lsl.l	#5,d0
	addi.l	#511,d0
	moveq	#9,d1
	lsr.l	d1,d0
	move.w	d0,d5			; d5 = rdlen_phys

	lea	bpb_sectorsPerFat16_w(a1),a0
	bsr	LE_2_BE_W
	tst.w	d0
	beq	.BPBfail
	move.w	d0,d6			; d6 = fsiz_phys

	lea	bpb_reservedSectorCount_w(a1),a0
	bsr	LE_2_BE_W
	tst.w	d0
	beq	.BPBfail
	move.w	d0,d7			; d7 = resvd_phys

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
	move.w	a5,d2
	mulu.w	d6,d2
	add.w	d7,d2
	add.w	d5,d2
	ext.l	d2
	movea.l	d2,a6			; a6 = data_off_phys

	move.l	d4,d0
	sub.l	d2,d0
	bls	.BPBfail

	move.l	d3,-(a7)		; DivU32ByPowerOfTwo clobbers d2/d3
	move.w	d3,d1
	bsr	DivU32ByPowerOfTwo
	move.l	(a7)+,d3

	cmpi.l	#MAX_FAT16_CLUSTERS,d0
	ble.s	.checkFAT16

	lea	MsgF32,a0
	bra	.fail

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

	tst.b	boot_verbose
	beq.s	.no_fmsg
	bsr	PrintMsg
.no_fmsg:
	movem.l	(a7)+,d1-d7/a0-a6
	moveq	#1,d0
	rts

.BPBfail:
	lea	MsgErr,a0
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
; SD SPI bit bang routines
;

spi_initialise:
spi_cs_high:
	move.w	#JOY_SPI_CS_HIGH,d0
	move.w	d0,spi_status
	or.w	#JOY_SPI_SCK_LOW|JOY_SPI_DATA_1,d0
	move.w	d0,JOY_ADRS_OUTPUT
	rts

spi_lines_low:
	; Keep bus in standard SPI idle (CS=HIGH, MOSI=HIGH, SCK=LOW)
	; Actively driving CS low when removing/inserting card prevents SD SPI mode entry.
	bra.s	spi_cs_high

spi_cs_low:
	move.w	#JOY_SPI_CS_LOW,d0
	move.w	d0,spi_status
	or.w	#JOY_SPI_SCK_LOW|JOY_SPI_DATA_1,d0
	move.w	d0,JOY_ADRS_OUTPUT
	rts

; Leave the idle state for a transaction: CS high with MOSI high, 8 clocks to
; reset the card's command framing, then CS low. Clobbers d0-d2/a0-a2.
spi_wake:
	bsr	spi_cs_high
	bsr	spi_recv_byte
	bra	spi_cs_low

spi_send_buffer:
	subq.w	#1,d0
	bpl.s	.ok
	rts
.ok:
	move.w	d3,-(a7)
	move.w	d4,-(a7)
	lea	JOY_ADRS_OUTPUT,a1
	move.w	spi_status,d1
	lsr.w	#1,d1
	move.w	#JOY_SPI_SCK_HIGH,d2
.nextbyte:
	move.b	(a0)+,d4
	roxl.b	#1,d4
	REPT	8
	move.w	d1,d3
	roxl.w	#1,d3
	move.w	d3,(a1)
	or.w	d2,d3
	roxl.b	#1,d4
	move.w	d3,(a1)
	ENDR
	dbra	d0,.nextbyte

	add.w	d1,d1
	ori.w	#JOY_SPI_DATA_1,d1
	move.w	d1,(a1)

	move.w	(a7)+,d4
	move.w	(a7)+,d3
	rts

spi_recv_byte:
	moveq	#0,d0
	lea	JOY_ADRS_OUTPUT,a0
	lea	JOY_ADRS_INPUT_b,a1
	lea	ReverseByteTable,a2
	move.w	spi_status,d1
	move.w	d1,d2
	or.w	#JOY_SPI_SCK_HIGH|JOY_SPI_DATA_1,d1
	or.w	#JOY_SPI_SCK_LOW|JOY_SPI_DATA_1,d2
	REPT	8
	move.w	d1,(a0)
	move.b	(a1),d0
	move.w	d2,(a0)
	ror.w	#1,d0
	ENDR
	lsr.w	#8,d0
	move.b	(a2,d0.w),d0
	rts

spi_fast_recv_block:
	lea	JOY_ADRS_OUTPUT,a1
	lea	JOY_ADRS_INPUT_b,a2
	lea	ReverseByteTable,a3
	move.w	spi_status,d1
	move.w	d1,d2
	or.w	#JOY_SPI_SCK_HIGH|JOY_SPI_DATA_1,d1
	or.w	#JOY_SPI_SCK_LOW|JOY_SPI_DATA_1,d2
.nextblock:
	move.w	#4095,d4		; data token timeout (~150 ms)
.retry:
	REPT	8
	move.w	d1,(a1)
	move.b	(a2),d3
	move.w	d2,(a1)
	ror.w	#1,d3
	ENDR
	lsr.w	#8,d3
	cmpi.b	#$FF,d3
	bne.s	.notbusy
	dbra	d4,.retry
.notbusy:
	cmpi.b	#$7F,d3			; $FE reversed
	bne	.out
	move.w	#512-1,d4
.nextbyte:
	REPT	8
	move.w	d1,(a1)
	move.b	(a2),d3
	move.w	d2,(a1)
	ror.w	#1,d3
	ENDR
	lsr.w	#8,d3
	move.b	(a3,d3.w),(a0)+
	dbra	d4,.nextbyte
	REPT	8*2
	move.w	d1,(a1)
	move.w	d2,(a1)
	ENDR
	moveq	#0,d0
	rts
.out:
	moveq	#-1,d0
	rts

SD_BuildCmd:
	lea	cmd_buffer,a1
	move.b	(a0),(a1)+
	rol.l	#8,d2
	move.b	d2,(a1)+
	rol.l	#8,d2
	move.b	d2,(a1)+
	rol.l	#8,d2
	move.b	d2,(a1)+
	rol.l	#8,d2
	move.b	d2,(a1)+
	move.b	5(a0),(a1)
	lea	cmd_buffer,a0
	moveq	#6,d0
	rts

;----------------------------------------
; SD_waitNotBusy & SD_cardCommand
;----------------------------------------
; SD_waitNotBusy: clock until MISO reads $FF or 500 ms pass.
; Returns Z=1 card ready, Z=0 timeout. Preserves all registers.
SD_waitNotBusy:
	movem.l	d0-d3/a0-a2,-(a7)
	move.l	$4BA.w,d3
	addi.l	#100,d3			; 500 ms deadline (spec: up to 250 ms write busy)
.retry:
	bsr	spi_recv_byte
	cmpi.b	#$FF,d0
	beq.s	.ok
	cmp.l	$4BA.w,d3
	bhi.s	.retry
	movem.l	(a7)+,d0-d3/a0-a2
	move.w	#0,CCR			; Z=0: still busy
	rts
.ok:
	movem.l	(a7)+,d0-d3/a0-a2
	move.w	#4,CCR			; Z=1: ready
	rts

; SD_cardCommand_NoWait: transmits 6-byte command and polls response without waiting for busy first.
; Crucial for CMD0 where card is not yet in SPI mode.
SD_cardCommand_NoWait:
	bsr	spi_send_buffer
	move.w	#500,d3			; generous response poll (up to 500 bytes)
.retry:
	bsr	spi_recv_byte
	btst	#7,d0
	beq.s	.ok
	subq.w	#1,d3
	bne.s	.retry
.ok:
	rts

; SD_cardCommand: a0=6-byte command, d0=6. Returns d0.b = R1 ($FF if the card
; never answered or was still busy, so a busy line is never taken for R1=$00).
SD_cardCommand:
	bsr	SD_waitNotBusy
	bne.s	.busy
	bra.s	SD_cardCommand_NoWait
.busy:
	moveq	#-1,d0
	rts

; Helper for SD_Init: pulses CS high + 8 clocks before asserting CS low
SD_InitCmd:
	movem.l	d0/a0,-(a7)
	bsr	spi_cs_high
	bsr	spi_recv_byte		; 8 clocks with CS high to reset card command framing
	bsr	spi_cs_low
	movem.l	(a7)+,d0/a0
	bra.s	SD_cardCommand

SD_ReadData:
	tst.b	sd_type
	beq.s	.read_unmounted
	tst.w	d1
	bgt.s	.do_read
	moveq	#0,d0
	rts
.read_unmounted:
	moveq	#-1,d0
	rts
.do_read:
	movem.l	d3-d6/a2-a4,-(a7)
	move.l	a0,a4
	move.w	d1,d5
	move.l	d0,d6
.nextblockk:
	bsr	spi_wake
	move.l	d6,d2
	cmpi.b	#3,sd_type
	beq.s	.is_sdhc
	lsl.l	#8,d2
	add.l	d2,d2
.is_sdhc:
	lea	CMD_READ_SINGLE_BLOCK,a0
	bsr	SD_BuildCmd
	bsr	SD_cardCommand
	tst.b	d0
	bne.s	.fail
	move.l	a4,a0
	bsr	spi_fast_recv_block
	tst.b	d0
	bne.s	.fail
	lea	512(a4),a4
	addq.l	#1,d6
	subq.w	#1,d5
	bne.s	.nextblockk
	bsr	spi_cs_high
	bsr	spi_recv_byte		; 8 trailing clocks to release MISO
	moveq	#0,d0
	movem.l	(a7)+,d3-d6/a2-a4
	rts
.fail:
	bsr	spi_cs_high
	bsr	spi_recv_byte
	moveq	#-1,d0
	movem.l	(a7)+,d3-d6/a2-a4
	rts

SD_WriteData:
	tst.b	sd_type
	beq.s	.write_unmounted
	tst.w	d1
	bgt.s	.do_write
	moveq	#0,d0
	rts
.write_unmounted:
	moveq	#-1,d0
	rts
.do_write:
	movem.l	d3-d6/a2-a4,-(a7)
	move.l	a0,a4
	move.w	d1,d5
	move.l	d0,d6
.nextblockk:
	bsr	spi_wake
	move.l	d6,d2
	cmpi.b	#3,sd_type
	beq.s	.is_sdhc
	lsl.l	#8,d2
	add.l	d2,d2
.is_sdhc:
	lea	CMD_WRITE_BLOCK,a0
	bsr	SD_BuildCmd
	bsr	SD_cardCommand
	tst.b	d0
	bne	.fail
	bsr	spi_recv_byte		; N_WR: >= 1 byte between R1 and the data token
	lea	WRITE_DATA_START,a0
	moveq	#1,d0
	bsr	spi_send_buffer		; $FE start token
	move.l	a4,a0
	move.w	#512,d0
	bsr	spi_send_buffer		; data
	lea	CMD_INIT,a0
	moveq	#2,d0
	bsr	spi_send_buffer		; dummy CRC
	bsr	spi_recv_byte		; data response
	andi.b	#DATA_RES_MASK,d0
	cmpi.b	#DATA_RES_ACCEPTED,d0
	bne	.fail
	bsr	SD_waitNotBusy		; block until the card has programmed the sector
	bne	.fail
	lea	512(a4),a4
	addq.l	#1,d6
	subq.w	#1,d5
	bne.s	.nextblockk
	bsr	spi_cs_high
	bsr	spi_recv_byte		; 8 trailing clocks to release MISO
	moveq	#0,d0
	movem.l	(a7)+,d3-d6/a2-a4
	rts
.fail:
	bsr	spi_cs_high
	bsr	spi_recv_byte
	moveq	#-1,d0
	movem.l	(a7)+,d3-d6/a2-a4
	rts

;----------------------------------------
; SD_Init: up to 5 attempts, settle before each
; Returns d0.b = 0 OK, 1 error (sd_err says why). Clobbers d0-d3/a0-a2.
; Supervisor mode required (_hz_200).
;----------------------------------------
; SD_Init: Initialize SD card into SPI mode
; Handles cold boot, warm boot, and hot-inserted cards.
; Returns d0.b = 0 OK, 1 error (sd_err set). Clobbers d0-d3/a0-a2.
; Supervisor mode required (_hz_200).
;----------------------------------------
SD_Init:
	movem.l	d3-d5/a2,-(a7)

	; 1. Power stabilization & pin settle
	; Hold CS high, MOSI high, SCK low (standard SPI idle state per SD spec)
	bsr	spi_cs_high
	moveq	#50,d0			; 250 ms power-up settle (spec: max 250 ms for internal POR)
	bsr	Delay

	; 2. Send 160 init clocks with CS high so the card finishes internal POR
	lea	CMD_INIT,a0
	moveq	#10,d0			; 80 clocks
	bsr	spi_send_buffer
	lea	CMD_INIT,a0
	moveq	#10,d0			; 80 clocks (160 total)
	bsr	spi_send_buffer
	moveq	#2,d0			; 10 ms settle
	bsr	Delay

	; 3. CMD0 Phase: Put card into SPI mode
	; Outer loop: up to 10 passes
	moveq	#9,d3
.cmd0_outer:
	bsr	spi_cs_high
	moveq	#2,d0
	lea	CMD_INIT,a0
	bsr	spi_send_buffer		; 16 clocks with CS high to flush byte framing

	bsr	spi_cs_low		; Assert CS LOW
	moveq	#2,d0
	lea	CMD_INIT,a0
	bsr	spi_send_buffer		; 16 clocks with CS LOW before CMD0

	; Inner loop: send CMD0 with CS continuously LOW
	moveq	#31,d4			; 32 attempts with CS held LOW
.cmd0_inner:
	moveq	#6,d0
	lea	CMD_GO_IDLE_STATE,a0
	bsr	SD_cardCommand_NoWait	; send CMD0 & poll response
	move.b	d0,sd_last_r1
	cmpi.b	#1,d0			; R1_IDLE_STATE?
	beq.s	.cmd0_ok

	; If not ready, send 8 dummy clocks with CS LOW and retry
	bsr	spi_recv_byte
	dbra	d4,.cmd0_inner

	; 32 inner attempts failed; de-assert CS, wait 10 ms, retry outer
	bsr	spi_cs_high
	bsr	spi_recv_byte
	moveq	#2,d0			; 10 ms
	bsr	Delay
	dbra	d3,.cmd0_outer

	; All CMD0 attempts failed
	move.b	#ERR_CMD0,sd_err
	bra	.error

.cmd0_ok:
	bsr	spi_cs_high
	bsr	spi_recv_byte		; 8 trailing clocks after CMD0

	; 4. CMD8 Phase: Check voltage and card version
	move.b	#1,sd_type		; assume SD1 until CMD8 says otherwise
	moveq	#0,d5			; ACMD41 arg for SD1 ($00000000)
	moveq	#6,d0
	lea	CMD_SEND_IF_COND,a0
	bsr	SD_InitCmd
	tst.b	d0
	bpl.s	.r1_ok
	move.b	#ERR_CMD8,sd_err	; bit 7 set: no valid R1
	bra	.error
.r1_ok:
	btst	#2,d0			; R1_ILLEGAL_COMMAND -> SD1
	bne.s	.sd_type

	move.b	#2,sd_type		; SD2
	move.l	#$40000000,d5		; ACMD41 arg with HCS
	bsr	spi_recv_byte		; R7: 4 bytes
	bsr	spi_recv_byte
	bsr	spi_recv_byte
	bsr	spi_recv_byte
	cmpi.b	#$AA,d0			; check pattern
	beq.s	.sd_type
	move.b	#ERR_CMD8,sd_err
	bra	.error

.sd_type:
	bsr	spi_cs_high
	bsr	spi_recv_byte		; 8 clocks with CS high

	; 5. ACMD41 Phase: Initialize card (wait until busy bit clears)
	move.l	$4BA.w,d4
	addi.l	#400,d4			; ACMD41 deadline: 2.0 s (400 ticks at 200 Hz)
.Aretry:
	moveq	#6,d0
	lea	CMD_APP_CMD,a0
	bsr	SD_InitCmd
	move.l	d5,d2
	lea	ACMD_SD_SEND_OP_COND,a0
	bsr	SD_BuildCmd
	bsr	SD_InitCmd
	tst.b	d0			; R1_READY_STATE ($00)
	beq.s	.Aok
	moveq	#2,d0			; 10 ms delay between ACMD41 polls
	bsr	Delay
	cmp.l	$4BA.w,d4
	bhi.s	.Aretry
	move.b	#ERR_ACMD41,sd_err
	bra.s	.error
.Aok:
	bsr	spi_cs_high
	bsr	spi_recv_byte		; 8 clocks with CS high

	; 6. CMD58 Phase: Read OCR for SDHC detection
	cmpi.b	#2,sd_type
	bne.s	.noOCR
	moveq	#6,d0
	lea	CMD_READ_OCR,a0
	bsr	SD_InitCmd
	tst.b	d0
	beq.s	.ocr_ok
	move.b	#ERR_CMD58,sd_err
	bra.s	.error
.ocr_ok:
	bsr	spi_recv_byte		; OCR byte 1: busy|CCS
	andi.b	#$C0,d0
	cmpi.b	#$C0,d0			; Both Busy and CCS bits set?
	bne.s	.noSDHC
	move.b	#3,sd_type		; SDHC (block-addressed)
.noSDHC:
	bsr	spi_recv_byte
	bsr	spi_recv_byte
	bsr	spi_recv_byte
.noOCR:
	bsr	spi_cs_high
	bsr	spi_recv_byte		; 8 trailing clocks to release bus
	moveq	#0,d0			; OK
	movem.l	(a7)+,d3-d5/a2
	rts

.error:
	bsr	spi_cs_high
	bsr	spi_recv_byte		; 8 trailing clocks to release bus
	clr.b	sd_type			; clear card type on error
	moveq	#1,d0			; Error
	movem.l	(a7)+,d3-d5/a2
	rts

;========================================>
; BIOS Vectors
;

HookupXbiosVectors:
	move.l	$472.w,old_hdv_bpb+2
	move.l	#hdv_bpb,$472.w

	move.l	$476.w,old_hdv_rw+2
	move.l	#hdv_rw,$476.w

	move.l	$47E.w,old_hdv_mediach+2
	move.l	#hdv_mediach,$47E.w
	rts

	dc.l	SD_API_Table		; -14(hdv_bpb): Pointer to API table
	dc.l	INSTALL_MARKER		; -10(hdv_bpb): Magic marker
old_hdv_bpb:
	jmp	$CEDBCEDB
hdv_bpb:
	cmp.w	#0,4(a7)
	beq.s	old_hdv_bpb
	cmp.w	#1,4(a7)
	beq.s	old_hdv_bpb
	lea	sd_drive,a0
	lea	tos_bpb,a1
	lea	sd_mediach_flag,a2
	moveq	#mbr_n_partitions-1,d1
.next:
	move.w	(a0)+,d0
	cmp.w	4(a7),d0
	beq.s	.ok
	lea	bpb_size_b(a1),a1
	addq.l	#1,a2
	dbra	d1,.next
	bra.s	old_hdv_bpb
.ok:
	clr.b	(a2)			; Acknowledge media change on Getbpb
	move.l	a1,d0
	rts

old_hdv_rw:
	jmp	$CEDBCEDB
hdv_rw:
	cmp.w	#0,14(a7)
	beq.s	old_hdv_rw
	cmp.w	#1,14(a7)
	beq.s	old_hdv_rw
	lea	sd_drive,a0
	lea	sd_first_sector,a1
	lea	part_info,a2
	lea	sd_mediach_flag,a3
	moveq	#mbr_n_partitions-1,d1
.next:
	move.w	(a0)+,d0
	cmp.w	14(a7),d0
	beq.s	.DevOK
	addq.l	#4,a1
	adda.w	#PART_INFO_SIZE,a2
	addq.l	#1,a3
	dbra	d1,.next
	bra.s	old_hdv_rw
.DevOK:
	tst.l	6(a7)
	bne.s	.has_buf
	move.b	11(a7),(a3)		; Rwabs(rw, NULL, mode, ...) updates mediach state
	bra.w	.mediach_noop
.has_buf:
	btst.b	#1,5(a7)		; rwflag bit 1: ignore media change?
	bne.s	.chk_ok
	tst.b	(a3)
	beq.s	.chk_ok
	moveq	#-14,d0			; E_CHNG: force TOS re-login + cache invalidation
	rts
.chk_ok:
	move.l	6(a7),a0
	move.w	10(a7),d1
	ble.w	.mediach_noop
	moveq	#0,d0
	move.w	12(a7),d0
	cmpi.w	#-1,d0
	bne.s	.ok
	move.l	16(a7),d0
.ok:
	cmpi.w	#1,p_scale_w(a2)
	bne.s	.scaled_rw
	add.l	(a1),d0
	btst.b	#0,5(a7)
	bne.s	.write
	bsr	SD_ReadData
	tst.l	d0
	beq.s	.done
	moveq	#-11,d0			; EREADF
	rts
.write:
	bsr	SD_WriteData
	tst.l	d0
	beq.s	.done
	moveq	#-10,d0			; EWRITF
.done:
	rts

.scaled_rw:
	movem.l	d3-d7/a3-a5,-(a7)
	btst.b	#0,5+32(a7)		; rwflag bit 0 (32 bytes pushed)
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

	; Bulk DATA transfer: recno >= L_datrec (1:1 aligned to physical clusters)
	move.l	d7,d0
	sub.l	p_l_data_l(a2),d0
	move.w	p_shift_w(a2),d2
	lsl.l	d2,d0
	add.l	p_data_off_l(a2),d0
	add.l	a3,d0
	move.w	d5,d1
	lsl.w	d2,d1			; phys count = count * S
	movea.l	a4,a0
	tst.b	d4
	bne.s	.srw_bulk_wr
	bsr	SD_ReadData
	tst.l	d0
	bne	.srw_read_err
	bra	.srw_ok
.srw_bulk_wr:
	bsr	SD_WriteData
	tst.l	d0
	bne	.srw_write_err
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
	moveq	#0,d0
	movem.l	(a7)+,d3-d7/a3-a5
	rts
.srw_read_err:
	moveq	#-11,d0			; EREADF
	movem.l	(a7)+,d3-d7/a3-a5
	rts
.srw_write_err:
	moveq	#-10,d0			; EWRITF
	movem.l	(a7)+,d3-d7/a3-a5
	rts
.mediach_noop:
	moveq	#0,d0
	rts

old_hdv_mediach:
	jmp	$CEDBCEDB
hdv_mediach:
	cmp.w	#0,4(a7)
	beq.s	old_hdv_mediach
	cmp.w	#1,4(a7)
	beq.s	old_hdv_mediach
	lea	sd_drive,a0
	lea	sd_mediach_flag,a1
	moveq	#mbr_n_partitions-1,d1
.next:
	move.w	(a0)+,d0
	cmp.w	4(a7),d0
	beq.s	.ok
	addq.l	#1,a1
	dbra	d1,.next
	bra.s	old_hdv_mediach
.ok:
	moveq	#0,d0
	move.b	(a1),d0			; Returns 2 (MEDIACHANGE) until Getbpb clears it
	rts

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
	add.l	$4BA.w,d0
.w:	cmp.l	$4BA.w,d0
	bhi.s	.w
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

ReverseByteTable:
	dc.b	$00,$80,$40,$C0,$20,$A0,$60,$E0,$10,$90,$50,$D0,$30,$B0,$70,$F0
	dc.b	$08,$88,$48,$C8,$28,$A8,$68,$E8,$18,$98,$58,$D8,$38,$B8,$78,$F8
	dc.b	$04,$84,$44,$C4,$24,$A4,$64,$E4,$14,$94,$54,$D4,$34,$B4,$74,$F4
	dc.b	$0C,$8C,$4C,$CC,$2C,$AC,$6C,$EC,$1C,$9C,$5C,$DC,$3C,$BC,$7C,$FC
	dc.b	$02,$82,$42,$C2,$22,$A2,$62,$E2,$12,$92,$52,$D2,$32,$B2,$72,$F2
	dc.b	$0A,$8A,$4A,$CA,$2A,$AA,$6A,$EA,$1A,$9A,$5A,$DA,$3A,$BA,$7A,$FA
	dc.b	$06,$86,$46,$C6,$26,$A6,$66,$E6,$16,$96,$56,$D6,$36,$B6,$76,$F6
	dc.b	$0E,$8E,$4E,$CE,$2E,$AE,$6E,$EE,$1E,$9E,$5E,$DE,$3E,$BE,$7E,$FE
	dc.b	$01,$81,$41,$C1,$21,$A1,$61,$E1,$11,$91,$51,$D1,$31,$B1,$71,$F1
	dc.b	$09,$89,$49,$C9,$29,$A9,$69,$E9,$19,$99,$59,$D9,$39,$B9,$79,$F9
	dc.b	$05,$85,$45,$C5,$25,$A5,$65,$E5,$15,$95,$55,$D5,$35,$B5,$75,$F5
	dc.b	$0D,$8D,$4D,$CD,$2D,$AD,$6D,$ED,$1D,$9D,$5D,$DD,$3D,$BD,$7D,$FD
	dc.b	$03,$83,$43,$C3,$23,$A3,$63,$E3,$13,$93,$53,$D3,$33,$B3,$73,$F3
	dc.b	$0B,$8B,$4B,$CB,$2B,$AB,$6B,$EB,$1B,$9B,$5B,$DB,$3B,$BB,$7B,$FB
	dc.b	$07,$87,$47,$C7,$27,$A7,$67,$E7,$17,$97,$57,$D7,$37,$B7,$77,$F7
	dc.b	$0F,$8F,$4F,$CF,$2F,$AF,$6F,$EF,$1F,$9F,$5F,$DF,$3F,$BF,$7F,$FF

CMD_INIT:			dc.b	$FF,$FF,$FF,$FF,$FF,$FF,$FF,$FF,$FF,$FF
CMD_GO_IDLE_STATE:		dc.b	$40,$00,$00,$00,$00,$95
CMD_SEND_IF_COND:		dc.b	$48,$00,$00,$01,$AA,$87
CMD_SEND_CSD:			dc.b	$49,$00,$00,$00,$00,$FF
CMD_APP_CMD:			dc.b	$77,$00,$00,$00,$00,$FF
ACMD_SD_SEND_OP_COND:		dc.b	$69,$40,$00,$00,$00,$FF
CMD_READ_OCR:			dc.b	$7A,$00,$00,$00,$00,$FF
CMD_READ_SINGLE_BLOCK:		dc.b	$51,$00,$00,$00,$00,$FF
CMD_WRITE_BLOCK:		dc.b	$58,$00,$00,$00,$00,$FF
WRITE_DATA_START:		dc.b	$FE

MsgInit:
	dc.b	$0D,$0A,$1B,$70
	dc.b	"SD Card on Extended Joystick Port A"
	dc.b	$0D,$0A,$1B,$71
	dc.b	"Original Idea and Help by Zerosquare",$0D,$0A
	dc.b	"Driver v1.8 API by Orion_ [2020]",$0D,$0A
	dc.b	"SD Init: ",0

MsgAlreadyInstalled:	dc.b	"Driver already installed !",$0D,$0A,0
MsgOK:	dc.b	"OK",$0D,$0A,0
MsgErr:	dc.b	"Error",$0D,$0A,0
MsgF32:	dc.b	"Error: Not "
MsgF16:	dc.b	"FAT16",$0D,$0A,0
MsgF12:	dc.b	"FAT12",$0D,$0A,0
MsgHook:	dc.b	"Hooking Up Xbios Vectors",$0D,$0A,0
MsgMBR:	dc.b	"Reading MBR: ",0
MsgBPB:	dc.b	"Reading BPB: ",0

	section	bss
	even

GlobalProgramSize:	ds.l	1
sstack:			ds.l	1
spi_status:		ds.w	1
sd_drive:		ds.w	mbr_n_partitions
sd_first_sector:	ds.l	mbr_n_partitions
sd_good_partition:	ds.b	mbr_n_partitions
sd_mediach_flag:	ds.b	mbr_n_partitions
	even
data:			ds.b	512
tos_bpb:		ds.w	bpb_size*mbr_n_partitions
csd_buf:		ds.b	16
cmd_buffer:		ds.b	6
sd_type:		ds.b	1
boot_verbose:		ds.b	1
sd_err:			ds.b	1
sd_last_r1:		ds.b	1
is_emutos:		ds.b	1
	even
max_log_scale:		ds.w	1
part_info:		ds.b	(PART_INFO_SIZE*mbr_n_partitions)
bcb_pool:		ds.b	(BCB_STRUCT_SIZE*4)
bcb_data:		ds.b	MAX_BCB_POOL_BYTES
	even