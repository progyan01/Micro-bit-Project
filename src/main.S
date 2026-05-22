.syntax unified
.cpu cortex-m4
.thumb

.global main
.global TIMER0_IRQHandler

.type main, %function
.type TIMER0_IRQHandler, %function

@ Memory-Mapped I/O
.equ GPIO_P0_BASE,      0x50000000
.equ GPIO_P1_BASE,      0x50000300
.equ OUTSET,            0x508
.equ OUTCLR,            0x50C
.equ IN,                0x510
.equ DIRSET,            0x518

@ Timer0 & NVIC
.equ TIMER0_BASE,       0x40008000
.equ TIMER_TASKS_START, 0x000
.equ TIMER_TASKS_CLEAR, 0x00C
.equ TIMER_EVENTS_CMP0, 0x140
.equ TIMER_SHORTS,      0x200
.equ TIMER_INTENSET,    0x304
.equ TIMER_MODE,        0x504
.equ TIMER_BITMODE,     0x508
.equ TIMER_PRESCALER,   0x510
.equ TIMER_CC0,         0x540
.equ NVIC_ISER0,        0xE000E100
.equ TIMER0_IRQ,        8

@ Pin Definitions
.equ BTN_A, 14
.equ BTN_B, 23

@ Rows (Active HIGH)
.equ ROW0, (1<<21)
.equ ROW1, (1<<22)
.equ ROW2, (1<<15)
.equ ROW3, (1<<24)
.equ ROW4, (1<<19)
.equ ROW_ALL, (ROW0 | ROW1 | ROW2 | ROW3 | ROW4)

@ Cols (Active LOW)
.equ COL0, (1<<28)
.equ COL1, (1<<11)
.equ COL2, (1<<31)
.equ COL4, (1<<30)
.equ COL_P0_ALL, (COL0 | COL1 | COL2 | COL4)
.equ COL3, (1<<5)   @ On P1

@ Registers:
@ r4 = Paddle X
@ r5 = Asteroid X
@ r6 = Asteroid Y
@ r7 = Previous Button State (Edge Detection)
@ r8 = Refresh loop counter
@ r9 = Current Timer Period (Difficulty)
@ r10 = Flash counter (game over)

.align 2                @ Ensure 4-byte alignment for hardware safety
.bss
tick_flag:  .space 4
rng_seed:   .space 4    @ Seed for our LCG random number generator

.text                   @ Executable code and LUTs mapped directly to flash

.align 2
row_lut:
    .word (1<<21)   @ ROW0
    .word (1<<22)   @ ROW1
    .word (1<<15)   @ ROW2
    .word (1<<24)   @ ROW3
    .word (1<<19)   @ ROW4

col_lut:
    .word (1<<28)   @ COL0 (P0)
    .word (1<<11)   @ COL1 (P0)
    .word (1<<31)   @ COL2 (P0)
    .word (1<<5)    @ COL3 (P1)
    .word (1<<30)   @ COL4 (P0)

