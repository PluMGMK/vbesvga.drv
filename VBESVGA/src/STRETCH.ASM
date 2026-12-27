page    ,132
;----------------------------Module-Header------------------------------;
; Module Name: STRETCH.ASM
;
; StretchBLT at level of device driver.
;
; we will handle a stretchblt only if the following is true
;
;       source and dest is a COLOR bitmap
;
; NOTES:
;       - Does not handle mirroring in x or y.
;       - We stretch one scanline at a time into a temporary buffer,
;	  then punt to BBLT for the hard work of blitting onto dest.
;
;-----------------------------------------------------------------------;

?WIN=1

	title   StretchBLT
	%out    StretchBlt

.286

; Define the portions of GDIDEFS.INC that will be needed by bitblt.

incLogical      = 1             ;Include GDI logical object definitions
incDrawMode     = 1             ;Include GDI DrawMode definitions

	.xlist
	include CMACROS.INC
	include GDIDEFS.INC
	include DISPLAY.INC
	include MACROS.MAC
	include NJUMPS.MAC
	.list

	externA  __AHINCR               ;offset to next selector
	externA  __AHSHIFT              ;offset to next selector

	externFP GlobalAlloc
	externFP GlobalLock
	externFP GlobalUnlock
	externFP GlobalFree

ifdef PALETTES
	externB PaletteModified         ; 0ffh IF palette modified
	externB PaletteTranslationTable ; mem8 -> dev color translation
	externB PaletteIndexTable       ; dev -> mem8 color translation
endif

ifdef   EXCLUSION                       ;If cursor exclusion
	externNP exclude                ;Exclude area from screen
	externNP unexclude              ;Restore excluded area to screen
endif

sBegin  Data

	externB enabled_flag            ;Non-zero if output allowed

sEnd    Data

PUBDEFS equ 1

sBegin  Code
assumes cs,Code

    externW     _cstods                 ; in CURSOR.ASM
    externW	pxbytes			; in SWCURS.ASM
    externW	ColourFormat_CS
    externFP	BitBlt

CP_DEV		equ	00000001b	;copying from display rather than memory
CP_MIRROR	equ	00000010b	;mirroring
CP_1_1		equ	00000100b	;no stretching
CP_NARROW	equ	00001000b	;compress instead of stretching

copy_scan_functions label word          ;function table for copy_scan routines
	dw	copy_scan_widen		; fractional upscaling
	dw	copy_scan_nediw		; fractional upscaling, mirrored
	dw	copy_scan_ident		; no scaling, just copy
	dw      copy_scan_tnedi		; no scaling, just mirror
	dw	copy_scan_narrow	; fractional downscaling
	dw	copy_scan_worran	; fractional downscaling, mirrored
	; last two don't exist, "narrow" and "1:1" are mutually exclusive!

next_src_scan_functions label word	;function table for next_src_scan
	dw      next_src_scan_bitmap_inc
	dw      next_src_scan_device_inc
	dw      next_src_scan_bitmap_dec ;unused for now
	dw      next_src_scan_device_dec ;unused for now

next_int_scan_functions label word	;function table for next_int_scan
	dw      next_int_scan_inc
	dw      next_int_scan_dec

stos_pixel_functions	label word	;function table for stos_pixel
	dw	stos_colour1
	dw	stos_colour2
	dw	stos_colour3
	dw	stos_colour4

rep_stos_pixel_functions label word	;function table for rep_stos_pixel
	dw	rep_stos_colour1
	dw	rep_stos_colour2
	dw	rep_stos_colour3
	dw	rep_stos_colour4
; Could theoretically combine these two and use F0_XMIRROR to index,
; but I get the feeling that might cause trouble down the line...
rep_stos_reverse_functions label word	;func table for rep_stos_pixel_reverse
	dw	rep_stos_colour1_rev
	dw	rep_stos_colour2_rev
	dw	rep_stos_colour3_rev
	dw	rep_stos_colour4_rev

lods_pixel_functions	label word	;function table for lods_pixel
	dw	lods_colour1		; bitmap
	dw	lods_colour2		; bitmap
	dw	lods_colour3		; bitmap
	dw	lods_colour4		; bitmap
	dw	lods_colour1_dev	; device
	dw	lods_colour2_dev	; device
	dw	lods_colour3_dev	; device
	dw	lods_colour4_dev	; device

;--------------------------------------------------------------------------;
;
;   StretchBlt()
;       Stretch the source bitmap/device onto the destination bitmap/device.
;
;   Entry:
;       Stack based parameters as described below.
;
;   Returns:
;       num scans handled if successfully stretched
;       else -1 indicating bailed out, GDI should handle it
;
;   Registers Preserved:
;       ES,SI,DI,BP
;
;   Entry:
;       Stack based parameters as described below.
;
;   Returns:
;       num scans handled if successfully stretched
;       else -1 indicating bailed out, GDI should handle it
;
;   Registers Preserved:
;       ES,SI,DI,BP
;
;   Registers Destroyed:
;       AX,BX,CX,DX,flags
;
;   Calls:
;       None
;
;   History:
;       Wed May 30 1990 -by- MichaelE
;           Lots of changes to handle DIB as well as DEVICE and BITMAP
;           source/destination for V7.
;
;--------------------------------------------------------------------------;
        assumes ds,Data
        assumes es,nothing        

cProc   StretchBlt,<FAR,PUBLIC,WIN,PASCAL>,<si,di>
        parmD   lpDstDev                ;--> to destination bitmap descriptor
        parmW   DstX                    ;Destination origin - x coordinate
        parmW   DstY                    ;Destination origin - y coordinate
        parmW   DstXE                   ;x extent of the BLT
        parmW   DstYE                   ;y extent of the BLT
        parmD   lpSrcDev                ;--> to source bitmap descriptor
        parmW   SrcX                    ;Source origin - x coordinate
        parmW   SrcY                    ;Source origin - y coordinate
        parmW   SrcXE                   ;x extent of the BLT
        parmW   SrcYE                   ;y extent of the BLT
        parmD   Rop                     ;Raster operation descriptor
        parmD   lpPBrush                ;--> to a physical brush (pattern)
        parmD   lpDrawMode              ;--> to a drawmode
        parmD   lpClip                  ;Clip rect

	; Fractional parts of the bounding rectangles - obviously these
	; are initially zero, but once we start clipping the dst we can
	; get fractional pixels in the src!
	localW	SrcX_frac
	localW	SrcY_frac
	localW	SrcXE_frac
	localW	SrcYE_frac

	localW	DstXSrc_int		;integer part of DstX:SrcX ratio
	localW	DstXSrc_frac		;fraction part of DstX:SrcX ratio
	localW	DstYSrc_int		;integer part of DstY:SrcY ratio
	localW	DstYSrc_frac		;fraction part of DstY:SrcY ratio
	localW	SrcXDst_int		;integer part of SrcX:DstX ratio
	localW	SrcXDst_frac		;fraction part of SrcX:DstX ratio
	localW	SrcYDst_int		;integer part of SrcY:DstY ratio
	localW	SrcYDst_frac		;fraction part of SrcY:DstY ratio

        localW  next_src_scan           ;Next source scan function
	localW	next_int_scan		;Next destination scan function

	localB	src_bank		;iff device
	localB	dst_bank		;iff device

        localW  copy_scan               ;Copy scan function

	localW	stos_pixel		;function to store single int pixel
	localW	rep_stos_pixel		;function to store int pixel sequence
	localW	rep_stos_pixel_reverse	;function to store int pixel sequence
	localW	lods_pixel		;function to load single src pixel

        localW  ret_scans               ;#scans actually drawn to dst
IF	0
        localB  gl_direction            ;Increment/decrement flag
INCREASING      equ     +1
DECREASING      equ     -1
ENDIF
        localB  gl_flag0

F0_SRC_IS_DEV	equ	CP_DEV		;Source is the device
F0_XMIRROR	equ	CP_MIRROR	;Horizontal mirroring
F0_1X1		equ	CP_1_1		;No horizontal stretching
F0_YMIRROR	equ	CP_MIRROR SHL 2	;Vertical mirroring
F0_1Y1		equ	CP_1_1 SHL 2	;No vertical stretching

        localV  bmSrc,%(SIZE BITMAP)    ;Source device data
        localV  bmInt,%(SIZE BITMAP)    ;Intermediate device data (one scanline)

	localW	hInt			;Intermediate bitmap handle

cBegin
        cld

        xor     ax,ax
        mov     ret_scans,ax
	mov	hInt,ax
	mov	gl_flag0,al

        ; mov     al,[PaletteModified]
        ; mov     local_palette_flag,al

        ;
        ;   Is this a Blt we will support?
        ;
        ;       rop must involve SRC
        ;       source and destination must be COLOR format
        ;

        mov     ax,wptr Rop[2]  ;Test the ROP first
	mov	ah,al
	and	ah,0CCh		; bits 2/3/6/7 indicate SRC=1 behaviour
	and	al,033h		; bits 0/1/4/5 indicate SRC=0 behaviour
	shr	ah,2
	xor	al,ah		; is there a difference?
	jnz	@F
        jmp	no_stretching	; no, so SRC has no bearing on the output:
				; i.e. there is nothing to stretch!
