;
; HDBENCH.PRG - Non-destructive RAM & I/O Speed Benchmark for HDACSIST
; 40-column layout (ST low resolution safe).
;
; Copyright (c) 2026 Ninjabuffy
; Licensed under GNU GPLv3+ (see COPYING).
;

	section	text

start:
	; Standard TOS TPA shrink (keep 4 KB stack)
	movea.l	4(a7),a0
	move.l	12(a0),d0		; TEXT
	add.l	20(a0),d0		; + DATA
	add.l	28(a0),d0		; + BSS
	addi.l	#$1100,d0		; + basepage + 4 KB stack
	lea	0(a0,d0.l),a7
	move.l	d0,-(a7)
	move.l	a0,-(a7)
	clr.w	-(a7)
	move.w	#$4A,-(a7)		; Mshrink
	trap	#1
	lea	12(a7),a7

	lea	MsgBanner(pc),a0
	bsr	PrintMsg

	; Measure Free ST-RAM via Malloc(-1)
	move.l	#-1,-(a7)
	move.w	#$48,-(a7)
	trap	#1
	addq.l	#6,a7
	move.l	d0,free_stram

	; Measure Free TT-RAM via Mxalloc(-1, 1) if supported (returns < 0 on TOS 1.x)
	clr.l	free_ttram
	move.w	#1,-(a7)
	move.l	#-1,-(a7)
	move.w	#$44,-(a7)		; Mxalloc
	trap	#1
	addq.l	#8,a7
	tst.l	d0
	ble.s	.no_ttram
	cmp.l	free_stram(pc),d0
	beq.s	.no_ttram		; Ignore if returned ST-RAM total
	move.l	d0,free_ttram
.no_ttram:

	; Pick target drive: current drive if C:..P: (2..15), otherwise C: (2)
	move.w	#$19,-(a7)		; Dgetdrv
	trap	#1
	addq.l	#2,a7
	cmpi.w	#2,d0
	blo.s	.def_c
	cmpi.w	#15,d0
	bls.s	.have_drv
.def_c:
	moveq	#2,d0
.have_drv:
	move.w	d0,target_drv
	addi.b	#'A',d0
	move.b	d0,PathTmp		; "X:\_HDBENCH.TMP"

	; Read PUN_INFO & Getbpb via Supexec
	pea	ReadSysInfo(pc)
	move.w	#38,-(a7)
	trap	#14
	addq.l	#6,a7

	; Print Drive, PUN, Bus type, RecSiz
	lea	MsgDrive(pc),a0
	bsr	PrintMsg
	move.w	target_drv(pc),d0
	addi.w	#'A',d0
	bsr	PrintChar
	lea	MsgColonPun(pc),a0
	bsr	PrintMsg
	move.b	target_pun(pc),d0
	bsr	PrintHex8

	lea	MsgBusUnk(pc),a0
	btst.b	#4,target_pun
	bne.s	.bus_ide
	btst.b	#3,target_pun
	bne.s	.bus_scsi
	cmpi.b	#7,target_pun
	bhi.s	.bus_pr
	lea	MsgBusAcsi(pc),a0
	bra.s	.bus_pr
.bus_ide:
	lea	MsgBusIde(pc),a0
	bra.s	.bus_pr
.bus_scsi:
	lea	MsgBusScsi(pc),a0
.bus_pr:
	bsr	PrintMsg
	lea	MsgRecSiz(pc),a0
	bsr	PrintMsg
	moveq	#0,d0
	move.w	bpb_recsiz(pc),d0
	bsr	PrintDec32
	lea	MsgCRLF(pc),a0
	bsr	PrintMsg

	; Print RAM lines
	lea	MsgFreeST(pc),a0
	bsr	PrintMsg
	move.l	free_stram(pc),d0
	bsr	PrintDec32
	lea	MsgBytes(pc),a0
	bsr	PrintMsg

	tst.l	free_ttram
	beq.s	.skip_tt_pr
	lea	MsgFreeTT(pc),a0
	bsr	PrintMsg
	move.l	free_ttram(pc),d0
	bsr	PrintDec32
	lea	MsgBytes(pc),a0
	bsr	PrintMsg
.skip_tt_pr:

	tst.w	bpb_recsiz
	beq	NoHardDrive

	; Allocate 64 KB ST-RAM buffer (Malloc works across TOS 1.x..4.x)
	move.l	#65536,-(a7)
	move.w	#$48,-(a7)
	trap	#1
	addq.l	#6,a7
	tst.l	d0
	ble	AllocFail
	move.l	d0,io_buf

	; Fill 64 KB buffer cleanly
	movea.l	d0,a0
	move.w	#16383,d1
	move.l	#$13579BDF,d2