TIMER0_IRQHandler:
    @ Acknowledge interrupt so it doesn't loop forever
    ldr r0, =TIMER0_BASE
    mov r1, #0
    str r1, [r0, #TIMER_EVENTS_CMP0]

    ldr r0, =tick_flag
    mov r1, #1
    str r1, [r0]

    @ Ensure the clear reaches peripheral before exception return
    dsb
    isb

    bx lr

main:
    @ Connect Button input buffers AND enable internal pull-ups (12 = 0x0C)
    ldr r0, =0x50000738         @ PIN_CNF[14] (Button A)
    mov r1, #12                 @ Connect input buffer & Pull-Up
    str r1, [r0]
    ldr r0, =0x5000075C         @ PIN_CNF[23] (Button B)
    str r1, [r0]

    @ Set rows and cols as outputs
    ldr r0, =GPIO_P0_BASE
    ldr r1, =(ROW_ALL | COL_P0_ALL)
    str r1, [r0, #DIRSET]

    ldr r0, =GPIO_P1_BASE
    mov r1, #COL3
    str r1, [r0, #DIRSET]

    bl leds_off

    @ Seed RNG with human reaction time
    ldr r0, =GPIO_P0_BASE
    mov r2, #0                  @ Entropy counter
seed_loop:
    add r2, r2, #1
    ldr r1, [r0, #IN]
    tst r1, #(1 << BTN_A)       @ Is A pressed? (0 = yes)
    beq seed_done
    tst r1, #(1 << BTN_B)       @ Is B pressed?
    beq seed_done
    b seed_loop
seed_done:
    ldr r0, =rng_seed
    str r2, [r0]                @ Save human-generated seed

    @ Wait for release so we don't immediately move paddle on spawn
wait_release:
    ldr r0, =GPIO_P0_BASE
    ldr r1, [r0, #IN]
    tst r1, #(1 << BTN_A)
    beq wait_release
    tst r1, #(1 << BTN_B)
    beq wait_release

    @ Configure Timer0 (31.25 kHz clock, fires every 0.5s initially)
    ldr r0, =TIMER0_BASE
    mov r1, #0
    str r1, [r0, #TIMER_MODE]
    mov r1, #3
    str r1, [r0, #TIMER_BITMODE]
    mov r1, #9
    str r1, [r0, #TIMER_PRESCALER]
    ldr r1, =15625
    str r1, [r0, #TIMER_CC0]
    mov r1, #(1<<0)
    str r1, [r0, #TIMER_SHORTS]
    mov r1, #(1<<16)
    str r1, [r0, #TIMER_INTENSET]

    @ Enable Timer0 interrupt in NVIC
    ldr r0, =NVIC_ISER0
    mov r1, #(1 << TIMER0_IRQ)
    str r1, [r0]

    @ Start timer & enable global interrupts
    ldr r0, =TIMER0_BASE
    mov r1, #1
    str r1, [r0, #TIMER_TASKS_CLEAR]   @ Reset counter to 0
    str r1, [r0, #TIMER_TASKS_START]   @ Then start
    cpsie i

    @ Init game variables
    mov r4, #1          @ Paddle X
    mov r5, #0          @ Asteroid X (start away from paddle)
    mov r6, #0          @ Asteroid Y
    ldr r9, =15625      @ Difficulty
    
    @ Init button state for edge detection
    ldr r0, =GPIO_P0_BASE
    ldr r7, [r0, #IN]
    bl leds_off 

    @ Clear any tick that fired during setup
    ldr r0, =tick_flag
    mov r1, #0
    str r1, [r0]        @ ADD THIS

game_loop:
    @ Refresh display ~50 times before handling input (brightness fix)
    mov r8, #50
    refresh_loop:
        mov r0, r5
        mov r1, r6
        bl draw_pixel       @ Asteroid

        mov r0, r4
        mov r1, #4
        bl draw_pixel       @ Paddle left

        add r0, r4, #1
        mov r1, #4
        bl draw_pixel       @ Paddle right

        subs r8, r8, #1
        bne refresh_loop

    @ Non-blocking input handling (Edge detection)
    ldr r0, =GPIO_P0_BASE
    ldr r1, [r0, #IN]

    @ Button A
    tst r1, #(1 << BTN_A)       
    bne check_btn_b           
    tst r7, #(1 << BTN_A)      
    beq check_btn_b            
    cmp r4, #0
    beq check_btn_b
    sub r4, r4, #1             

check_btn_b:
    tst r1, #(1 << BTN_B)       
    bne end_input
    tst r7, #(1 << BTN_B)       
    beq end_input               
    cmp r4, #3
    beq end_input
    add r4, r4, #1              @ Move right

end_input:
    mov r7, r1                  @ Save button state for next frame

    @ Physics update (safely handle tick flag to avoid race condition)
    cpsid i                     @ Disable interrupts
    ldr r0, =tick_flag
    ldr r1, [r0]
    cmp r1, #0
    beq skip_physics

    mov r1, #0
    str r1, [r0]                @ Clear tick flag safely
    cpsie i                     @ Re-enable interrupts

    add r6, r6, #1              @ Drop asteroid
    cmp r6, #4
    blt game_loop

    @ Collision check
    cmp r5, r4
    beq game_over
    add r2, r4, #1
    cmp r5, r2
    beq game_over

    @ Dodge successful! Reset asteroid and speed up
    mov r6, #0
    
    @ Rejection sampling RNG (LCG algorithm)
    ldr r0, =rng_seed
roll_rng:
    ldr r2, [r0]
    ldr r3, =1664525            @ LCG Multiplier
    mul r2, r2, r3
    ldr r3, =1013904223         @ LCG Increment
    add r2, r2, r3
    str r2, [r0]                @ Save new seed

    lsr r5, r2, #29             @ Get top 3 bits (0 to 7)
    cmp r5, #5
    bge roll_rng                @ If 5, 6, or 7, roll again to prevent bias!

    @ Speed up game (~12%)
    lsr r2, r9, #3
    sub r9, r9, r2
    ldr r2, =3000               @ Speed cap (hardest difficulty)
    cmp r9, r2
    bge apply_speed
    ldr r9, =3000

apply_speed:
    ldr r0, =TIMER0_BASE
    str r9, [r0, #TIMER_CC0]

    b game_loop

skip_physics:
    cpsie i                     @ Re-enable interrupts if we skipped
    b game_loop

game_over:
    cpsid i                     @ Stop the game timer
    mov r10, #5                 @ 5 flashes
flash_loop:
    @ Since turning all 25 LEDs on statically draws too much current and crashes the board, 
    @ we multiplex a "flash" by drawing the paddle and asteroid repeatedly for a while.
    ldr r8, =500
safe_flash:
    mov r0, r5
    mov r1, r6
    bl draw_pixel       @ Asteroid
    
    mov r0, r4
    mov r1, #4
    bl draw_pixel       @ Paddle left
    
    add r0, r4, #1
    mov r1, #4
    bl draw_pixel       @ Paddle right

    subs r8, r8, #1
    bne safe_flash

    @ Then a short pause with LEDs off
    bl leds_off
    bl flash_delay
    subs r10, r10, #1
    bne flash_loop

freeze:
    bl leds_off
    wfi
    b freeze

@ Subroutines

@ Lights one LED at (r0=col, r1=row)
draw_pixel:
    push {r4, r5, lr}

    @ Load row mask from LUT
    ldr r3, =row_lut
    ldr r3, [r3, r1, lsl #2]    @ r3 = row_lut[r1]

    @ Load col mask from LUT
    ldr r4, =col_lut
    ldr r2, [r4, r0, lsl #2]    @ r2 = col_lut[r0]

    @ COL3 is on P1, everything else on P0
    cmp r0, #3
    ite eq
    ldreq r4, =GPIO_P1_BASE
    ldrne r4, =GPIO_P0_BASE

    @ Turn LED ON (col LOW, row HIGH)
    str r2, [r4, #OUTCLR]
    ldr r5, =GPIO_P0_BASE
    str r3, [r5, #OUTSET]

    bl render_delay

    @ Turn LED OFF (col HIGH, row LOW)
    str r2, [r4, #OUTSET]
    str r3, [r5, #OUTCLR]

    pop {r4, r5, pc}

leds_all_on:
    push {lr}
    ldr r0, =GPIO_P0_BASE
    ldr r1, =ROW_ALL
    str r1, [r0, #OUTSET]
    ldr r1, =COL_P0_ALL
    str r1, [r0, #OUTCLR]
    ldr r0, =GPIO_P1_BASE
    mov r1, #COL3
    str r1, [r0, #OUTCLR]
    pop {pc}

leds_off:
    push {lr}
    ldr r0, =GPIO_P0_BASE
    ldr r1, =COL_P0_ALL
    str r1, [r0, #OUTSET]
    ldr r1, =ROW_ALL
    str r1, [r0, #OUTCLR]
    ldr r0, =GPIO_P1_BASE
    mov r1, #COL3
    str r1, [r0, #OUTSET]
    pop {pc}

@ Tiny delay to let the LED glow register visually
render_delay:
    ldr r12, =0xFFF
rd_loop:
    subs r12, r12, #1
    bne rd_loop
    bx lr

@ Pause for game over flash
flash_delay:
    ldr r2, =0x1FFFFF
fl_loop:
    subs r2, r2, #1
    bne fl_loop
    bx lr