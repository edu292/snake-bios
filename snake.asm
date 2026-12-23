[bits 16]
[org 0x7C00]

; --- Memory Map (RAM) ---
food_x              equ 0x7E00  ; 1 byte
food_y              equ 0x7E01  ; 1 byte
dir                 equ 0x7E02  ; 1 byte: Current direction (0=U, 1=R, 2=D, 3=L)
snake_len           equ 0x7E03  ; 2 bytes: Byte length of snake (2 bytes per segment)
snake               equ 0x7E05  ; Interleaved (x, y) word pairs; [0] = head

; --- BIOS Interrupt Codes ---
INT_VIDEO           equ 0x10
INT_SYSTEM          equ 0x15
INT_KEYBOARD        equ 0x16
INT_TIMER           equ 0x1A

; --- BIOS Function Codes (AH) ---
VIDEO_SET_MODE      equ 0x00    ; INT 10h: AL = video mode
VIDEO_SET_CURSOR    equ 0x02    ; INT 10h: BH = page, DH = row, DL = col
VIDEO_TELETYPE      equ 0x0E    ; INT 10h: AL = ASCII char, BL = color

SYS_WAIT            equ 0x86    ; INT 15h: CX:DX = microseconds to wait

KBD_READ_KEY        equ 0x00    ; INT 16h: blocks; returns ASCII in AL
KBD_PEEK_KEY        equ 0x01    ; INT 16h: ZF=1 if no key in buffer

TMR_GET_TICKS       equ 0x00    ; INT 1Ah: returns ticks since midnight in CX:DX

; --- Video & VGA Constants ---
VGA_SEG             equ 0xA000
VGA_MODE_13H        equ 0x13    ; 320x200x256
SCREEN_W            equ 320
SCREEN_WORDS        equ 32000   ; 320 * 200 / 2

; --- Palette Indices (Default VGA Mode 13h Palette) ---
COL_BG_DARK         equ 16      ; Dark black
COL_BG_LIGHT        equ 17      ; Lighter black (16 + 1)
COL_HEAD            equ 10      ; Lime
COL_BODY            equ 2       ; Emerald (10 - 8)
COL_FOOD            equ 12      ; Red
COL_TEXT            equ 15      ; White

; --- Grid & Sprite Constants ---
TILE_SIZE           equ 8
SPRITE_SIZE         equ 6
SPRITE_OFFSET       equ (SCREEN_W + 1)          ; 1px down, 1px right (321)
ROW_STRIDE          equ (SCREEN_W * TILE_SIZE)  ; 2560 bytes per grid row

GRID_COLS           equ 40                      ; X: 0..39
GRID_ROWS           equ 25                      ; Y: 0..24

; --- Snake & Gameplay Constants ---
INIT_SEGS           equ 3
SEG_SIZE            equ 2
INIT_LEN_BYTES      equ (INIT_SEGS * SEG_SIZE)  ; 6
INIT_HEAD_X         equ 20
INIT_HEAD_Y         equ 12
INIT_HEAD_POS       equ ((INIT_HEAD_Y << 8) | INIT_HEAD_X) ; 0x0C14

DIR_UP              equ 0
DIR_RIGHT           equ 1
DIR_DOWN            equ 2
DIR_LEFT            equ 3
DIR_COUNT           equ 4
DIR_OPPOSITE        equ 2       ; dir1 ^ dir2 == 2 means 180-degree reversal

; --- Hardware & Sound Constants ---
PIT_CMD_PORT        equ 0x43
PIT_CH2_PORT        equ 0x42
PIT_SQUARE_WAVE     equ 0xB6
SPK_PORT            equ 0x61
SPK_ENABLE_MASK     equ 0x03
SPK_MUTE_MASK       equ 0xFC
TONE_FOOD           equ 1800    ; ~663 Hz chirp
TONE_DIE            equ 4000    ; ~298 Hz buzz
DELAY_HI            equ 2       ; High word (CX) of microsecond wait (~131ms base)
SPEED_SHIFT         equ 10      ; 2^10 = 1024 us faster per byte (~2ms/food)
MAX_SPEED_BONUS     equ 50      ; Cap speedup at 22 foods (~145 ms min delay)