@@:
        mov     ax,DstXE
        mov     bx,SrcXE
        or      ax,ax
        jns	@F
	or	gl_flag0,F0_XMIRROR
	add	DstX,ax		; if mirrored, initial DstX is at the right
	neg	ax
	mov	DstXE,ax
@@:     or      bx,bx
        jns	@F
	xor	gl_flag0,F0_XMIRROR
	add	SrcX,bx		; if mirrored, initial SrcX is at the right
	neg	bx
	mov	SrcXE,ax
@@:	mov	cx,ax
	cmp	ax,bx
	jne	@F
	mov	DstXSrc_int,1	;set this to avoid selecting wrong copy_scan
	or	gl_flag0,F0_1X1	;mark 1:1 in x-direction
	jmp	xratios_done	;we won't need the fractional scale factor

@@:     xor     dx,dx           ;Calculate scale factor
        div     bx
        mov     DstXSrc_int,ax	;integer part in AX
	xor	ax,ax		;now make DX:AX = remainder*64k
	div	bx		;divide again => AX = fraction*64k
	mov	DstXSrc_frac,ax

	mov	ax,bx		;now calculate the inverse scale factor
	xor	dx,dx
	div	cx
	mov	SrcXDst_int,ax
	xor	ax,ax
	div	cx
	mov	SrcXDst_frac,ax

xratios_done:
        mov     ax,DstYE
        mov     bx,SrcYE
        or      ax,ax
        jns	@F
	or	gl_flag0,F0_YMIRROR
	add	DstY,ax		; if mirrored, initial DstY is at the bottom
	neg	ax
	mov	DstYE,ax
@@:     or      bx,bx
        jns	@F
	xor	gl_flag0,F0_YMIRROR
	add	SrcY,bx		; if mirrored, initial SrcY is at the bottom
	neg	bx
	mov	SrcYE,bx
@@:	mov	cx,ax
	cmp	ax,bx
	jne	@F
	or	gl_flag0,F0_1Y1	;mark 1:1 in y-direction
	jmp	yratios_done	;we won't need the scale factor

@@:     xor     dx,dx           ;Calculate scale factor
        div     bx
        mov     DstYSrc_int,ax	;integer part in AX
	xor	ax,ax		;now make DX:AX = remainder*64k
	div	bx		;divide again => AX = fraction*64k
	mov	DstYSrc_frac,ax

	mov	ax,bx		;now calculate the inverse scale factor
	xor	dx,dx
	div	cx
	mov	SrcYDst_int,ax
	xor	ax,ax
	div	cx
	mov	SrcYDst_frac,ax

yratios_done:
	mov	al,gl_flag0     ; test for a 1:1 blit and give to BitBlt
        test	al,F0_XMIRROR+F0_YMIRROR
	jnz	@F		; mirroring means it's not really 1:1
	test	al,F0_1X1+F0_1Y1
	jz	@F		; Zero --> neither 1:1 in X nor Y
        jp      no_stretching	; Parity but not Zero --> 1:1 in BOTH


@@:     smov    es,ss
	lea	di,SrcYE_frac		; zero out the fractional parts
	mov	cx,4			; 4 fractions - one for each edge of src
	xor	ax,ax
	rep	stosw

        mov     dl,enabled_flag         ;Save enabled_flag while we still
        				;  have DS pointing to Data

        lds     si,lpSrcDev             ;Test the source device
        assumes ds,nothing
        lea     di,bmSrc
        mov     cx,(size BITMAP) / 2
        rep     movsw
        mov     ax,bmSrc.bmType
        or      ax,ax
        jz      @F
	test	dl,0FFh			;device enabled?
	jz	bottle_it		;no, go return zero
	or	gl_flag0,F0_SRC_IS_DEV	;flag that source is the screen
@@:     mov     ax,wptr bmSrc.bmPlanes
	cmp	ax,[ColourFormat_CS]	;Our colour?
	jne	let_gdi_do_it		;no, we won't handle that then

@@:     lds     si,lpDstDev             ;Test the dest device
        cmp     [si].bmType,0
        jz      @F
	test	dl,0FFh			;device enabled?
	jz	bottle_it		;no, go return zero
@@:     mov     ax,wptr [si].bmPlanes
	cmp	ax,wptr bmSrc.bmPlanes	;Same as source?
	jne	let_gdi_do_it		;no, we won't handle that then

	; All checks passed, we have stretching to do!
	jmp	time_to_stretch

bottle_it:
	; ret_scans remains zero, so we return and say we did nothing
	; (which is true, because we were asked to copy to/from a 
	;  disabled device!)
	jmp	stretchblt_ok

no_stretching:
	; the blit doesn't involve any stretching, so go directly to BitBlt
	; (but first make sure we clip it properly!)

	; get our notional rectangle into AX,BX,CX,DX
	mov	ax,DstX
	mov	bx,ax
	add	bx,DstXE
	mov	cx,DstY
	mov	dx,cx
	add	dx,DstYE

	; check it against lpClip
	lds	si,lpClip
	cmp	ax,[si].left
	jae	@F
	mov	ax,[si].left

@@:	cmp	bx,[si].right
	jbe	@F
	mov	bx,[si].right

@@:	cmp	cx,[si].top
	jae	@F
	mov	cx,[si].top

@@:	cmp	dx,[si].bottom
	jbe	@F
	mov	dx,[si].bottom

@@:	; turn BX and DX back into extents rather than abs coords
	sub	bx,ax
	sub	dx,cx

	cCall	BitBlt,<lpDstDev,ax,cx,lpSrcDev,SrcX,SrcY,bx,dx,Rop,lpPBrush,lpDrawMode>
        jmp     short stretchblt_exit

let_gdi_do_it:
        mov     ax,-1
        jmp     short stretchblt_exit

;--------------------------------------------------------------------------;
;
;   We have a StretchBlt we are willing to do!
;
;   ds:si   --> dest PDEVICE
;
;   dupX    expansion factor in X dir
;   dupY    expansion factor in Y dir
;
;--------------------------------------------------------------------------;
time_to_stretch:

        call    stretch_init
        jc      stretchblt_exit

	test	gl_flag0,F0_1Y1
	jz	stretch_not1y1

@@:	call	[copy_scan]
	inc	ret_scans
	dec	SrcYE
	dec	DstYE
	jnz	@B
	jmp	short stretched

stretch_not1y1:
	cmp	DstYSrc_int,0
	jnz	@F
	call	stretch_y_contract
	jmp	short stretched
@@:     call    stretch_y_expand

stretched:
ifdef EXCLUSION
        mov     al,gl_flag0
        test    al,F0_SRC_IS_DEV   
        jz      @f
        call    unexclude
@@:
endif
	; now blit the stretched bitmap out to our actual destination!
	lea	ax,bmInt
	cCall	BitBlt,<lpDstDev,DstX,DstY,ss,ax,0,0,[bmInt.bmWidth],[bmInt.bmHeight],Rop,lpPBrush,lpDrawMode>
	test	ax,ax
	jz	stretchblt_exit

stretchblt_ok:
        mov     ax,ret_scans            ; return # scans drawn

stretchblt_exit:
	mov	si,hInt
	test	si,si
	jz	@F
	mov	di,ax
	cCall	GlobalUnlock,<si>
	cCall	GlobalFree,<si>
	mov	ax,di
@@:
cEnd

;--------------------------------------------------------------------------;
;
;   stretch_y_contract
;
;   a y contract StretchBlt (DstYE < SrcYE) is handled
;
;   Entry:
;       ds:si   --> start of source scan
;       es:di   --> start of destination scan
;   Returns:
;
;   Error Returns:
;       None
;   Registers Preserved:
;       ES,DI,BP
;   Registers Destroyed:
;       AX,BX,CX,DX,SI,flags
;   Calls:
;       None
;   History:
;
;--------------------------------------------------------------------------;

        ?_pub   stretch_y_contract
stretch_y_contract PROC NEAR

stretchblt_contract_first:
	; We need to go to the "middle" of the first dest scanline,
	; so set the initial fractional source position to HALF
	; of the src:dest ratio. We then need to *add* the frac
	; part to the left source fraction, and *subtract* the
	; int part from the number of scanlines to xlate.
	mov	cx,SrcYDst_int
	mov	bx,SrcYDst_frac	; accumulate fraction here
	shr	cx,1		; halve it
	rcr	bx,1		; halve it
	add	bx,SrcY_frac	; initial position
	adc	cx,0
	sub	SrcYE_frac,bx