.fill:
	move.l	d2,(a0)+
	addq.l	#1,d2
	dbra	d1,.fill

	lea	MsgRunning(pc),a0
	bsr	PrintMsg

	; 1. GEMDOS 512 KB Write (16 x 32 KB -> _HDBENCH.TMP)
	clr.w	-(a7)
	pea	PathTmp(pc)
	move.w	#$3C,-(a7)		; Fcreate
	trap	#1
	addq.l	#8,a7
	tst.l	d0
	bmi	GemdosFail
	move.w	d0,d4

	bsr	GetTicks
	move.l	d0,t0
	moveq	#15,d5
.gw_lp:
	move.l	io_buf(pc),-(a7)
	move.l	#32768,-(a7)
	move.w	d4,-(a7)
	move.w	#$40,-(a7)		; Fwrite
	trap	#1
	lea	12(a7),a7
	cmpi.l	#32768,d0
	bne	.gw_err
	dbra	d5,.gw_lp
	bsr	GetTicks
	sub.l	t0(pc),d0
	move.l	d0,ticks_gw

	move.w	d4,-(a7)
	move.w	#$3E,-(a7)		; Fclose
	trap	#1
	addq.l	#4,a7

	; 2. GEMDOS 512 KB Read (16 x 32 KB)
	clr.w	-(a7)
	pea	PathTmp(pc)
	move.w	#$3D,-(a7)		; Fopen
	trap	#1
	addq.l	#8,a7
	tst.l	d0
	bmi.s	.del_fail
	move.w	d0,d4

	bsr	GetTicks
	move.l	d0,t0
	moveq	#15,d5
.gr_lp:
	move.l	io_buf(pc),-(a7)
	move.l	#32768,-(a7)
	move.w	d4,-(a7)
	move.w	#$3F,-(a7)		; Fread
	trap	#1
	lea	12(a7),a7
	cmpi.l	#32768,d0
	bne.s	.gr_err
	dbra	d5,.gr_lp
	bsr	GetTicks
	sub.l	t0(pc),d0
	move.l	d0,ticks_gr

	move.w	d4,-(a7)
	move.w	#$3E,-(a7)
	trap	#1
	addq.l	#4,a7

	pea	PathTmp(pc)
	move.w	#$41,-(a7)		; Fdelete
	trap	#1
	addq.l	#6,a7
	bra.s	.gemdos_done

.gw_err:
.gr_err:
	move.w	d4,-(a7)
	move.w	#$3E,-(a7)
	trap	#1
	addq.l	#4,a7
.del_fail:
	pea	PathTmp(pc)
	move.w	#$41,-(a7)
	trap	#1
	addq.l	#6,a7
	bra	GemdosFail

.gemdos_done:
	lea	MsgResGW(pc),a0
	move.l	#102400,d0		; 512 KB * 200 Hz
	move.l	ticks_gw(pc),d1
	bsr	PrintResult

	lea	MsgResGR(pc),a0
	move.l	#102400,d0
	move.l	ticks_gr(pc),d1
	bsr	PrintResult

	; Physical Rwabs Read requires valid PUN
	cmpi.b	#$FF,target_pun
	beq	.done_all

	moveq	#2,d0
	add.b	target_pun(pc),d0
	andi.w	#$00FF,d0
	move.w	d0,phys_dev

	; 3. Non-destructive Physical Rwabs Read: 8 MB (128 x 64 KB @ LBA 0..4095)
	bsr	GetTicks
	move.l	d0,t0
	move.w	#127,d5
.pr128_lp:
	move.w	d5,d6
	andi.w	#31,d6
	mulu.w	#128,d6			; LBA 0..3968 (all disks >= 2 MB)
	move.w	phys_dev(pc),-(a7)
	move.w	d6,-(a7)
	move.w	#128,-(a7)
	move.l	io_buf(pc),-(a7)
	move.w	#8,-(a7)		; Physical read
	move.w	#4,-(a7)		; Rwabs
	trap	#13
	lea	14(a7),a7
	tst.l	d0
	bne	PhysFail
	dbra	d5,.pr128_lp
	bsr	GetTicks
	sub.l	t0(pc),d0
	lea	MsgResPR128(pc),a0
	move.l	d0,d1
	move.l	#1638400,d0		; 8192 KB * 200 Hz
	bsr	PrintResult

	; 4. Non-destructive Physical Rwabs Read: 512 KB (1024 x 1 sector)
	bsr	GetTicks
	move.l	d0,t0
	move.w	#1023,d5