; --- Misc & Boot Constants ---
ASCII_ZERO          equ '0'
BOOT_SIG            equ 0xAA55
BOOT_PAD_LIMIT      equ 510

; =============================================================================
; Entry Point & Initialization
; =============================================================================
start:
    xor ax, ax                  ; AX = 0 (also sets AH = VIDEO_SET_MODE)
    mov ds, ax
    mov al, VGA_MODE_13H
    int INT_VIDEO
    push VGA_SEG
    pop es

init:
    mov al, COL_BG_DARK
    call cls

    ; Draw alternating checkerboard grid (X: 0..39, Y: 0..24)
    mov dl, COL_BG_LIGHT
    xor ah, ah
.grid_y:
    mov al, ah
    not al                      ; Flip parity so odd (X + Y) tiles get COL_BG_LIGHT
    and al, 1
.grid_x:
    call rect8
    add al, 2
    cmp al, GRID_COLS
    jb .grid_x
    inc ah
    cmp ah, GRID_ROWS
    jb .grid_y

    ; Initialize snake at (INIT_HEAD_X, INIT_HEAD_Y) facing right
    mov word [snake_len], INIT_LEN_BYTES
    mov byte [dir], DIR_RIGHT
    xor si, si
    mov ax, INIT_HEAD_POS
    mov cx, INIT_SEGS
.init_snake:
    mov [snake + si], ax
    dec al
    inc si
    inc si
    loop .init_snake

    call spawn_food
    call show_score

; =============================================================================
; Main Game Loop
; =============================================================================
loop:
    ; Non-blocking WASD input
    mov ah, KBD_PEEK_KEY
    int INT_KEYBOARD
    jz .no_key
    mov ah, KBD_READ_KEY
    int INT_KEYBOARD

    mov si, keys
    mov cx, DIR_COUNT
.key_loop:
    cmp al, [si]
    jne .key_next
    mov bh, DIR_COUNT
    sub bh, cl                  ; Convert loop count to direction (0..3)
    mov bl, bh
    xor bl, [dir]
    cmp bl, DIR_OPPOSITE        ; Ignore 180-degree reversal
    je .no_key
    mov [dir], bh
    jmp .no_key
.key_next:
    inc si
    loop .key_loop

.no_key:
    ; 1. Compute new head position into CL/CH before shifting
    mov bl, [dir]
    xor bh, bh
    mov cx, [snake]
    add ch, [d_tbl + bx]        ; dy
    add cl, [d_tbl + bx + 1]    ; dx

    ; 2. Wall collision (underflow wraps to 0xFF, caught by jae)
    cmp cl, GRID_COLS
    jae die
    cmp ch, GRID_ROWS
    jae die

    ; 3. Check food eat vs. erase old tail before shift overwrites it
    cmp cx, [food_x]
    jne .no_food
    push cx
    add word [snake_len], SEG_SIZE
    mov ax, TONE_FOOD
    call beep_start             ; Non-blocking: plays during frame delay below
    call spawn_food
    call show_score
    pop cx
    jmp .shift_prep

.no_food:
    mov bx, [snake_len]
    dec bx
    dec bx
    mov ax, [snake + bx]
    mov dl, al
    add dl, ah
    and dl, 1
    add dl, COL_BG_DARK         ; Restore checkerboard color (16 or 17)
    call rect8

.shift_prep:
    ; 4. Single loop: shift body, check self-collision, and verify food isn't on body
    mov si, [snake_len]
    dec si
    dec si
.shift:
    mov ax, [snake + si - SEG_SIZE]
    mov [snake + si], ax
    cmp ax, cx                  ; New head hits body segment?
    je die
    cmp ax, [food_x]            ; Food landed on this body segment?
    jne .food_ok
    call spawn_food             ; Re-roll using current snake state
    mov si, [snake_len]         ; Restart scan from tail to check all segments
.food_ok:
    dec si
    dec si
    jnz .shift

    ; 5. Store new head
    mov [snake], cx

.draw:
    mov ax, [snake]
    mov dl, COL_HEAD
    call rect6
    mov ax, [snake + SEG_SIZE]
    mov dl, COL_BODY
    call rect6
    mov ax, [food_x]
    mov dl, COL_FOOD
    call rect6

    ; Delay decreases as snake grows (~190 ms down to ~145 ms)
    mov cx, DELAY_HI
    mov dx, [snake_len]
    cmp dl, MAX_SPEED_BONUS
    jbe .calc_delay
    mov dl, MAX_SPEED_BONUS