stretch_contract_loop:	; this loops over dest integer scanlines
	; at this point, we need to skip CX full src scanlines
	jcxz	@F
	call	[next_src_scan]
	inc	ret_scans
	dec	SrcYE
	loop	stretch_contract_loop
@@:	call	[copy_scan]
	mov	cx,SrcYDst_int
	mov	bx,SrcYDst_frac
	sub	SrcYE_frac,bx
	adc	cx,0
	dec	cx		; because SI is @ scanline n+1
	dec	DstYE
	jnz	stretch_contract_loop
stretch_y_contract_exit:
        ret
stretch_y_contract ENDP

;--------------------------------------------------------------------------;
;
;   stretch_y_expand
;
;   a y expand StretchBlt (DstYE > SrcYE) is handled , currently the expand
;   factor is assumed constant.
;
;   Entry:
;       ds:si   --> start of source scan
;       es:di   --> start of destination scan
;   Returns:
;
;   Error Returns:
;       None
;   Registers Preserved:
;       ES,DI,BP
;   Registers Destroyed:
;       AX,BX,CX,DX,SI,flags
;   Calls:
;       None
;   History:
;
;--------------------------------------------------------------------------;

        ?_pub   stretch_y_expand
stretch_y_expand PROC NEAR

stretchblt_expand_first:
	; deal with the first fractional scanline, if any
	mov	ax,SrcY_frac
	neg	ax
	jz	stretch_expand_first_done
	sub	SrcYE_frac,ax
	sbb	SrcYE,0	; total integer src scanlines to do
	jnc	@F
	; if this carried, it means that the initial fractional scanline
	; is MORE THAN enough, so zero out everything!
	add	ax,SrcYE_frac	; restrict AX to SrcYE_frac
	xor	bx,bx
	mov	SrcYE_frac,bx
	mov	SrcYE,bx
@@:
	mov	cx,ax
	mul	DstYSrc_frac
	mov	ax,cx
	mov	cx,dx	; fractional dest scanline from fractional src scanline
	mul	DstYSrc_int
	add	ax,cx	; total fractional dest scanline from fractional src scanline
	adc	dx,0	; total full dest scanline from fractional src scanline
	push	ax
	; if this fractional src scanline doesn't even amount to a single dest
	; scanline, then just forget about it...
	jnz	@F
	call	[next_src_scan]
	jmp	short stretch_expand_first_pop
	xor	dx,dx

@@:	push	dx
	call	[copy_scan]
	dec	DstYE
	inc	ret_scans
	pop	dx
	dec	dx
	jz	stretch_expand_first_pop
	push	ds
	push	si
	mov	ds,cx
	mov	si,bx
@@:
	mov	ax,bmInt.bmWidthBytes
	mov	cx,ax
	shr	cx,1
	rep	movsw
	sub	si,ax
	sub	di,ax
	call	[next_int_scan]
	dec	DstYE
	dec	dx
	jnz	@B
	mov	cx,ds
	mov	bx,si
	pop	si
	pop	ds
stretch_expand_first_pop:
	pop	ax
stretch_expand_first_done:
	; at this point, AX is zero if no initial fractional src scanline
	; otherwise it is the accumulated fractional dest scanline!
	xchg	bx,ax	; accumulate dest scanline fraction in BX
	cmp	SrcYE,0
	jz	stretch_expand_last
stretch_expand_loop:	; this loops over source integer scanlines
	push	bx
	call	[copy_scan]
	mov	ax,bx
	pop	bx
	inc	ret_scans
	dec	DstYE
	; if DstYE gets to zero before we're done, then we stop immediately -
	; otherwise we march off the end of the buffer, and crash...
	jz	j_stretch_y_expand_exit
	mov	dx,DstYSrc_int
	add	bx,DstYSrc_frac
	adc	dx,0
	dec	dx
	jz	stretch_expand_loop_adv
	; make sure DstYE doesn't get to zero before DX
	cmp	dx,DstYE
	jb	@F
	mov	dx,DstYE
@@:
	push	ds
	push	si
	mov	ds,cx
	mov	si,ax
@@:
	mov	ax,bmInt.bmWidthBytes
	mov	cx,ax
	shr	cx,1
	rep	movsw
	sub	si,ax
	sub	di,ax
	call	[next_int_scan]
	dec	DstYE
	dec	dx
	jnz	@B
	mov	cx,ds
	mov	ax,si
	pop	si
	pop	ds
stretch_expand_loop_adv:
	dec	SrcYE
	jnz	stretch_expand_loop
stretch_expand_last:
	mov	bx,ax	; save SI from the previous loop
	; deal with any remaining fractional source scanline
	mov	ax,SrcYE_frac
	test	ax,ax
	jnz	@F
	; nothing left in the source, but have we fallen short of filling the
	; destination buffer?
	mov	dx,DstYE
	test	dx,dx
	mov	ax,bx
	jnz	stretch_expand_final_repeat
j_stretch_y_expand_exit:
	jmp	short stretch_y_expand_exit

@@:	mov	cx,ax
	mul	DstYSrc_frac
	mov	ax,cx
	mov	cx,dx	; fractional dest scanline from fractional src scanline
	mul	DstYSrc_int
	add	ax,cx	; total fractional dest scanline from fractional src scanline
	adc	dx,0	; total full dest scanline from fractional src scanline
	add	bx,ax	; accumulate the last fractional dest scanline
	adc	dx,0	; total full dest scanline from fractional src scanline
	; if this fractional src scanline doesn't even amount to a single dest
	; scanline, then just forget about it...
	jz	stretch_y_expand_exit
	push	dx
	call	[copy_scan]
	pop	dx
	inc	ret_scans
	dec	dx
	; if DstYE gets to zero before DX, then we stop immediately -
	; otherwise we march off the end of the buffer, and crash...
	dec	DstYE
	jz	stretch_y_expand_exit
stretch_expand_final_repeat:
	push	ds
	push	si
	mov	ds,cx
	mov	si,bx
	mov	bx,bmInt.bmWidthBytes
@@:
	mov	cx,bx
	shr	cx,1
	rep	movsw
	sub	si,bx
	sub	di,bx
	call	[next_int_scan]
	dec	dx
	; swap the order here: we want to set ZF based on DstYE, not DX,
	; because this means we fill in exactly as many remaining scanlines
	; as are needed, instead of overshooting (crash) or leaving some
	; blank (artefact)!
	dec	DstYE
	jnz	@B
	pop	si
	pop	ds
stretch_y_expand_exit:
        ret
stretch_y_expand ENDP

;--------------------------------------------------------------------------;
;
;   stretch_copy_scan
;
;   A full scanline from the source is read in and expanded / compressed /
;   mirrored, the output version is placed in our intermediate bitmap
;
;   Entry:
;       ds:si	--> beginning of scan (word aligned)
;	es:di	--> beginning of scan in intermediate bitmap
;       ss:bp   --> StretchBlt stack frame
;   Returns:
;       intermediate bitmap contains expanded scanline
;       ds:si	--> advanced to next scan
;       es:di	--> advanced to next scan
;	cx:bx	--> the scan we just filled
;   Error Returns:
;       None
;   Registers Preserved:
;       ES,DI,BP
;   Registers Destroyed:
;       AX,BX,CX,DX,SI,flags
;   Calls:
;       None
;   History:
;       Wed May 30 1990 -by- MichaelE
;           More funcs for DIB/BMP/DEV special cases, faster inner loop.
;   
;--------------------------------------------------------------------------;
        ?_pub   stretch_copy_scan
stretch_copy_scan PROC NEAR
;
; source is narrower than dest
;
copy_scan_widen:
	push	di
	push	si
	test	gl_flag0,F0_SRC_IS_DEV
	jz	@F
	mov	al,src_bank
	push	ax
@@:
	; set up source pixel counters
	mov	cx,SrcXE
	mov	bx,SrcXE_frac
	; deal with the first fractional pixel, if any
	mov	ax,SrcX_frac
	neg	ax
	jz	copy_scan_widen_done_first
	sub	bx,ax
	sbb	cx,0	; total integer src pixels to do
	jnc	@F
	; if this carried, it means that the initial fractional pixel
	; is MORE THAN enough, so zero out everything!
	add	ax,bx	; restrict AX to SrcXE_frac
	xor	bx,bx
	mov	cx,bx
@@:	push	cx
	mov	cx,ax
	mul	DstXSrc_frac
	mov	ax,cx
	mov	cx,dx	; fractional dest pixel from fractional src pixel
	mul	DstXSrc_int
	add	ax,cx	; total fractional dest pixel from fractional src pixel
	adc	dx,0	; total full dest pixel from fractional src pixel
	mov	cx,dx
	push	ax
	call	[lods_pixel]
	call	[rep_stos_pixel]
	pop	ax
	pop	cx