.pr1_lp:
	move.w	phys_dev(pc),-(a7)
	move.w	d5,-(a7)
	move.w	#1,-(a7)
	move.l	io_buf(pc),-(a7)
	move.w	#8,-(a7)
	move.w	#4,-(a7)
	trap	#13
	lea	14(a7),a7
	tst.l	d0
	bne.s	PhysFail
	dbra	d5,.pr1_lp
	bsr	GetTicks
	sub.l	t0(pc),d0
	lea	MsgResPR1(pc),a0
	move.l	d0,d1
	move.l	#102400,d0		; 512 KB * 200 Hz
	bsr	PrintResult

.done_all:
	move.l	io_buf(pc),-(a7)
	move.w	#$49,-(a7)		; Mfree
	trap	#1
	addq.l	#6,a7
	bra.s	WaitAndExit

NoHardDrive:
	lea	MsgNoDrv(pc),a0
	bsr	PrintMsg
	bra.s	WaitAndExit
AllocFail:
	lea	MsgNoMem(pc),a0
	bsr	PrintMsg
	bra.s	WaitAndExit
GemdosFail:
	lea	MsgGdosErr(pc),a0
	bsr	PrintMsg
	bra.s	WaitAndExit
PhysFail:
	lea	MsgPhysErr(pc),a0
	bsr	PrintMsg

WaitAndExit:
	lea	MsgDoneKey(pc),a0
	bsr	PrintMsg
	move.w	#$07,-(a7)		; Crawcin
	trap	#1
	addq.l	#2,a7
	clr.w	-(a7)			; Pterm0
	trap	#1

;----------------------------------------
; Supexec callback: read target PUN ($516) and Getbpb recsiz
;----------------------------------------
ReadSysInfo:
	move.b	#$FF,target_pun
	clr.w	bpb_recsiz
	move.l	$516.w,d0		; _pun_ptr
	beq.s	.chk_bpb
	movea.l	d0,a0
	move.w	target_drv(pc),d1
	cmp.w	#16,d1
	bhs.s	.chk_bpb
	move.b	2(a0,d1.w),target_pun
.chk_bpb:
	move.l	$472.w,a0		; hdv_bpb
	move.w	target_drv(pc),-(a7)
	jsr	(a0)
	addq.l	#2,a7
	tst.l	d0
	beq.s	.done
	movea.l	d0,a0
	move.w	(a0),bpb_recsiz
.done:
	rts

GetTicks:
	pea	.rd(pc)
	move.w	#38,-(a7)
	trap	#14
	addq.l	#6,a7
	move.l	tick_val(pc),d0
	rts
.rd:
	move.l	$4BA.w,tick_val
	rts

;----------------------------------------
; PrintResult: a0 = label, d0.l = KB*200, d1.l = ticks
;----------------------------------------
PrintResult:
	movem.l	d2-d4/a0,-(a7)
	move.l	d0,d3
	move.l	d1,d4
	bsr	PrintMsg
	tst.l	d4
	bne.s	.has_t
	lea	MsgFast(pc),a0
	bsr	PrintMsg
	bra.s	.pr_t
.has_t:
	move.l	d3,d0
	move.l	d4,d1
	bsr.s	DivU32
	bsr	PrintDec32
	lea	MsgKBs(pc),a0
	bsr	PrintMsg
.pr_t:
	move.l	d4,d0
	bsr	PrintDec32
	lea	MsgTicksEnd(pc),a0
	bsr	PrintMsg
	movem.l	(a7)+,d2-d4/a0
	rts

; Unsigned 32-bit / 32-bit -> d0.l = d0.l / d1.l (clobbers d1-d2)
DivU32:
	movem.l	d2-d3,-(a7)
	moveq	#0,d2			; quotient
	moveq	#0,d3			; remainder
	move.w	#31,-(a7)
.loop:
	lsl.l	#1,d0
	roxl.l	#1,d3
	lsl.l	#1,d2
	cmp.l	d1,d3
	blo.s	.next
	sub.l	d1,d3
	addq.l	#1,d2
.next:
	subq.w	#1,(a7)
	bpl.s	.loop
	addq.l	#2,a7
	move.l	d2,d0
	movem.l	(a7)+,d2-d3
	rts