.calc_delay:
    shl dx, SPEED_SHIFT
    not dx
    mov ah, SYS_WAIT
    int INT_SYSTEM

    call beep_stop              ; Mute food chirp (no-op if speaker was off)
    jmp loop

; =============================================================================
; Death Handler
; =============================================================================
die:
    mov al, COL_FOOD            ; Crimson flash
    call cls
    mov ax, TONE_DIE
    call beep_start
    mov cx, DELAY_HI
    xor dx, dx
    mov ah, SYS_WAIT
    int INT_SYSTEM
    call beep_stop
    mov ah, KBD_READ_KEY        ; Wait for any keypress to restart
    int INT_KEYBOARD
    jmp init

; =============================================================================
; Subroutines
; =============================================================================

; Fill entire VGA framebuffer with palette color in AL
cls:
    xor di, di
    mov cx, SCREEN_WORDS
    mov ah, al
    rep stosw
    ret

; Start PC speaker tone (AX = PIT divisor, ~1193180 / Hz)
beep_start:
    push ax
    mov al, PIT_SQUARE_WAVE
    out PIT_CMD_PORT, al
    pop ax
    out PIT_CH2_PORT, al        ; Low byte
    mov al, ah
    out PIT_CH2_PORT, al        ; High byte
    in al, SPK_PORT
    or al, SPK_ENABLE_MASK
    out SPK_PORT, al
    ret

; Mute PC speaker
beep_stop:
    in al, SPK_PORT
    and al, SPK_MUTE_MASK
    out SPK_PORT, al
    ret

; Draw 6x6 beveled sprite at grid (AL, AH) with color DL
rect6:
    mov bl, SPRITE_SIZE
    mov si, SPRITE_OFFSET
    jmp rect

; Draw 8x8 solid tile at grid (AL, AH) with color DL
rect8:
    mov bl, TILE_SIZE
    xor si, si
rect:
    pusha
    xor bh, bh
    mov cl, ah
    xor ch, ch
    imul di, cx, ROW_STRIDE
    mov cl, al
    shl cx, 3                   ; Multiply X by TILE_SIZE (8)
    add di, cx
    add di, si
    mov al, dl
    mov dx, SCREEN_W
    sub dx, bx
    mov cx, bx
.row:
    push cx
    mov cx, bx
    rep stosb
    add di, dx
    pop cx
    loop .row
    popa
    ret

; Spawn food mixing snake state into timer tick so same-frame retries differ
spawn_food:
    pusha
    mov ah, TMR_GET_TICKS
    int INT_TIMER
    add dx, [food_x]            ; Mix previous food coord (x, y)
    add dx, [snake_len]         ; Mix current length
    xor dx, [snake]             ; Mix current head coord (x, y)
    mov ax, dx
    xor dx, dx
    mov bx, GRID_COLS
    div bx
    mov [food_x], dl            ; X: 0..39

    xor dx, dx
    mov bx, GRID_ROWS
    div bx
    mov [food_y], dl            ; Y: 0..24
    popa
    ret

show_score:
    mov ah, VIDEO_SET_CURSOR
    xor bx, bx                  ; BH = page 0
    xor dx, dx                  ; DH = row 0, DL = col 0
    int INT_VIDEO

    mov ax, [snake_len]
    sub ax, INIT_LEN_BYTES
    shr ax, 1
    xor cx, cx
    mov bx, 10
.div_loop:
    xor dx, dx
    div bx
    push dx
    inc cx
    test ax, ax
    jnz .div_loop

    mov bx, COL_TEXT
.print_loop:
    pop ax
    add al, ASCII_ZERO
    mov ah, VIDEO_TELETYPE
    int INT_VIDEO
    loop .print_loop
    ret

; =============================================================================
; Data Tables
; =============================================================================
keys  db 'w', 'd', 's', 'a'
d_tbl db -1, 0, 1, 0, -1        ; [bx] = dy, [bx+1] = dx (0=U, 1=R, 2=D, 3=L)

times BOOT_PAD_LIMIT - ($ - $$) db 0
dw BOOT_SIG