copy_scan_widen_done_first:
	; at this point, AX is zero if there was no initial fractional src pixel
	; otherwise it is the accumulated fractional dest pixel!
	push	bx	; save fractional source pixel count
	; CX can also be zero, if there was only a fractional pixel to do in the
	; first place!
	jcxz	copy_scan_widen_last
	mov	bx,ax	; accumulate dest pixel fraction here
copy_scan_widen_loop:	; this loops over source integer pixels
	call	[lods_pixel]
	push	cx
	mov	cx,DstXSrc_int
	add	bx,DstXSrc_frac
	adc	cx,0
	call	[rep_stos_pixel]
	pop	cx
	loop	copy_scan_widen_loop
copy_scan_widen_last:
	; deal with any remaining fractional source pixel
	pop	cx
	jcxz	@F
	mov	ax,cx
	mul	DstXSrc_frac
	mov	ax,cx
	mov	cx,dx	; fractional dest pixel from fractional src pixel
	mul	DstXSrc_int
	add	ax,cx	; total fractional dest pixel from fractional src pixel
	adc	dx,0	; total full dest pixel from fractional src pixel
	add	bx,ax	; accumulate the last fractional dest pixel
	adc	dx,0	; total full dest pixel from fractional src pixel
	mov	cx,dx
	call	[lods_pixel]
	call	[rep_stos_pixel]

@@:	test	gl_flag0,F0_SRC_IS_DEV
	jz	@F
	pop	bx
	cmp	src_bank,bl
	je	@F
	mov	src_bank,bl
	xchg	bl,dl
	SET_BANK
	xchg	bl,dl
@@:
	pop	si
	pop	bx
	mov	cx,bx
	add	cx,bmInt.bmWidthBytes
	sub	cx,di
	jna	@F
	xchg	cx,ax
	div	byte ptr [pxbytes]
	xor	ah,ah	; forget the remainder!
	xchg	cx,ax
	; if we failed to fill the entire scanline,
	; just repeat the last pixel until we do!
	call	[rep_stos_pixel]
@@:	; restore to start of scanline
	mov	di,bx
        call    [next_src_scan]
	mov	cx,es
        call    [next_int_scan]
        ret
;
; source is narrower than dest, mirrored
;
copy_scan_nediw:
	push	di
	push	si
	; mirroring --> point at end of dest scanline!
	mov	ax,DstXE
	dec	ax
	mul	[pxbytes]
	add	di,ax

	test	gl_flag0,F0_SRC_IS_DEV
	jz	@F
	mov	al,src_bank
	push	ax
@@:
	; set up source pixel counters
	mov	cx,SrcXE
	mov	bx,SrcXE_frac
	; deal with the first fractional pixel, if any
	mov	ax,SrcX_frac
	neg	ax
	jz	copy_scan_nediw_done_first
	sub	bx,ax
	sbb	cx,0	; total integer src pixels to do
	jnc	@F
	; if this carried, it means that the initial fractional pixel
	; is MORE THAN enough, so zero out everything!
	add	ax,bx	; restrict AX to SrcXE_frac
	xor	bx,bx
	mov	cx,bx
@@:	push	cx
	mov	cx,ax
	mul	DstXSrc_frac
	mov	ax,cx
	mov	cx,dx	; fractional dest pixel from fractional src pixel
	mul	DstXSrc_int
	add	ax,cx	; total fractional dest pixel from fractional src pixel
	adc	dx,0	; total full dest pixel from fractional src pixel
	mov	cx,dx
	push	ax
	call	[lods_pixel]
	call	[rep_stos_pixel_reverse]
	pop	ax
	pop	cx
copy_scan_nediw_done_first:
	; at this point, AX is zero if there was no initial fractional src pixel
	; otherwise it is the accumulated fractional dest pixel!
	push	bx	; save fractional source pixel count
	; CX can also be zero, if there was only a fractional pixel to do in the
	; first place!
	jcxz	copy_scan_nediw_last
	mov	bx,ax	; accumulate dest pixel fraction here
copy_scan_nediw_loop:	; this loops over source integer pixels
	call	[lods_pixel]
	push	cx
	mov	cx,DstXSrc_int
	add	bx,DstXSrc_frac
	adc	cx,0
	call	[rep_stos_pixel_reverse]
	pop	cx
	loop	copy_scan_nediw_loop
copy_scan_nediw_last:
	; deal with any remaining fractional source pixel
	pop	cx
	jcxz	@F
	mov	ax,cx
	mul	DstXSrc_frac
	mov	ax,cx
	mov	cx,dx	; fractional dest pixel from fractional src pixel
	mul	DstXSrc_int
	add	ax,cx	; total fractional dest pixel from fractional src pixel
	adc	dx,0	; total full dest pixel from fractional src pixel
	add	bx,ax	; accumulate the last fractional dest pixel
	adc	dx,0	; total full dest pixel from fractional src pixel
	mov	cx,dx
	call	[lods_pixel]
	call	[rep_stos_pixel_reverse]

@@:	test	gl_flag0,F0_SRC_IS_DEV
	jz	@F
	pop	bx
	cmp	src_bank,bl
	je	@F
	mov	src_bank,bl
	xchg	bl,dl
	SET_BANK
	xchg	bl,dl
@@:
	pop	si
	pop	bx
	mov	cx,di
	sub	cx,bx
	; DI should be at pixel "-1" after reverse stos, so a non-negative
	; result of DI-BX indicates that we didn't fill the full scanline.
	js	@F
	xchg	cx,ax
	div	byte ptr [pxbytes]
	xor	ah,ah	; forget the remainder!
	xchg	cx,ax
	; if we failed to fill the entire scanline,
	; just repeat the last pixel until we do!
	call	[rep_stos_pixel_reverse]
@@:	; restore to start of scanline
	mov	di,bx
        call    [next_src_scan]
	mov	cx,es
        call    [next_int_scan]
        ret
;
; source is the same width as the destination, no fractional nonsense!
;
copy_scan_ident:
	mov	ax,bmInt.bmWidthBytes
	mov	cx,ax
	mov	bx,ax

	test	gl_flag0,F0_SRC_IS_DEV
	jz	@F
	add	ax,si
	jnc	@F
	; do the bit in this bank...
	mov	cx,si
	neg	cx
	shr	cx,1
	rep	movsw
	; then move onto next bank
	inc	src_bank
	mov	dl,src_bank
	SET_BANK
	; and do the rest
	mov	cx,ax
@@:
	shr	cx,1
	rep	movsw

	sub	di,bx
	sub	si,bx
	jnc	@F

	test	gl_flag0,F0_SRC_IS_DEV
	jz	@F
	dec	src_bank
	mov	dl,src_bank
	SET_BANK

@@:     call    [next_src_scan]
	mov	bx,di
	mov	cx,es
        call    [next_int_scan]
        ret
;
; source is the same width as the destination, mirrored
;
copy_scan_tnedi:
	push	di
	push	si
	test	gl_flag0,F0_SRC_IS_DEV
	jz	@F
	mov	al,src_bank
	push	ax
@@:
	mov	ax,DstXE
	mov	cx,ax
	dec	ax
	mov	bx,[pxbytes]
	mul	bx
	; after pixel n is stos-ed, DI points at pixel n+1, whereas
	; we need to do pixel n-1 next --> so we subtract 2*pxbytes
	; each time - use BX for this quantity
	shl	bx,1
	add	di,ax
copy_scan_tnedi_loop:
	call	[lods_pixel]
	call	[stos_pixel]
	sub	di,bx
	loop	copy_scan_tnedi_loop

	test	gl_flag0,F0_SRC_IS_DEV
	jz	@F
	pop	dx
	cmp	src_bank,dl
	je	@F
	mov	src_bank,dl
	SET_BANK
@@:
	pop	si
	pop	di
        call    [next_src_scan]
	mov	bx,di
	mov	cx,es
        call    [next_int_scan]
        ret
;
; source is wider than dest
;
copy_scan_narrow:
	push	di
	push	si
	test	gl_flag0,F0_SRC_IS_DEV
	jz	@F
	mov	al,src_bank
	push	ax
@@:
	; We need to go to the "middle" of the first dest pixel,
	; so set the initial fractional source position to HALF
	; of the src:dest ratio. We then need to *add* the frac
	; part to the left source fraction, and *subtract* the
	; int part from the number of pixels to xlate.
	mov	ax,SrcXDst_int
	mov	bx,SrcXDst_frac	; accumulate fraction here
	shr	ax,1		; halve it
	rcr	bx,1		; halve it
	add	bx,SrcX_frac	; initial position
	adc	ax,0
	mov	cx,DstXE
copy_scan_narrow_loop:
	; at this point, we need to skip AX full src pixels
	mul	[pxbytes]
	add	si,ax
	jnc	@F
	test	gl_flag0,F0_SRC_IS_DEV
	jz	@F
	inc	src_bank
	mov	dl,src_bank
	SET_BANK