PrintMsg:
	movem.l	d0-d2/a0-a2,-(a7)
	move.l	a0,-(a7)
	move.w	#$09,-(a7)
	trap	#1
	addq.l	#6,a7
	movem.l	(a7)+,d0-d2/a0-a2
	rts

PrintChar:
	movem.l	d0-d2/a0-a2,-(a7)
	andi.w	#$00FF,d0
	move.w	d0,-(a7)
	move.w	#$02,-(a7)
	trap	#1
	addq.l	#4,a7
	movem.l	(a7)+,d0-d2/a0-a2
	rts

PrintHex8:
	movem.l	d0-d1,-(a7)
	move.w	d0,d1
	lsr.b	#4,d0
	bsr.s	.n
	move.w	d1,d0
	bsr.s	.n
	movem.l	(a7)+,d0-d1
	rts
.n:
	andi.w	#$0F,d0
	cmpi.w	#10,d0
	blo.s	.d
	addq.w	#7,d0
.d:
	addi.w	#'0',d0
	bra.s	PrintChar

PrintDec32:
	movem.l	d0-d4/a0,-(a7)
	lea	num_buf+12(pc),a0
	clr.b	-(a0)
	tst.l	d0
	bne.s	.lp
	move.b	#'0',-(a0)
	bra.s	.pr
.lp:
	tst.l	d0
	beq.s	.pr
	move.l	d0,d1
	clr.w	d1
	swap	d1
	divu.w	#10,d1
	move.w	d1,d2
	move.w	d0,d1
	divu.w	#10,d1
	move.w	d2,d0
	swap	d0
	move.w	d1,d0
	swap	d1
	addi.b	#'0',d1
	move.b	d1,-(a0)
	bra.s	.lp
.pr:
	bsr	PrintMsg
	movem.l	(a7)+,d0-d4/a0
	rts

	section	data
	even

MsgBanner:
	dc.b	$1B,"E",$1B,"p"
	dc.b	" HDACSIST RAM & I/O Speed Benchmark    "
	dc.b	$1B,"q",$0D,$0A,$0D,$0A,0

MsgDrive:	dc.b	"Drive: ",0
MsgColonPun:	dc.b	":  PUN: $",0
MsgBusAcsi:	dc.b	" (ACSI)",0
MsgBusScsi:	dc.b	" (SCSI)",0
MsgBusIde:	dc.b	" (IDE) ",0
MsgBusUnk:	dc.b	" (OTH) ",0
MsgRecSiz:	dc.b	"  Rec: ",0
MsgFreeST:	dc.b	"Free ST-RAM: ",0
MsgFreeTT:	dc.b	"Free TT-RAM: ",0
MsgBytes:	dc.b	" bytes",$0D,$0A,0
MsgRunning:	dc.b	$0D,$0A,"Running non-destructive tests...",$0D,$0A,0

MsgResGW:	dc.b	"GEMDOS 512K WR:   ",0
MsgResGR:	dc.b	"GEMDOS 512K RD:   ",0
MsgResPR128:	dc.b	"Phys 8MB (64K) RD:",0
MsgResPR1:	dc.b	"Phys 512K (1s) RD:",0
MsgFast:	dc.b	">max ",0
MsgKBs:		dc.b	" KB/s (",0
MsgTicksEnd:	dc.b	"t)",$0D,$0A,0

MsgNoDrv:	dc.b	$0D,$0A,"No hard drive C: mounted!",$0D,$0A,0
MsgNoMem:	dc.b	$0D,$0A,"Need 64 KB free ST-RAM!",$0D,$0A,0
MsgGdosErr:	dc.b	$0D,$0A,"GEMDOS 512 KB R/W failed!",$0D,$0A,0
MsgPhysErr:	dc.b	$0D,$0A,"Physical Rwabs Read failed!",$0D,$0A,0
MsgDoneKey:	dc.b	$0D,$0A,"Press any key to exit...",$0D,$0A,0
MsgCRLF:	dc.b	$0D,$0A,0
PathTmp:	dc.b	"C:\_HDBENCH.TMP",0

	section	bss
	even

free_stram:	ds.l	1
free_ttram:	ds.l	1
io_buf:		ds.l	1
t0:		ds.l	1
tick_val:	ds.l	1
ticks_gw:	ds.l	1
ticks_gr:	ds.l	1
target_drv:	ds.w	1
bpb_recsiz:	ds.w	1
phys_dev:	ds.w	1
target_pun:	ds.b	1
	even
num_buf:	ds.b	16