@@:	call	[lods_pixel]
	call	[stos_pixel]
	mov	ax,SrcXDst_int
	add	bx,SrcXDst_frac
	adc	ax,0
	dec	ax		; because SI is @ pixel n+1
	loop	copy_scan_narrow_loop

	test	gl_flag0,F0_SRC_IS_DEV
	jz	@F
	pop	bx
	cmp	src_bank,bl
	je	@F
	mov	src_bank,bl
	xchg	bl,dl
	SET_BANK
	xchg	bl,dl
@@:
	pop	si
	pop	di
        call    [next_src_scan]
	mov	bx,di
	mov	cx,es
        call    [next_int_scan]
        ret
;
; source is wider than dest, mirrored
;
copy_scan_worran:
	push	di
	push	si
	test	gl_flag0,F0_SRC_IS_DEV
	jz	@F
	mov	al,src_bank
	push	ax
@@:
	; We need to go to the "middle" of the first dest pixel,
	; so set the initial fractional source position to HALF
	; of the src:dest ratio. We then need to *add* the frac
	; part to the left source fraction, and *subtract* the
	; int part from the number of pixels to xlate.
	mov	ax,SrcXDst_int
	mov	bx,SrcXDst_frac	; accumulate fraction here
	shr	ax,1		; halve it
	rcr	bx,1		; halve it
	add	bx,SrcX_frac	; initial position
	adc	ax,0
	mov	cx,DstXE
copy_scan_worran_loop:
	; at this point, we need to skip AX full src pixels
	mul	[pxbytes]
	add	si,ax
	jnc	@F
	test	gl_flag0,F0_SRC_IS_DEV
	jz	@F
	inc	src_bank
	mov	dl,src_bank
	SET_BANK
@@:	call	[lods_pixel]
	call	[stos_pixel]
	sub	di,[pxbytes]	; go back to start of pixel just done
	sub	di,[pxbytes]	; go to the pixel to the left, that's next
	mov	ax,SrcXDst_int
	add	bx,SrcXDst_frac
	adc	ax,0
	dec	ax		; because SI is @ pixel n+1
	loop	copy_scan_worran_loop

	test	gl_flag0,F0_SRC_IS_DEV
	jz	@F
	pop	bx
	cmp	src_bank,bl
	je	@F
	mov	src_bank,bl
	xchg	bl,dl
	SET_BANK
	xchg	bl,dl
@@:
	pop	si
	pop	di
        call    [next_src_scan]
	mov	bx,di
	mov	cx,es
        call    [next_int_scan]
        ret

stretch_copy_scan ENDP

;--------------------------------------------------------------------------;
;
;   next_src_scan
;
;   advance the source pointer ds:[si] to point to the next scan
;
;   Entry:
;       ds:si   --> *beginning* of current source scan
;	SrcYE	= # source scans left, *including* current one
;   Returns:
;       ds:si   --> advanced to begining of next scan
;   Error Returns:
;       None
;   Registers Preserved:
;       ES,DI,BX,CX,BP
;   Registers Destroyed:
;       AX,DX,SI,flags
;   Calls:
;       None
;   History:
;
;--------------------------------------------------------------------------;

;
;   next_src_scan function used if the source is the device
;
next_src_scan_device PROC NEAR

next_src_scan_device_inc:
        add     si,bmSrc.bmWidthBytes
	sbb	dl,dl
	and	dl,1
        jnz     next_src_scan_device_wrap
        ret

next_src_scan_device_dec:
        sub     si,bmSrc.bmWidthBytes
	sbb	dl,dl
        jnz     next_src_scan_device_wrap
        ret

next_src_scan_device_wrap:
        add     src_bank,dl
	mov	dl,src_bank
        SET_BANK
        ret

next_src_scan_device ENDP

;
;   next_src_scan function used if the source is a bitmap
;
next_src_scan_bitmap PROC NEAR

next_src_scan_bitmap_inc:
        add     si,bmSrc.bmWidthBytes
        jc      next_src_scan_bitmap_inc_wrap
        mov     ax,bmSrc.bmFillBytes
        add     ax,si
        jc      next_src_scan_bitmap_inc_wrap
        ret

next_src_scan_bitmap_inc_wrap:
        cmp     SrcYE,1
        jbe     next_src_scan_bitmap_exit
        add     si,bmSrc.bmFillBytes
        mov     ax,ds
        add     ax,bmSrc.bmSegmentIndex
        mov     ds,ax
        ret

next_src_scan_bitmap_dec:
        sub     si,bmSrc.bmWidthBytes
        jc      next_src_scan_bitmap_dec_wrap
        ret

next_src_scan_bitmap_dec_wrap:
        cmp     SrcYE,1
        jbe     next_src_scan_bitmap_exit
        sub     si,bmSrc.bmFillBytes
        mov     ax,ds
        sub     ax,bmSrc.bmSegmentIndex
        mov     ds,ax

next_src_scan_bitmap_exit:
        ret

next_src_scan_bitmap ENDP

;--------------------------------------------------------------------------;
;
;   next_int_scan
;
;   advance the destination pointer es:[di] to point to the next scan
;
;   Entry:
;       es:di   --> *beginning* of current intermediate scan
;	DstYE	= # intermediate scans left, *including* current one
;   Returns:
;       es:di   --> advanced to begining of next scan
;   Error Returns:
;       None
;   Registers Preserved:
;       BX,CX,DX,SI,BP
;   Registers Destroyed:
;       ES,DI,AX,flags
;   Calls:
;       None
;   History:
;       Wed May 30 1990 -by- MichaelE
;           Changed inc/dec to always add offset to next scan.
;
;--------------------------------------------------------------------------;
;
;   next_dst_scan function used if the destination is a bitmap
;
next_int_scan PROC NEAR

next_int_scan_inc:
        add     di,bmInt.bmWidthBytes
        jc      next_int_scan_inc_wrap
        mov     ax,bmInt.bmFillBytes
        add     ax,di
        jc      next_int_scan_inc_wrap
        ret

next_int_scan_inc_wrap:
        cmp     DstYE,1
        jbe     next_int_scan_exit
        add     di,bmInt.bmFillBytes
        mov     ax,es
        add     ax,bmInt.bmSegmentIndex
        mov     es,ax
        ret

next_int_scan_dec:
        sub     di,bmInt.bmWidthBytes
        jc      next_int_scan_dec_wrap
        ret

next_int_scan_dec_wrap:
        cmp     DstYE,1
        jbe     next_int_scan_exit
        sub     di,bmInt.bmFillBytes
        mov     ax,es
        sub     ax,bmInt.bmSegmentIndex
        mov     es,ax

next_int_scan_exit:
        ret
next_int_scan ENDP

;--------------------------------------------------------------------------;
;
;   stretch_init
;
;   init local frame vars for StretchBlt
;
;   ENTRY:
;       ss:bp   --> stretchblt frame
;
;   EXIT:
;       CARRY if GDI should do the StretchBlt
;
;--------------------------------------------------------------------------;
stretch_init PROC NEAR
        lds     si,lpClip

; - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - ;
;
;   Input Clipping
;
;   clip the StretchBlt source rectangle (SrcX,SrcY,SrcXE,SrcYE) to the
;   extents of the source Bitmap/Device
;
;   modify the parameters of the stretch to compensate
;
; - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - ;

        mov     ax,SrcY		; max(0,-SrcY) * dupY
        neg     ax
        max_ax  0
        add     SrcY,ax
        sub     SrcYE,ax
	test	gl_flag0,F0_1Y1 ; can we skip the awkward calculations?
	jnz	@F

        mov	bx,ax
	mul	DstYSrc_frac
	xchg	bx,ax		; BX := frac component
	mov	cx,dx		; CX := frac contribution to int comp
	mul	DstYSrc_int
	add	ax,cx		; AX := full integer component
	test	bx,bx		; are we talking about frac scanline in dest?
	jz	@F

	; fractional scanlines don't exist in the output, so round it up:
	inc	ax
	push	ax
	neg	bx		; this fraction is what we added to round it
	mov	ax,bx
	; convert the fraction back to source coords:
	mul	SrcYDst_frac	; DX := frac, AX := frac of frac (negligible)
	mov	cx,dx		; CX := frac contribution to frac comp
	mov	ax,bx
	mul	SrcYDst_int	; DX := int, AX := frac
	add	ax,cx		; get the full fraction
	adc	dx,0
	; so now DX:AX is the additional source scanlines to skip, caused by
	; rounding up the clipping on the dest side:
	add	SrcY_frac,ax
        adc     SrcY,dx
	sub	SrcYE_frac,ax
        sbb     SrcYE,dx
	pop	ax
@@:	test	gl_flag0,F0_YMIRROR
	jnz	@F		; if Y mirrored, this comes off the bottom
        add     DstY,ax
@@:	sub     DstYE,ax

        mov     ax,SrcX		; max(0,-SrcX) * dupX
        neg     ax
        max_ax  0
        add     SrcX,ax
        sub     SrcXE,ax
	test	gl_flag0,F0_1X1 ; can we skip the awkward calculations?
	jnz	@F

        mov	bx,ax
	mul	DstXSrc_frac
	xchg	bx,ax		; BX := frac component
	mov	cx,dx		; CX := frac contribution to int comp
	mul	DstXSrc_int
	add	ax,cx		; AX := full integer component
	test	bx,bx		; are we talking about frac pixel in dest?
	jz	@F

	; fractional pixels don't exist in the output, so round it up:
	inc	ax
	push	ax
	neg	bx		; this fraction is what we added to round it
	mov	ax,bx
	; convert the fraction back to source coords:
	mul	SrcXDst_frac	; DX := frac, AX := frac of frac (negligible)
	mov	cx,dx		; CX := frac contribution to frac comp
	mov	ax,bx
	mul	SrcXDst_int	; DX := int, AX := frac
	add	ax,cx		; get the full fraction
	adc	dx,0
	; so now DX:AX is the additional source pixels to skip, caused by
	; rounding up the clipping on the dest side:
	add	SrcX_frac,ax
        adc     SrcX,dx
	sub	SrcXE_frac,ax
        sbb     SrcXE,dx
	pop	ax
@@:	test	gl_flag0,F0_XMIRROR
	jnz	@F		; if X mirrored, this comes off the right
        add     DstX,ax
@@:	sub     DstXE,ax

        mov     ax,SrcY		; max(0,SrcY+SrcYE-BitmapHeight) * dupY
        add     ax,SrcYE
        sub     ax,bmSrc.bmHeight
        max_ax  0
        sub     SrcYE,ax
	test	gl_flag0,F0_1Y1 ; can we skip the awkward calculations?
	jnz	@F

        mov	bx,ax
	mul	DstYSrc_frac
	xchg	bx,ax		; BX := frac component
	mov	cx,dx		; CX := frac contribution to int comp
	mul	DstYSrc_int
	add	ax,cx		; AX := full integer component
	test	bx,bx		; are we talking about frac scanline in dest?
	jz	@F

	; fractional scanlines don't exist in the output, so round it up:
	inc	ax
	push	ax
	neg	bx		; this fraction is what we added to round it
	mov	ax,bx
	; convert the fraction back to source coords:
	mul	SrcYDst_frac	; DX := frac, AX := frac of frac (negligible)
	mov	cx,dx		; CX := frac contribution to frac comp
	mov	ax,bx
	mul	SrcYDst_int	; DX := int, AX := frac
	add	ax,cx		; get the full fraction
	adc	dx,0
	; so now DX:AX is the additional source scanlines to skip, caused by
	; rounding up the clipping on the dest side:
	sub	SrcYE_frac,ax
        sbb     SrcYE,dx
	pop	ax
@@:	test	gl_flag0,F0_YMIRROR
	jz	@F		; if Y mirrored, this comes off the top
        add     DstY,ax
@@:	sub     DstYE,ax

        mov     ax,SrcX		; max(0,SrcX+SrcXE-BitmapWidth) * dupX
        add     ax,SrcXE
        sub     ax,bmSrc.bmWidth
        max_ax  0
        sub     SrcXE,ax
	test	gl_flag0,F0_1X1 ; can we skip the awkward calculations?
	jnz	@F

        mov	bx,ax
	mul	DstXSrc_frac
	xchg	bx,ax		; BX := frac component
	mov	cx,dx		; CX := frac contribution to int comp
	mul	DstXSrc_int
	add	ax,cx		; AX := full integer component
	test	bx,bx		; are we talking about frac pixel in dest?
	jz	@F

	; fractional pixels don't exist in the output, so round it up:
	inc	ax
	push	ax
	neg	bx		; this fraction is what we added to round it
	mov	ax,bx
	; convert the fraction back to source coords:
	mul	SrcXDst_frac	; DX := frac, AX := frac of frac (negligible)
	mov	cx,dx		; CX := frac contribution to frac comp
	mov	ax,bx
	mul	SrcXDst_int	; DX := int, AX := frac
	add	ax,cx		; get the full fraction
	adc	dx,0
	; so now DX:AX is the additional source pixels to skip, caused by
	; rounding up the clipping on the dest side:
	sub	SrcXE_frac,ax
        sbb     SrcXE,dx
	pop	ax
@@:	test	gl_flag0,F0_XMIRROR
	jz	@F		; if X mirrored, this comes off the left
        add     DstX,ax
@@:	sub     DstXE,ax

; - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - ;
;
;   Output clipping
;
;   clip the StretchBlt destination rectangle (DstX,DstY,DstXE,DstYE)
;   to the clip retangle suplied by GDI (lpClip)
;
;   again, modify the parameters to compensate (including fractional
;   bounds on src rectangle!)
;
; - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - ;

        ?_pub stretch_clip_Y_top
stretch_clip_Y_top:
        mov     ax,[si].top
        sub     ax,DstY
	jle	stretch_clip_Y_bottom	; less/equal => no more clipping at top
	add	DstY,ax
	sub	DstYE,ax
	xor	bx,bx
	test	gl_flag0,F0_1Y1 	; can we skip the awkward calculations?
	jnz	@F

        mov	bx,ax
	mul	SrcYDst_frac
	xchg	bx,ax			; BX := frac component
	mov	cx,dx			; CX := frac contribution to int comp
	mul	SrcYDst_int
	add	ax,cx			; AX := full integer component

@@:	test	gl_flag0,F0_YMIRROR
	jnz	@F			; if Y mirrored, it comes off src bottom
	add	SrcY_frac,bx
	adc	SrcY,ax
@@:	sub	SrcYE_frac,bx
	sbb	SrcYE,ax

stretch_clip_Y_bottom:
        mov     ax,DstY
        add     ax,DstYE
        sub     ax,[si].bottom
	jle	stretch_clip_X_left	; less/equal => no more clip at bottom
	sub	DstYE,ax
	xor	bx,bx
	test	gl_flag0,F0_1Y1 	; can we skip the awkward calculations?
	jnz	@F

        mov	bx,ax
	mul	SrcYDst_frac
	xchg	bx,ax			; BX := frac component
	mov	cx,dx			; CX := frac contribution to int comp
	mul	SrcYDst_int
	add	ax,cx			; AX := full integer component

@@:	test	gl_flag0,F0_YMIRROR
	jz	@F			; if Y mirrored, it comes off src top
	add	SrcY_frac,bx
	adc	SrcY,ax
@@:	sub	SrcYE_frac,bx
	sbb	SrcYE,ax

stretch_clip_X_left:
        mov     ax,[si].left
        sub     ax,DstX
	jle	stretch_clip_X_right	; less/equal => no more clip at left
	add	DstX,ax
	sub	DstXE,ax
	xor	bx,bx
	test	gl_flag0,F0_1X1 	; can we skip the awkward calculations?
	jnz	@F

        mov	bx,ax
	mul	SrcXDst_frac
	xchg	bx,ax			; BX := frac component
	mov	cx,dx			; CX := frac contribution to int comp
	mul	SrcXDst_int
	add	ax,cx			; AX := full integer component

@@:	test	gl_flag0,F0_XMIRROR
	jnz	@F			; if X mirrored, it comes off src right
	add	SrcX_frac,bx
	adc	SrcX,ax
@@:	sub	SrcXE_frac,bx
	sbb	SrcXE,ax

stretch_clip_X_right:
        mov     ax,DstX
        add     ax,DstXE
        sub     ax,[si].right
	jle	stretch_clipping_done	; less/equal => no more clip at right
	sub	DstXE,ax
	xor	bx,bx
	test	gl_flag0,F0_1X1 	; can we skip the awkward calculations?
	jnz	@F

        mov	bx,ax
	mul	SrcXDst_frac
	xchg	bx,ax			; BX := frac component
	mov	cx,dx			; CX := frac contribution to int comp
	mul	SrcXDst_int
	add	ax,cx			; AX := full integer component

@@:	test	gl_flag0,F0_XMIRROR
	jz	@F			; if X mirrored, it comes off src left
	add	SrcX_frac,bx
	adc	SrcX,ax
@@:	sub	SrcXE_frac,bx
	sbb	SrcXE,ax

stretch_clipping_done:
; - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - ;
;
;  Now we have cut the size of the destination rectangle to the absolute
;  minimum necessary to complete the operation. We need to make a new
;  bitmap of that size, to be filled in by the stretch and then blitted
;  out to the actual destination. 
;
; - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - ;

	xor	ax,ax
	mov	bx,DstXE
	mov	cx,DstYE
	mov	dx,[ColourFormat_CS]
	mov	bmInt.bmType,ax		;it's a memory bitmap
	mov	bmInt.bmWidth,bx
	mov	bmInt.bmHeight,cx
	mov	wptr bmInt.bmPlanes,dx
	mov	ax,bx
	mul	[pxbytes]
	inc	ax
	and	al,NOT 1
	mov	bmInt.bmWidthBytes,ax
	mov	bx,ax
	mul	cx
	mov	bmInt.bmWidthPlanes.lo,ax
	mov	bmInt.bmWidthPlanes.hi,dx

	test	dx,dx
	; if DX is zero, SegmentIndex will be zero, indicating
	; small bitmap
	mov	bmInt.bmSegmentIndex,dx
	mov	bmInt.bmFillBytes,dx
	; assume all scanlines fit in a single segment
	mov	bmInt.bmScanSegment,cx
	jz	@F
	; if huge, calculate the scans per segment
	xor	ax,ax
	mov	dx,1
	div	bx
	mov	bmInt.bmScanSegment,ax
	mov	bmInt.bmFillBytes,dx

	; now calculate how many bytes we actually need to allocate
	; (including padding)
	xchg	cx,ax	; CX := scans per seg
	cwd		; DX:AX := total scans
	dec	ax
	div	cx	; AX := total full segs
	inc	dx	; DX := scans in last seg
	mov	cx,ax
	mov	ax,dx
	mul	bx	; DX:AX := bytes in last seg
	mov	dx,cx	; DX:AX := total bytes to alloc
	; huge bitmap --> segment index = __AHINCR
	mov	bmInt.bmSegmentIndex,__AHINCR

@@:	; fuAlloc = GMEM_SHARE (2000h) | GMEM_MOVEABLE (2)
	cCall	GlobalAlloc,<2002h,dx,ax>
	test	ax,ax
	; TODO: Under certain favourable conditions, it should
	; be possible to do it piecewise if there isn't enough
	; memory available for the full allocation.
	; * If source and dest are different bitmaps, it's OK
	; * If they are the same bitmap but don't overlap, it's OK
	; * If they overlap without mirroring, it's OK but we need
	;   to be careful about the direction
	;
	; But let's get the basic case working first...
	jz	stretch_init_fail
	mov	hInt,ax

	cCall	GlobalLock,<ax>
	test	dx,dx
	jnz	stretch_init_buffer_size_ok

	cCall	GlobalFree,<hInt>
	mov	hInt,ax	; becomes zero if freed, otherwise stays the same

stretch_init_fail:
	mov	ax,-1	; let GDI do it
        stc
        ret

stretch_init_buffer_size_ok:

	mov	bmInt.bmBits.off,ax
	mov	bmInt.bmBits.sel,dx

	; associated device is the same as for the final destination
	lds	si,lpDstDev
	mov	di,ds
	; if DstDev is the display, then it itself *is* the associated
	; PDEVICE!
	cmp	[si].bmType,0
	jnz	@F
	; otherwise, copy the pointer
	mov	di,[si].bmlpPDevice.sel
	mov	si,[si].bmlpPDevice.off
@@:	mov	bmInt.bmlpPDevice.off,si
	mov	bmInt.bmlpPDevice.sel,di
IF 0	; not doing this for now, since we have intermediate bitmap
; - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - ;
;
;   Determine the direction of the Stretch
;
; - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - ;

;  assume most favorable case

        mov     ah,INCREASING

;  source present
;  check if source and destination are same bitmaps

        mov     dx,off_lpSrcDev
        cmp     dx,off_lpDstDev
        jne     step_dir_found

        mov     dx,seg_lpSrcDev
        cmp     dx,seg_lpDstDev
        jne     step_dir_found

;  source and destination are the same
;  check if rectangles overlap

        mov     dx,SrcXE
        add     dx,SrcX
        cmp     dx,DstX                 ; src.x + src.dx <= dest.x ?
        jbe     step_dir_found          ; --yes

        mov     dx,DstXE
        add     dx,DstX
        cmp     dx,SrcX                 ; dst.x + dst.dx <= src.x ?
        jbe     step_dir_found          ; --yes

        mov     dx,SrcYE
        add     dx,SrcY
        cmp     dx,DstY                 ; src.y + src.dy <= dest.y ?
        jbe     step_dir_found          ; --yes

        mov     dx,DstYE
        add     dx,DstY
        cmp     dx,SrcY                 ; dst.y + dst.dy <= src.y ?
        jbe     step_dir_found          ; --yes
;
;   rectangles overlap
;
;   determine which direction to process by comparing the distances shown below
;   if A > B go forward else go backward.
;
;       +-----------------+
;       |Dst    ^         |
;       |       |------------------ A = SrcY - DstY
;       |       v         |
;       |    +------+     |
;       |    |Src   |     |
;       |    |      |     |
;       |    +------+     |
;       |       ^         |
;       |       |------------------ B = (DstY + DstYE) - (SrcY + SrcYE)
;       |       |         |
;       |       v         |     A - B = 2SrcY - 2DstY - DstYE - SrcYE
;       +-----------------+
;
        mov     bx,SrcY
        mov     cx,DstY
        add     bx,bx
        add     cx,cx
        sub     bx,cx
        sub     bx,DstYE
        sub     bx,SrcYE
        jge     step_dir_found

;  overlap requires move start at high end

        mov     ah,DECREASING

;  save the results

step_dir_found:
        mov     gl_direction,ah

        ;   if we are going backward, switch the meaning of clip_top
        ;   and clip_bottom

        cmp     ah,INCREASING
        je      @f
        mov     ax,clip_top
        mov     bx,clip_bottom
        mov     clip_top,bx
        mov     clip_bottom,ax
@@:
ENDIF;0
        subttl  Cursor Exclusion
        page
; - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - ;
;       Cursor Exclusion
;
;       If we are copying pixels *from* the display, then the cursor
;       must be excluded.  If the destination is the display, this
;	will happen in our final call to BitBlt instead.
;
; - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - ;

ifdef   EXCLUSION
        mov     al,gl_flag0
        and     al,F0_SRC_IS_DEV        ;Are we copying from memory bitmap?
        jz      cursor_exclusion_end    ;  Yes, no exclusion needed

        mov     cx,SrcX                 ;Set source org
        mov     dx,SrcY
        mov     si,SrcXE
        mov     di,SrcYE

	; exclude fractional pixels also
	cmp	SrcXE_frac,1		;Set CF iff SrcXE_frac == 0
	cmc				;Complement CF
	adc	si,0			;Increment SI iff SrcXE_frac != 0
	cmp	SrcYE_frac,1
	cmc
	adc	di,0

        add     si,cx                   ;Set right
        add     di,dx                   ;Set bottom

cursor_exclusion_do_it:
        dec     si                      ;Make the extents inclusive of the
        dec     di                      ;  last point

        call    exclude                 ;Exclude the area from the screen

endif   ;EXCLUSION

cursor_exclusion_end:

; - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - ;
;
;   setup the palette translation table
;
; - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - ;
if 0	;def   PALETTES
        cmp     local_palette_flag,0ffh ; need to xlat the palette?
        jne     stretch_init_no_xlat    ;   nope

        mov     ds,[_cstods]
        assumes ds,Data                 ; GDI's xlat table is in our data seg

        lea     si,PaletteIndexTable    ;   yep, use dev->mem8 xlat direction
        mov     al,gl_flag0
        test    al,F0_SRC_IS_DEV
        jnz     @f
        lea     si,PaletteTranslationTable ; oh, it's mem8->dev xlat direction
@@:     lea     di,PalXlatTbl
        smov    es,ss                   ; es:di -> local copy of xlat table
        mov     cx,128
        rep     movsw
        assumes ds,nothing
        errn$   stretch_init_xlat

stretch_init_xlat:
        or      gl_flag0,F0_XLAT

stretch_init_no_xlat:

endif   ;PALETTES

stretch_init_done_xlat:

; - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - ;
;
;  Setup copy_scan and other function pointers
;
; - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - ;
        xor     bx,bx                   ; build read_scanIndex in bl
	cmp	DstXSrc_int,1
	sbb	dl,dl			; DL := FFh if narrower
        and     dl,CP_NARROW

	mov	bl,gl_flag0
        and     bl,CP_1_1+CP_MIRROR
	or	bl,dl
	mov	ax,copy_scan_functions[bx]
        mov     copy_scan,ax

	mov	bl,gl_flag0
        and     bl,CP_DEV
        shl     bl,1			; decreasing is not a thing for now...
	mov	ax,next_src_scan_functions[bx]
        mov     next_src_scan,ax

	mov	cl,bl
	shl	cl,2			; CP_DEV into bit 3
	mov	bl,bptr [pxbytes]
	dec	bl
	shl	bl,1			; index into stos_pixel_functions
	mov	ax,stos_pixel_functions[bx]
	mov	dx,rep_stos_pixel_functions[bx]
	mov	si,rep_stos_reverse_functions[bx]
	mov	stos_pixel,ax
	mov	rep_stos_pixel,dx
	mov	rep_stos_pixel_reverse,si

	or	bl,cl			; index into lods_pixel_functions
	mov	ax,lods_pixel_functions[bx]
	mov	lods_pixel,ax

	xor	bl,bl			; decreasing is not a thing for now...
	mov	ax,next_int_scan_functions[bx]
        mov     next_int_scan,ax

; - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - ;
;
;  Set up the initial source and dest pointers
;
; - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - ;
	; initial dest ptr is at zero (the beginning of the int bitmap!)
	xor	ax,ax
	mov	bx,ax
IF	0
        cmp     gl_direction,INCREASING
ENDIF
	test	gl_flag0,F0_YMIRROR
        je      @f
        add     ax, DstYE
        dec     ax
@@:
        lea     si,bmInt
        call    map_address
        mov     di,ax
        mov     es,dx
	mov	dst_bank,bl

        mov     bx,SrcX
        mov     ax,SrcY
IF	0
        cmp     gl_direction,INCREASING
        je      @f
        add     ax,SrcYE
        dec     ax
@@:
ENDIF
        lea     si,bmSrc
        call    map_address
        mov     si,ax
	mov	ds,dx
	mov	src_bank,bl

stretch_init_success:
        clc
        ret

stretch_init ENDP

;--------------------------Public-Routine-------------------------------;
; map_address
;
;   Convert X,Y coordinate to initial pointer.
;
; Entry:
;       AX = Y
;       BX = X
;       SS:SI -> local BITMAP structure
; Return:
;       DX:(E)AX points to (x,y)
;	BL  is bank for device
; Error Returns:
;       none
; Registers Preserved:
;       none
; Registers Destroyed:
;       AX,BX,CX,DX,DS,ES,SI,DI,FLAGS
; Calls:
;       None
; History:
;       Wed May 30 1990 -by- ToddLa
;-----------------------------------------------------------------------;

map_address     proc    near

	xchg	ax,bx
	mul	[pxbytes]		; convert X from pixels to bytes
	xchg	ax,bx

        add     bx,ss:[si].bmBits.off   ; bias X cord
        mov     cx,ss:[si].bmType       ; is it a bitmap?
        jcxz    map_memory

;- - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -;
;  the physical DEVICE
;- - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -;
map_device:
        mul     ss:[si].bmWidthBytes
        add     ax,bx
        adc     dl,dh
	mov	bl,dl

        SET_BANK

        mov     dx,ss:[si].bmBits.sel
        ret

;- - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -;
;  MEMORY BITMAP
;- - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -;
map_memory:
        xor     dx,dx
        div     ss:[si].bmScanSegment       ; DX = new Y, AX = segment number

        mov     cx,__AHSHIFT
        shl     ax,cl
        add     ax,ss:[si].bmBits.sel

        mov     cx,ax                       ; save segment
        mov     ax,dx                       ; AX = new Y

        mul     ss:[si].bmWidthBytes        ; AX  = Y*WidthBytes
        add     ax,bx                       ; AX += X
        mov     dx,cx                       ; get segment number.
        ret

map_address     endp

;--------------------------Public-Routine------------------------------;
; lods_colour
;
;   Read one pixel of colour into DX:AX
;
; Entry:
;	DS:SI --> colour source
; Returns:
;       DX:AX	= physical colour
; Error Returns:
;       None
; Registers Preserved:
;       ES,DS,BP,BX,DX,SI
; Registers Destroyed:
;       AX,CX,DI,FLAGS
; Calls:
;       None
; History:
;       See Git.
;
;-----------------------------------------------------------------------;
;
;
;------------------------------Pseudo-Code------------------------------;
; {
; }
;-----------------------------------------------------------------------;
;
        assumes ds,nothing
        assumes es,nothing

lods_colour1	proc near
	lodsb
	xor	ah,ah
	cwd
	ret
lods_colour1	endp

lods_colour2	proc near
	lodsw
	xor	dx,dx
	ret
lods_colour2	endp

lods_colour3_dev proc near
	cmp	si,-3
	jb	lods_colour3
	push	bx
	call	lods_colour1_dev
	mov	bl,al
	call	lods_colour1_dev
	mov	bh,al
	call	lods_colour1_dev
	mov	dx,ax
	mov	ax,bx
	pop	bx
	ret
lods_colour3_dev endp

lods_colour3	proc near
	lodsw
	mov	dx,ax
	lodsb
	xchg	ax,dx
	xor	dh,dh
	ret
lods_colour3	endp

lods_colour4_dev proc near
	cmp	si,-4
	jb	lods_colour4
	lodsw
	push	ax
	lodsw
	inc	src_bank
	mov	dl,src_bank
	SET_BANK
	mov	dx,ax
	pop	ax
	ret
lods_colour4_dev endp

lods_colour4	proc near
	lodsw
	mov	dx,ax
	lodsw
	xchg	ax,dx
	ret
lods_colour4	endp

lods_colour1_dev proc near
	lodsb
	xor	ah,ah
	test	si,si
	jnz	@F
	inc	src_bank
	mov	dl,src_bank
	SET_BANK
@@:	cwd
	ret
lods_colour1_dev endp

lods_colour2_dev proc near
	lodsw
	test	si,si
	jnz	@F
	inc	src_bank
	mov	dl,src_bank
	SET_BANK
@@:	xor	dx,dx
	ret
lods_colour2_dev endp

;--------------------------Public-Routine------------------------------;
; stos_colour
;
;   Write one pixel of colour in DX:AX
;
; Entry:
;       DX:AX	= physical colour
;	ES:DI --> colour destination
; Returns:
;	ES:DI --> next pixel
; Error Returns:
;       None
; Registers Preserved:
;       ES,DS,BP,BX,DX,SI
; Registers Destroyed:
;       AX,CX,DI,FLAGS
; Calls:
;       None
; History:
;       See Git.
;
;-----------------------------------------------------------------------;
;
;
;------------------------------Pseudo-Code------------------------------;
; {
; }
;-----------------------------------------------------------------------;
;
        assumes ds,nothing
        assumes es,nothing

stos_colour1	proc near
	stosb
	ret
stos_colour1	endp

stos_colour2	proc near
	stosw
	ret
stos_colour2	endp

stos_colour3	proc near
	stosw
	mov	al,dl
	stosb
	ret
stos_colour3	endp

stos_colour4	proc near
	stosw
	mov	ax,dx
	stosw
	ret
stos_colour4	endp

;--------------------------Public-Routine------------------------------;
; rep_stos_colour
;
;   Write CX pixels of colour in DX:AX
;
; Entry:
;       DX:AX	= physical colour
;	CX	= number of desired pixels
;	ES:DI --> colour pattern destination (64*bpp bytes)
; Returns:
;       None
; Error Returns:
;       None
; Registers Preserved:
;       ES,DS,BP,BX,DX,SI
; Registers Destroyed:
;       AX,CX,DI,FLAGS
; Calls:
;       None
; History:
;       See Git.
;
;-----------------------------------------------------------------------;
;
;
;------------------------------Pseudo-Code------------------------------;
; {
; }
;-----------------------------------------------------------------------;
;
        assumes ds,nothing
        assumes es,nothing

rep_stos_colour1	proc near
	mov	ah,al
	shr	cx,1
	rep	stosw
	jnc	@F
	stosb
@@:	ret
rep_stos_colour1	endp

rep_stos_colour2	proc near
	; no need to check alignment because a 16-bit bitmap
	; will always have pixels on 16-bit boundaries
	rep	stosw
@@:	ret
rep_stos_colour2	endp

rep_stos_colour3	proc near
	jcxz	@B	; go back to the ret above
@@:	stosw
	xchg	al,dl
	stosb
	xchg	al,dl
	loop	@B
@@:	ret
rep_stos_colour3	endp

rep_stos_colour4	proc near
	jcxz	@B	; go back to the ret above
@@:	stosw
	xchg	ax,dx
	stosw
	xchg	ax,dx
	loop	@B
@@:	ret
rep_stos_colour4	endp

rep_stos_colour1_rev	proc near
	std
	rep	stosb
	cld
	ret
rep_stos_colour1_rev	endp

rep_stos_colour2_rev	proc near
	; no need to check alignment because a 16-bit bitmap
	; will always have pixels on 16-bit boundaries
	std
	rep	stosw
	cld
@@:	ret
rep_stos_colour2_rev	endp

rep_stos_colour3_rev	proc near
	jcxz	@B	; go back to the ret above
@@:	stosw
	xchg	al,dl
	stosb
	xchg	al,dl
	sub	di,6	; no clean way to do this with direction flag!
	loop	@B
@@:	ret
rep_stos_colour3_rev	endp

rep_stos_colour4_rev	proc near
	jcxz	@B	; go back to the ret above
@@:	stosw
	xchg	ax,dx
	stosw
	xchg	ax,dx
	sub	di,8	; no clean way to do this with direction flag!
	loop	@B
@@:	ret
rep_stos_colour4_rev	endp

sEnd    Code

end
