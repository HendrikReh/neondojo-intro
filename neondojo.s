// NeonDojo — 64 KiB intro for Apple Silicon, macOS 14+
// All assets are procedural. The only direct dependencies are the macOS
// presentation frameworks and the Objective-C runtime (see build.sh).

// Render at two samples per design point on each axis. Loop bounds are
// pixels. SCVTF with one fractional bit maps pixels to design coordinates.
.equ SCALE,            2
.equ WIDTH,            640 * SCALE
.equ HEIGHT,           360 * SCALE
.equ PIXELS,           WIDTH * HEIGHT
.equ FB_BYTES,         PIXELS * 4       // BGRA8
.equ PPM_BYTES,        PIXELS * 3       // RGB24, excluding header
.equ BW,               WIDTH / 4
.equ BH,               HEIGHT / 4
.equ STAR_COUNT,       256
.equ EMBER_COUNT,      96

.equ DURATION,         40               // seconds
.equ FPS,              60
.equ VERIFY_COUNT,     7
.equ TOTAL_FRAMES,     DURATION * FPS
.equ SAMPLE_RATE,      48000
.equ TOTAL_SAMPLES,    DURATION * SAMPLE_RATE
.equ SAMPLES_PER_FRAME, SAMPLE_RATE / FPS
.equ SAMPLES_PER_STEP, SAMPLE_RATE / 8   // 16th note at 120 BPM
.equ PCM_STRIDE,       4                 // signed 16-bit stereo
.equ PCM_BYTES,        TOTAL_SAMPLES * PCM_STRIDE
.equ AQ_BUF_BYTES,     4096 * PCM_STRIDE
.equ USEC_PER_SEC,     1000000

// Single zeroed arena. Keep the frequently accessed offsets within ADD's
// 12-bit page displacement. Only the PCM buffer needs a separate MOV.
.equ ARENA_SIZE,     0x02000000      // 32 MiB
.equ OFF_FB0,        0x000000
.equ OFF_FB1,        0x390000
.equ OFF_BLOOMA,     0x720000
.equ OFF_BLOOMB,     0x810000
.equ OFF_SINLUT,     0x900000        // 4096 floats
.equ OFF_DELAY,      0x910000        // 32768 stereo float pairs
.equ OFF_KICK,       0x950000        // one float per frame
.equ OFF_STARS,      0x960000        // four floats per star or ember
.equ OFF_STATE,      0x970000
.equ OFF_RIDGES,     0x971000        // two floats per pixel column
.equ OFF_HDR,        0x980000        // four floats per pixel
.equ OFF_PCM,        0x1800000

.if FB_BYTES > OFF_FB1 || OFF_FB1 + FB_BYTES > OFF_BLOOMA
.error "Framebuffers overlap"
.endif
.if OFF_BLOOMA + BW * BH * 16 > OFF_BLOOMB || OFF_BLOOMB + BW * BH * 16 > OFF_SINLUT
.error "Bloom buffers overlap"
.endif
.if OFF_HDR + PIXELS * 16 > OFF_PCM || OFF_PCM + PCM_BYTES > ARENA_SIZE
.error "HDR or PCM exceeds its allocation"
.endif

// State struct offsets (relative to x28 + OFF_STATE)
.equ ST_PCM_OFF,     0
.equ ST_AQ_REF,      8
.equ ST_AQ_BUFFER,   16              // out parameter while priming the queue
.equ ST_NS_APP,      24
.equ ST_NS_WIN,      32
.equ ST_CA_LAYER,    40
.equ ST_CG_CS,       48
.equ ST_NS_MODE,     56
.equ ST_SEL_NEXTEV,  64
.equ ST_SEL_SENDEV,  72
.equ ST_SEL_TYPE,    80
.equ ST_SEL_KEYCODE, 88
.equ ST_SEL_VISIBLE, 96
.equ ST_SEL_SETCONT, 104
.equ ST_CLS_CATX,    112
.equ ST_SEL_FLUSH,   120
.equ ST_FB_FLIP,     128
.equ ST_LARGE,       136             // --2x window in AppKit points

// Keep in the same order as options.
.equ MODE_LARGE,     1
.equ MODE_VERIFY,    2
.equ MODE_WAV,       3
.equ MODE_FRAMES,    4
.equ MODE_HELP,      5

// Darwin ARM64 BSD syscalls
.equ SYS_exit,       1
.equ SYS_write,      4
.equ SYS_open,       5
.equ SYS_close,      6
.equ SYS_select,     93
.equ SYS_mmap,       197

// Load an unsigned 32-bit constant, including values too large for mov.
.macro LOAD32 reg, value
    movz    \reg, #((\value) & 0xffff)
    movk    \reg, #((\value) >> 16), lsl #16
.endm

// Load a float or double from __TEXT,__const. Clobbers x17.
.macro LDF reg, sym
    adrp    x17, \sym@PAGE
    ldr     \reg, [x17, \sym@PAGEOFF]
.endm

.macro LEA reg, sym
    adrp    \reg, \sym@PAGE
    add     \reg, \reg, \sym@PAGEOFF
.endm

// ============================================================================
.section __TEXT,__text,regular,pure_instructions
.globl _main
.p2align 2

// ============================================================================
// ENTRY POINT: _main(x0 = argc, x1 = argv)
// ============================================================================
_main:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    // Modes are the one-based indices in options. No option plays normally.
    mov     w19, #0
    cmp     w0, #1
    b.eq    .Lallocate
    cmp     w0, #2
    b.ne    .Lusage
    ldr     x3, [x1, #8]
    LEA     x4, options
.Loption:
    add     w19, w19, #1
    mov     x5, x3
.Lcompare:
    ldrb    w6, [x4], #1
    ldrb    w7, [x5], #1
    cmp     w6, w7
    b.ne    .Lskip_option
    cbnz    w6, .Lcompare
    cmp     w19, #MODE_HELP
    b.ne    .Lallocate
    b       .Lusage
.Lskip_option:
    cbz     w6, .Lnext_option
    ldrb    w6, [x4], #1
    b       .Lskip_option
.Lnext_option:
    ldrb    w6, [x4]
    cbnz    w6, .Loption
    mov     w19, #0
.Lusage:
    mov     x0, #2
    LEA     x1, usage
    LEA     x2, usage_end
    sub     x2, x2, x1
    mov     x16, #SYS_write
    svc     #0x80
    cmp     w19, #MODE_HELP
    b.eq    .Lsuccess
    mov     x0, #2
    b       .Lexit

.Lallocate:
    // Allocate 32 MiB anonymous arena via raw BSD mmap syscall
    mov     x0, #0
    mov     x1, #ARENA_SIZE
    mov     x2, #3                  // PROT_READ | PROT_WRITE
    movz    x3, #0x1002             // MAP_PRIVATE | MAP_ANON
    mov     x4, #-1
    mov     x5, #0
    mov     x16, #SYS_mmap
    svc     #0x80
    b.cs    .Lfatal_exit
    mov     x28, x0                 // x28 = arena base forever

    // Build 4096-entry sine LUT & deterministic star/ember tables
    bl      init_sin_lut
    bl      init_stars

    // Synthesize the stereo soundtrack and kick envelope.
    mrs     x20, cntvct_el0
    bl      synth_render_all
    mrs     x0, cntvct_el0
    sub     x0, x0, x20             // synth ticks for run_verify_mode

    cmp     w19, #MODE_FRAMES
    b.eq    stream_frames
    cmp     w19, #MODE_WAV
    b.eq    .Lwav_only
    cmp     w19, #MODE_VERIFY
    b.ne    .Lplay
    bl      run_verify_mode
    b       .Lsuccess
.Lwav_only:
    bl      export_wav
    b       .Lsuccess
.Lplay:
    add     x1, x28, #OFF_STATE
    str     w19, [x1, #ST_LARGE]
    bl      mac_init_window
    bl      mac_init_audio
    bl      mac_run_loop
    bl      mac_stop_audio

.Lsuccess:
    mov     x0, #0
    b       .Lexit
.Lfatal_exit:
    mov     x0, #1
.Lexit:
    mov     x16, #SYS_exit
    svc     #0x80

// ============================================================================
// MATH PRIMITIVES (pure ARM64, zero libm)
// ============================================================================

// init_sin_lut: fills 4096 floats at (x28 + OFF_SINLUT) using a degree-7
// polynomial on [-pi/2, pi/2] folded across 4 quadrants.
.p2align 2
init_sin_lut:
    add     x0, x28, #OFF_SINLUT
    LDF     s16, k_tau_over_4096
    LDF     s17, k_pi
    LDF     s18, k_half_pi
    LDF     s19, k_sin_c3
    LDF     s20, k_sin_c5
    LDF     s21, k_sin_c7
    mov     w1, #0
.Llut_loop:
    scvtf   s0, w1
    fmul    s0, s0, s16              // angle in [0, 2pi)
    // Fold into [-pi, pi]
    fcmp    s0, s17
    b.le    1f
    fsub    s0, s0, s17
    fsub    s0, s0, s17
1:  // Fold into [-pi/2, pi/2]: if x > pi/2 -> pi - x; if x < -pi/2 -> -pi - x
    fcmp    s0, s18
    b.le    2f
    fsub    s0, s17, s0
    b       3f
2:  fneg    s1, s18
    fcmp    s0, s1
    b.ge    3f
    fneg    s1, s17
    fsub    s0, s1, s0
3:  // sin(x) ~= x * (1 + x^2 * (c3 + x^2 * (c5 + x^2 * c7)))
    fmul    s1, s0, s0              // x^2
    fmadd   s2, s1, s21, s20        // c5 + c7*x^2
    fmadd   s2, s1, s2, s19         // c3 + x^2*(...)
    fmov    s3, #1.0
    fmadd   s2, s1, s2, s3          // 1 + x^2*(...)
    fmul    s0, s0, s2
    str     s0, [x0, x1, lsl #2]
    add     w1, w1, #1
    cmp     w1, #4096
    b.lt    .Llut_loop
    ret

// All three entries return s0 and clobber s1..s4 and x15..x17.
// The phase entry takes cycles. The other two take radians.
.p2align 2
fast_cos:
    LDF     s1, k_half_pi
    fadd    s0, s0, s1
fast_sin:
    LDF     s1, k_4096_over_tau
    b       .Lsin_lookup
fast_sin_phase:
    LDF     s1, k_4096_f
.Lsin_lookup:
    fmul    s0, s0, s1
    frintm  s1, s0                  // floor(pos)
    fsub    s2, s0, s1              // frac in [0, 1)
    fcvtzs  w16, s1
    and     w16, w16, #4095
    add     w17, w16, #1
    and     w17, w17, #4095
    add     x15, x28, #OFF_SINLUT
    ldr     s3, [x15, x16, lsl #2]
    ldr     s4, [x15, x17, lsl #2]
    fsub    s4, s4, s3
    fmadd   s0, s2, s4, s3
    ret

// fast_exp: s0 = x -> s0 = exp(x), clamped safely for x < -80
// Clobbers: x16, x17, s1..s4
.p2align 2
fast_exp:
    LDF     s1, k_neg80
    fcmp    s0, s1
    b.lt    .Lexp_zero
    fmov    s1, #20.0
    fminnm  s0, s0, s1
    LDF     s1, k_log2e
    fmul    s0, s0, s1              // x * log2(e)
    frintm  s1, s0                  // n = floor
    fsub    s2, s0, s1              // f in [0, 1)
    fcvtzs  w16, s1
    add     w16, w16, #127
    lsl     w16, w16, #23
    fmov    s3, w16                 // 2^n
    LDF     s4, k_exp_c3
    LDF     s1, k_exp_c2
    fmadd   s4, s2, s4, s1
    LDF     s1, k_exp_c1
    fmadd   s4, s2, s4, s1
    fmov    s1, #1.0
    fmadd   s4, s2, s4, s1          // 2^f
    fmul    s0, s3, s4
    ret
.Lexp_zero:
    fmov    s0, wzr
    ret

// fast_atan2: s0 = y, s1 = x -> s0 = atan2(y, x) in [-pi, pi]
// Rational approximation accurate to <0.005 rad (ideal for tunnel polar coords)
// Clobbers: x17, s2..s7
.p2align 2
fast_atan2:
    fabs    s2, s0                  // |y|
    fabs    s3, s1                  // |x|
    fmaxnm  s4, s2, s3              // max(|x|,|y|)
    LDF     s5, k_eps
    fadd    s4, s4, s5
    fminnm  s5, s2, s3              // min(|x|,|y|)
    fdiv    s5, s5, s4              // a = min/max in [0, 1]
    fmul    s6, s5, s5              // a^2
    // atan(a) ~= a * (0.995354 - a^2 * (0.288679 - 0.079331 * a^2))
    LDF     s7, k_atan_c3
    LDF     s4, k_atan_c2
    fmsub   s4, s6, s7, s4          // c2 - c3*a^2
    LDF     s7, k_atan_c1
    fmsub   s4, s6, s4, s7          // c1 - a^2*(...)
    fmul    s4, s5, s4              // r in [0, pi/4]
    // if |y| > |x|: r = pi/2 - r
    fcmp    s2, s3
    b.le    1f
    LDF     s5, k_half_pi
    fsub    s4, s5, s4
1:  // if x < 0: r = pi - r
    fcmp    s1, #0.0
    b.ge    2f
    LDF     s5, k_pi
    fsub    s4, s5, s4
2:  // if y < 0: r = -r
    fcmp    s0, #0.0
    b.ge    3f
    fneg    s4, s4
3:  fmov    s0, s4
    ret

// sd_segment: distance from (s0=px, s1=py) to segment (s2=ax, s3=ay)-(s4=bx, s5=by)
// Returns: s0 = distance. Clobbers: x17, s2..s7. Preserves s8..s31.
.p2align 2
sd_segment:
    fsub    s6, s0, s2              // pax = px - ax
    fsub    s7, s1, s3              // pay = py - ay
    fsub    s4, s4, s2              // bax = bx - ax
    fsub    s5, s5, s3              // bay = by - ay
    fmul    s2, s6, s4
    fmadd   s2, s7, s5, s2          // dot(pa, ba)
    fmul    s3, s4, s4
    fmadd   s3, s5, s5, s3          // dot(ba, ba)
    LDF     s0, k_eps
    fadd    s3, s3, s0
    fdiv    s2, s2, s3              // h = dot(pa,ba)/dot(ba,ba)
    fmov    s0, wzr
    fmaxnm  s2, s2, s0
    fmov    s0, #1.0
    fminnm  s2, s2, s0              // clamp(h, 0, 1)
    fmsub   s6, s4, s2, s6          // dx = pax - bax * h
    fmsub   s7, s5, s2, s7          // dy = pay - bay * h
    fmul    s0, s6, s6
    fmadd   s0, s7, s7, s0
    fsqrt   s0, s0
    ret

// Shared by the particle generator and the synth noise source.
.macro XORSHIFT32 reg
    eor     \reg, \reg, \reg, lsl #13
    eor     \reg, \reg, \reg, lsr #17
    eor     \reg, \reg, \reg, lsl #5
.endm

// Each star and ember consumes four uniform floats in [0, 1).
.p2align 2
init_stars:
    add     x0, x28, #OFF_STARS
    LOAD32  w1, 0x1337BEEF
    LDF     s4, k_inv_u24
    mov     w2, #((STAR_COUNT + EMBER_COUNT) * 4)
.Lstar_init_loop:
    XORSHIFT32 w1
    and     w4, w1, #0x00FFFFFF
    ucvtf   s0, w4
    fmul    s0, s0, s4
    str     s0, [x0], #4
    subs    w2, w2, #1
    b.ne    .Lstar_init_loop
    ret

// ============================================================================
// 5-VOICE STEREO SYNTHWAVE AUDIO ENGINE (48kHz, 40s, 120 BPM)
// Voices: Analog Kick + Noise Snare/Hats + Filtered Dual-Saw Bass +
//         Detuned Stereo Pad Chords + FM Shimmer Arpeggio + Dotted-8th Delay
// ============================================================================
// Local offsets from sp in synth_render_all. PAD_PHASES holds four floats.
.equ BASS_PHASE_A,      0
.equ BASS_PHASE_B,      4
.equ PAD_PHASES,        8
.equ ARP_PHASE,         24
.equ SNARE_PHASE,       28
.equ KICK_PHASE,        32
.equ LEAD_PHASE,        36
.equ BASS_LP,           40
.equ BASS_BP,           44
.equ PREV_NOISE,        48
.equ SNARE_LP,          52
.equ NOISE_SEED,        56
.equ DELAY_INDEX,       60
.equ CRASH_ENV,         64
.equ KICK_ENV,          68
.equ SNARE_ENV,         72
.equ HAT_ENV,           76
.equ ARP_ENV,           80
.equ LEAD_ENV,          84
.equ BASS_ENV,          88
.equ BASS_HZ,           92
.equ ARP_HZ,            96
.equ LEAD_HZ,           100
.equ PAD_CHORD,         104     // pointer to four note frequencies
.equ SYNTH_STATE_SIZE,  112

.p2align 2
synth_render_all:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!
    stp     x23, x24, [sp, #-16]!
    stp     x25, x26, [sp, #-16]!
    stp     d8,  d9,  [sp, #-16]!
    stp     d10, d11, [sp, #-16]!
    stp     d12, d13, [sp, #-16]!
    stp     d14, d15, [sp, #-16]!
    sub     sp, sp, #SYNTH_STATE_SIZE

    // Clear the oscillator, envelope and filter state.
    mov     x0, sp
    mov     w1, #(SYNTH_STATE_SIZE / 16)
1:  stp     xzr, xzr, [x0], #16
    subs    w1, w1, #1
    b.ne    1b

    LOAD32  w0, 0xD030CAFE
    str     w0, [sp, #NOISE_SEED]

    // The anonymous mapping starts zeroed, including the delay ring.
    mov     x19, #OFF_PCM
    add     x19, x28, x19
    add     x20, x28, #OFF_DELAY
    add     x21, x28, #OFF_KICK

    // Constants in callee-saved float registers
    LDF     s8,  k_inv_48000        // 1 / 48000
    LDF     s9,  k_32767            // s16 scale

    mov     w22, #0                 // sample index (0 .. 1,919,999)
    mov     w23, #0                 // sample-in-step (0 .. 5999)
    mov     w24, #0                 // 16th-step index (0 .. 319)
    mov     w25, #0                 // sample-in-frame (0 .. 799)
    LOAD32  w26, TOTAL_SAMPLES
    fmov    s16, wzr                // peak kick since the last video frame

.Lsynth_sample_loop:
    // --- Step Trigger (every 6000 samples = 1/16 note at 120 BPM) ---
    cbnz    w23, .Lsynth_no_trigger

    // Fetch the bar's chord and the current bit in each percussion/note mask.
    lsr     w0, w24, #4
    and     w1, w24, #15
    LEA     x6, score
    add     x6, x6, x0, lsl #4
    mov     w7, #1
    lsl     w7, w7, w1
    ldrh    w2, [x6]
    LEA     x3, synth_chords
    add     x3, x3, x2, lsl #4
    str     x3, [sp, #PAD_CHORD]

    ldrh    w4, [x6, #2]            // kick
    tst     w4, w7
    b.eq    .Lsnare
    fmov    s0, #1.0
    str     s0, [sp, #KICK_ENV]
    str     wzr, [sp, #KICK_PHASE]
.Lsnare:
    ldrh    w4, [x6, #4]
    tst     w4, w7
    b.eq    .Lhats
    fmov    s0, #1.0
    str     s0, [sp, #SNARE_ENV]
    str     wzr, [sp, #SNARE_PHASE]
.Lhats:
    ldrh    w4, [x6, #6]
    tst     w4, w7
    b.eq    .Lbass
    and     w4, w1, #3
    cmp     w4, #2                  // accent offbeats
    fmov    s0, #0.3125
    fmov    s1, #0.75
    fcsel   s0, s1, s0, eq
    str     s0, [sp, #HAT_ENV]
.Lbass:
    ldrh    w4, [x6, #8]
    tst     w4, w7
    b.eq    .Larp
    LEA     x3, synth_bass_hz
    ldr     s0, [x3, x2, lsl #2]
    tbz     w1, #0, 1f
    fadd    s0, s0, s0              // octave pickups on odd sixteenths
1:  str     s0, [sp, #BASS_HZ]
    fmov    s0, #1.0
    str     s0, [sp, #BASS_ENV]
.Larp:
    ldrh    w4, [x6, #10]
    tst     w4, w7
    b.eq    .Llead
    LEA     x3, synth_arp_pat
    ldrb    w5, [x3, x1]
    ldr     x3, [sp, #PAD_CHORD]
    ldr     s0, [x3, x5, lsl #2]
    fadd    s0, s0, s0
    str     s0, [sp, #ARP_HZ]
    fmov    s0, #0.875
    str     s0, [sp, #ARP_ENV]
.Llead:
    tbnz    w1, #0, .Laccent       // one melody slot per eighth note
    ldrh    w4, [x6, #12]
    cbz     w4, .Laccent
    LEA     x3, lead_phrases
    sub     w4, w4, #1
    add     x3, x3, x4, lsl #3
    lsr     w4, w1, #1
    ldrb    w4, [x3, x4]
    cbz     w4, .Laccent            // let the last note ring
    LEA     x3, synth_lead_hz
    ldr     s0, [x3, x4, lsl #2]
    str     s0, [sp, #LEAD_HZ]
    fmov    s0, #1.0
    str     s0, [sp, #LEAD_ENV]
.Laccent:
    cbnz    w1, .Lsynth_no_trigger
    ldrh    w4, [x6, #14]           // downbeat crash in quarter units
    cbz     w4, .Lsynth_no_trigger
    ucvtf   s0, w4, #2
    str     s0, [sp, #CRASH_ENV]

.Lsynth_no_trigger:
    // --- Per-Sample Synthesis ---
    // White noise in [-1, 1] for the percussion voices.
    ldr     w0, [sp, #NOISE_SEED]
    XORSHIFT32 w0
    str     w0, [sp, #NOISE_SEED]
    scvtf   s14, w0
    LDF     s1, k_inv_i31
    fmul    s14, s14, s1            // white noise in [-1, 1]

    // Initialize stereo mix: s10 = Left, s11 = Right
    fmov    s10, wzr
    fmov    s11, wzr

    // --- VOICE 1: ANALOG PUNCHY KICK ---
    ldr     s12, [sp, #KICK_ENV]
    LDF     s0, k_eps_env
    fcmp    s12, s0
    b.lt    .Lv_kick_skip
    // Pitch sweep: f = 42 + 135 * env^3
    fmul    s5, s12, s12
    fmul    s5, s5, s12             // s5 = env^3 (preserved across fast_sin_phase)
    LDF     s2, k_135
    LDF     s3, k_42
    fmadd   s2, s5, s2, s3          // freq Hz
    ldr     s3, [sp, #KICK_PHASE]
    fmadd   s3, s2, s8, s3          // ph += freq / 48000
    frintm  s4, s3
    fsub    s3, s3, s4
    str     s3, [sp, #KICK_PHASE]
    fmov    s0, s3
    bl      fast_sin_phase          // s0 = sin(2pi*ph)
    // Add short click transient on env^6
    fmul    s5, s5, s5              // env^6
    fmul    s2, s14, s5
    LDF     s3, k_0_18
    fmadd   s0, s2, s3, s0
    LDF     s3, k_0_52
    fmul    s0, s0, s12
    fmul    s0, s0, s3
    fadd    s10, s10, s0
    fadd    s11, s11, s0
    // Decay kick_env
    LDF     s1, k_kick_dec
    fmul    s12, s12, s1
    str     s12, [sp, #KICK_ENV]
    fmaxnm  s16, s16, s12           // fast_sin_phase preserves s16
.Lv_kick_skip:

    // --- VOICE 2: SNARE + HI-HAT + CRASH ---
    // High-pass noise: hp = noise - prev
    ldr     s1, [sp, #PREV_NOISE]
    fsub    s15, s14, s1            // s15 = HP noise
    str     s14, [sp, #PREV_NOISE]

    // Snare
    ldr     s12, [sp, #SNARE_ENV]
    LDF     s0, k_eps_env
    fcmp    s12, s0
    b.lt    .Lv_snare_skip
    // Give the snare a short pitched body under the filtered noise.
    ldr     s0, [sp, #SNARE_PHASE]
    LDF     s1, k_180
    fmadd   s0, s1, s8, s0
    str     s0, [sp, #SNARE_PHASE]
    bl      fast_sin_phase
    fmul    s5, s0, s12
    fmov    s2, #0.25
    fmul    s5, s5, s2
    ldr     s1, [sp, #SNARE_LP]
    fsub    s2, s14, s1
    LDF     s3, k_0_35
    fmadd   s1, s2, s3, s1
    str     s1, [sp, #SNARE_LP]
    fadd    s1, s1, s5
    fmul    s0, s1, s12
    LDF     s2, k_0_26
    fmul    s0, s0, s2
    fadd    s10, s10, s0
    fadd    s11, s11, s0
    LDF     s2, k_snare_dec
    fmul    s12, s12, s2
    str     s12, [sp, #SNARE_ENV]
.Lv_snare_skip:

    // Hi-Hat (slightly panned right/left)
    ldr     s12, [sp, #HAT_ENV]
    LDF     s0, k_eps_env
    fcmp    s12, s0
    b.lt    .Lv_hat_skip
    fmul    s0, s15, s12
    LDF     s2, k_0_07
    fmul    s0, s0, s2
    fadd    s10, s10, s0
    fmov    s2, #1.25
    fmadd   s11, s0, s2, s11
    LDF     s2, k_hat_dec
    fmul    s12, s12, s2
    str     s12, [sp, #HAT_ENV]
.Lv_hat_skip:

    // High-passed cymbal accents at scene changes.
    ldr     s12, [sp, #CRASH_ENV]
    LDF     s0, k_eps_env
    fcmp    s12, s0
    b.lt    .Lv_crash_skip
    fmul    s0, s15, s12
    LDF     s2, k_0_14
    fmul    s0, s0, s2
    fadd    s10, s10, s0
    fadd    s11, s11, s0
    LDF     s2, k_crash_dec
    fmul    s12, s12, s2
    str     s12, [sp, #CRASH_ENV]
.Lv_crash_skip:

    // --- VOICE 3: DRIVING DETUNED DUAL-SAW BASS + RESONANT SVF ---
    ldr     s12, [sp, #BASS_ENV]
    LDF     s0, k_eps_env
    fcmp    s12, s0
    b.lt    .Lv_bass_skip
    ldr     s1, [sp, #BASS_HZ]
    ldr     s2, [sp, #BASS_PHASE_A]
    fmadd   s2, s1, s8, s2
    frintm  s3, s2
    fsub    s2, s2, s3
    str     s2, [sp, #BASS_PHASE_A]
    LDF     s4, k_detune_up
    fmul    s4, s1, s4
    ldr     s3, [sp, #BASS_PHASE_B]
    fmadd   s3, s4, s8, s3
    frintm  s4, s3
    fsub    s3, s3, s4
    str     s3, [sp, #BASS_PHASE_B]
    // Dual sawtooth in [-1, 1]: (ph1 + ph2) - 1.0
    fadd    s0, s2, s3
    fmov    s1, #1.0
    fsub    s0, s0, s1
    // 2-pole State-Variable Low-Pass Filter (cutoff modulated by bass_env)
    // f = 0.04 + 0.24 * bass_env^2
    fmul    s1, s12, s12
    LDF     s2, k_0_24
    LDF     s3, k_0_04
    fmadd   s1, s1, s2, s3          // cutoff f
    ldr     s2, [sp, #BASS_LP]
    ldr     s3, [sp, #BASS_BP]
    LDF     s4, k_0_55              // q (damping)
    // hp = in - lp - q*bp
    fsub    s5, s0, s2
    fmsub   s5, s4, s3, s5
    // bp += f * hp; lp += f * bp
    fmadd   s3, s1, s5, s3
    fmadd   s2, s1, s3, s2
    str     s2, [sp, #BASS_LP]
    str     s3, [sp, #BASS_BP]
    // Sidechain duck slightly on kick
    ldr     s4, [sp, #KICK_ENV]
    LDF     s5, k_0_55
    fmov    s6, #1.0
    fmsub   s4, s4, s5, s6          // 1 - 0.55*kick
    fmul    s0, s2, s12
    fmul    s0, s0, s4
    LDF     s5, k_0_24
    fmul    s0, s0, s5
    fadd    s10, s10, s0
    fadd    s11, s11, s0
    // Decay bass_env
    LDF     s1, k_bass_dec
    fmul    s12, s12, s1
    str     s12, [sp, #BASS_ENV]
.Lv_bass_skip:

    // --- VOICE 4: LUSH STEREO DETUNED PAD CHORDS (4 notes) ---
    ldr     x3, [sp, #PAD_CHORD]
    fmov    s12, wzr                // pad L
    fmov    s13, wzr                // pad R
    mov     w4, #0
.Lv_pad_loop:
    ldr     s1, [x3, x4, lsl #2]
    add     x5, sp, #PAD_PHASES
    ldr     s2, [x5, x4, lsl #2]    // pad_ph[i]
    fmadd   s2, s1, s8, s2
    frintm  s3, s2
    fsub    s2, s2, s3
    str     s2, [x5, x4, lsl #2]
    fmov    s0, s2
    bl      fast_sin_phase
    // Center the second harmonic around zero to avoid a DC offset.
    fmul    s1, s0, s0
    fmov    s2, #0.5
    fsub    s1, s1, s2
    LDF     s2, k_0_22
    fmadd   s0, s1, s2, s0
    // Spread stereo: even notes slightly L, odd notes slightly R
    tst     w4, #1
    b.ne    1f
    fmov    s1, #0.75
    LDF     s2, k_0_45
    b       2f
1:  LDF     s1, k_0_45
    fmov    s2, #0.75
2:  fmadd   s12, s0, s1, s12
    fmadd   s13, s0, s2, s13
    add     w4, w4, #1
    cmp     w4, #4
    b.lt    .Lv_pad_loop
    // Duck the pads on each kick and open up the mix for the last eight bars.
    ldr     s4, [sp, #KICK_ENV]
    LDF     s5, k_0_35
    fmov    s6, #1.0
    fmsub   s4, s4, s5, s6
    LDF     s5, k_0_065
    cmp     w24, #(12 * 16)         // bar 12
    b.lt    3f
    LDF     s5, k_0_085             // richer pads in climax & outro
3:  fmul    s5, s5, s4
    fmadd   s10, s12, s5, s10
    fmadd   s11, s13, s5, s11

    // --- VOICE 5A: FM CRYSTALLINE ARPEGGIO (fed into stereo ping-pong delay) ---
    fmov    s12, wzr                // send_L
    fmov    s13, wzr                // send_R
    ldr     s6, [sp, #ARP_ENV]
    LDF     s0, k_eps_env
    fcmp    s6, s0
    b.lt    .Lv_arp_skip
    ldr     s1, [sp, #ARP_HZ]
    ldr     s5, [sp, #ARP_PHASE]  // s5 = arp_ph (preserved across fast_sin_phase)
    fmadd   s5, s1, s8, s5
    frintm  s3, s5
    fsub    s5, s5, s3
    str     s5, [sp, #ARP_PHASE]
    // FM modulator at 3x frequency
    fmov    s3, #3.0
    fmul    s0, s5, s3
    bl      fast_sin_phase
    // Mod index decays with env^2
    fmul    s1, s6, s6
    LDF     s3, k_0_30
    fmul    s1, s1, s3
    fmadd   s0, s0, s1, s5          // carrier phase + FM mod
    bl      fast_sin_phase
    fmul    s0, s0, s6
    LDF     s1, k_0_16
    fmul    s0, s0, s1
    // Pan the arpeggio in alternating eighth notes.
    tst     w24, #2
    b.ne    1f
    fadd    s12, s12, s0
    fmov    s1, #0.5
    fmadd   s13, s0, s1, s13
    b       2f
1:  fadd    s13, s13, s0
    fmov    s1, #0.5
    fmadd   s12, s0, s1, s12
2:  LDF     s1, k_arp_dec
    fmul    s6, s6, s1
    str     s6, [sp, #ARP_ENV]
.Lv_arp_skip:

    // --- VOICE 5B: two-harmonic lead with a short, rounded attack ---
    ldr     s6, [sp, #LEAD_ENV]
    LDF     s0, k_eps_env
    fcmp    s6, s0
    b.lt    .Lv_lead_skip
    ldr     s1, [sp, #LEAD_HZ]
    ldr     s5, [sp, #LEAD_PHASE]  // s5 = lead_ph (preserved across fast_sin_phase)
    fmadd   s5, s1, s8, s5
    frintm  s3, s5
    fsub    s5, s5, s3
    str     s5, [sp, #LEAD_PHASE]
    // Rich supersaw-ish FM lead: sin(2pi*ph) + 0.42*sin(4pi*ph)
    fmov    s0, s5
    bl      fast_sin_phase
    fmov    s7, s0
    fadd    s0, s5, s5
    bl      fast_sin_phase
    LDF     s1, k_0_42
    fmadd   s7, s0, s1, s7
    // Amplitude = env * (1 - env^16). Retriggers begin at zero.
    fmul    s0, s6, s6
    fmul    s0, s0, s0
    fmul    s0, s0, s0
    fmul    s0, s0, s0
    fmsub   s0, s6, s0, s6
    fmul    s7, s7, s0
    LDF     s1, k_0_16
    fmul    s7, s7, s1
    fadd    s12, s12, s7
    fadd    s13, s13, s7
    LDF     s1, k_lead_dec
    fmul    s6, s6, s1
    str     s6, [sp, #LEAD_ENV]
.Lv_lead_skip:

    // --- STEREO PING-PONG DOTTED-8TH DELAY (18000 samples = 375ms) ---
    ldr     w0, [sp, #DELAY_INDEX]           // delay write idx (0..32767)
    mov     w1, #18000
    sub     w1, w0, w1
    and     w1, w1, #32767          // read idx
    add     x2, x20, x1, lsl #3
    ldr     s1, [x2]                // dL
    ldr     s2, [x2, #4]            // dR
    // Cross-feed ping-pong: newL = sendL + 0.48 * dR, newR = sendR + 0.48 * dL
    LDF     s3, k_0_48
    fmadd   s4, s2, s3, s12
    fmadd   s5, s1, s3, s13
    add     x2, x20, x0, lsl #3
    str     s4, [x2]
    str     s5, [x2, #4]
    add     w0, w0, #1
    and     w0, w0, #32767
    str     w0, [sp, #DELAY_INDEX]

    // Mix wet + dry into master bus
    fadd    s10, s10, s12
    fadd    s11, s11, s13
    LDF     s3, k_0_55
    fmadd   s10, s1, s3, s10
    fmadd   s11, s2, s3, s11

    // Fade in over half a second and fade out quadratically.
    fmov    s0, #1.0
    mov     w1, #24000
    cmp     w22, w1
    b.ge    1f
    scvtf   s0, w22
    LDF     s1, k_inv_24000
    fmul    s0, s0, s1
    b       2f
1:  LOAD32  w1, (TOTAL_SAMPLES - 2 * SAMPLE_RATE)  // final bar
    cmp     w22, w1
    b.le    2f
    sub     w3, w26, w22
    scvtf   s0, w3
    LDF     s1, k_inv_96000
    fmul    s0, s0, s1
    fmov    s1, wzr
    fmaxnm  s0, s0, s1
    fmul    s0, s0, s0              // smooth quadratic fade-out
2:  fmul    s10, s10, s0
    fmul    s11, s11, s0

    // Soft-clip saturation: y = x / (1 + 0.45 * |x|) -> warm analog headroom
    fabs    s1, s10
    LDF     s2, k_0_45
    fmov    s3, #1.0
    fmadd   s1, s1, s2, s3
    fdiv    s10, s10, s1
    fabs    s1, s11
    fmadd   s1, s1, s2, s3
    fdiv    s11, s11, s1

    // Convert L, R float -> clamped s16 and store interleaved
    fmul    s10, s10, s9
    fmul    s11, s11, s9
    LDF     s1, k_neg32767
    fmaxnm  s10, s10, s1
    fminnm  s10, s10, s9
    fmaxnm  s11, s11, s1
    fminnm  s11, s11, s9
    fcvtzs  w0, s10
    fcvtzs  w1, s11
    strh    w0, [x19], #2
    strh    w1, [x19], #2

    // Advance 16th-note counter (6000 samples)
    add     w23, w23, #1
    mov     w0, #SAMPLES_PER_STEP
    cmp     w23, w0
    b.lt    3f
    mov     w23, #0
    add     w24, w24, #1
3:
    // One kick peak per video frame, independent of playback timing.
    add     w25, w25, #1
    cmp     w25, #SAMPLES_PER_FRAME
    b.lt    4f
    mov     w25, #0
    str     s16, [x21], #4
    fmov    s16, wzr
4:
    add     w22, w22, #1
    cmp     w22, w26
    b.lt    .Lsynth_sample_loop

    add     sp, sp, #SYNTH_STATE_SIZE
    ldp     d14, d15, [sp], #16
    ldp     d12, d13, [sp], #16
    ldp     d10, d11, [sp], #16
    ldp     d8,  d9,  [sp], #16
    ldp     x25, x26, [sp], #16
    ldp     x23, x24, [sp], #16
    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

// ============================================================================
// render_frame(w0 = frame index, x1 = BGRA8 destination)
// Private pass convention: s8 (seconds) and s9 (kick peak) are read-only.
// Save d8..d15 once here so passes can freely use s10..s15 as scratch.
// ============================================================================
.p2align 2
render_frame:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!
    stp     d8,  d9,  [sp, #-16]!
    stp     d10, d11, [sp, #-16]!
    stp     d12, d13, [sp, #-16]!
    stp     d14, d15, [sp, #-16]!

    mov     x19, x1
    mov     w2, #(TOTAL_FRAMES - 1)
    cmp     w0, w2
    csel    w0, w0, w2, lo
    scvtf   s8, w0
    LDF     s0, k_inv_60
    fmul    s8, s8, s0
    add     x2, x28, #OFF_KICK
    ldr     s9, [x2, w0, uxtw #2]

    // A cut on each three-bar downbeat, then two four-bar phrases.
    cmp     w0, #(6 * FPS)
    b.lo    .Lopening
    cmp     w0, #(12 * FPS)
    b.lo    .Lcrossing
    cmp     w0, #(18 * FPS)
    b.lo    .Ltunnel
    cmp     w0, #(24 * FPS)
    b.lo    .Larena
    cmp     w0, #(32 * FPS)
    b.lo    .Lknot
    mov     w20, #1                 // midnight sky and small crest
    b       .Lhorizon
.Lopening:
    mov     w20, #0                 // sunrise and full-size gate
.Lhorizon:
    mov     w0, w20
    bl      pass_horizon_grid
    bl      pass_stars
    mov     w0, w20
    bl      pass_torii_gate
    cbz     w20, .Lpost_passes
    bl      pass_neondojo_wordmark
    bl      pass_embers
    b       .Lpost_passes

.Lcrossing:
    bl      pass_crossing
    bl      pass_stars
    b       .Lpost_passes
.Lknot:
    bl      pass_knot
    bl      pass_stars
    bl      pass_embers
    b       .Lpost_passes
.Ltunnel:
    bl      pass_neon_tunnel
    bl      pass_tunnel_orbs
    b       .Lpost_passes

.Larena:
    bl      pass_bg_arena
    bl      pass_stars
    bl      pass_dice_31

.Lpost_passes:
    bl      pass_hdr_bloom
    mov     x0, x19
    bl      pass_tonemap_bgra

    ldp     d14, d15, [sp], #16
    ldp     d12, d13, [sp], #16
    ldp     d10, d11, [sp], #16
    ldp     d8,  d9,  [sp], #16
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

// ============================================================================
// PASS 1: CYBERPUNK HORIZON, SYNTHWAVE SUNSET SUN & PERSPECTIVE NEON GRID
// pass_horizon_grid(w0 = mode: 0=sunrise, 1=title)
// ============================================================================
.p2align 2
pass_horizon_grid:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!

    mov     w20, w0                 // mode

    add     x21, x28, #OFF_HDR

    // Horizon row: opening = 172, title = 204 (more sky room for NEONDOJO wordmark)
    mov     w22, #(172 * SCALE)
    cbz     w20, 1f
    mov     w22, #(204 * SCALE)
1:  // Sun center y (normalized ny where y=0 -> +1, y=360 -> -1)
    // In opening sun rises smoothly from horizon
    LDF     s11, k_0_16             // sun_cy
    cbnz    w20, 2f
    LDF     s0, k_0_018
    fmul    s0, s8, s0
    LDF     s1, k_0_04
    fadd    s11, s0, s1             // rises 0.04 -> 0.18
2:
    mov     w1, #0                  // pixel row
.Lhg_row:
    // ny = (horizon_y - y) / 180.0 (positive above horizon, negative below)
    sub     w2, w22, w1
    scvtf   s12, w2, #1
    LDF     s0, k_inv_180
    fmul    s12, s12, s0            // s12 = ny_rel_horizon

    cmp     w1, w22
    b.ge    .Lhg_ground_row

    // --- SKY ROW (y < horizon_y) ---
    // Horizon glow factor: hglow = exp(-ny_rel * 4.5)
    fmov    s0, #-4.5
    fmul    s0, s12, s0
    bl      fast_exp
    fmov    s13, s0                 // s13 = hglow

    // Base sky RGB for row: deep obsidian + horizon teal/coral glow
    LDF     s14, k_0_015
    LDF     s15, k_0_035
    LDF     s16, k_0_085
    // Add horizon glow (cyan-magenta blend reacting to kick)
    LDF     s0, k_0_38
    fmul    s1, s9, s0
    LDF     s2, k_0_18
    fadd    s1, s1, s2              // R glow
    cbz     w20, 3f
    LDF     s2, k_0_12              // slightly deeper indigo in title
    fmov    s1, s2
3:  fmadd   s14, s13, s1, s14
    LDF     s2, k_0_42
    fmadd   s15, s13, s2, s15
    LDF     s2, k_0_58
    fmadd   s16, s13, s2, s16

    // Check sun scanline cut factor (synthwave horizontal stripes on lower sun)
    fsub    s17, s12, s11           // dy_sun = ny_rel - sun_cy
    fmov    s18, #1.0               // sun_stripe = 1.0
    fcmp    s17, #0.0
    b.ge    4f
    // stripe = sin(ny_rel * 130.0 - t * 3.0)
    LDF     s0, k_130
    fmul    s0, s12, s0
    fmov    s1, #3.0
    fmsub   s0, s8, s1, s0
    bl      fast_sin
    fmov    s1, #0.25
    fadd    s0, s0, s1
    LDF     s1, k_neg0_12
    fcmp    s17, s1
    b.gt    5f
    LDF     s1, k_neg0_15
    fadd    s0, s0, s1
5:  fmov    s1, wzr
    fmaxnm  s0, s0, s1
    fmov    s1, #4.0
    fmul    s0, s0, s1
    fmov    s1, #1.0
    fminnm  s18, s0, s1
4:
    // Per-pixel sky loop (pixel column)
    mov     w3, #0
    LDF     s19, k_inv_180          // aspect-correct pixel step (1/180)
    LDF     s20, k_neg320
.Lhg_sky_x:
    scvtf   s0, w3, #1
    fadd    s0, s0, s20
    fmul    s21, s0, s19            // nx in [-1.777, +1.777]

    fmov    s22, s14                // R
    fmov    s23, s15                // G
    fmov    s24, s16                // B

    // Mode 0 (opening): Glowing Striped Synthwave Sun
    cbnz    w20, .Lhg_aurora
    // dist^2 to sun center (0, sun_cy)
    fmul    s0, s21, s21
    fmadd   s0, s17, s17, s0
    fsqrt   s25, s0                 // r_sun
    // Outer sun aura: 0.22 / (r_sun + 0.12)
    LDF     s1, k_0_12
    fadd    s1, s25, s1
    LDF     s2, k_0_22
    fdiv    s1, s2, s1
    fmul    s1, s1, s1              // soft quadratic halo
    LDF     s2, k_1_35
    fmadd   s22, s1, s2, s22
    LDF     s2, k_0_32
    fmadd   s23, s1, s2, s23
    LDF     s2, k_0_48
    fmadd   s24, s1, s2, s24
    // Crisp sun disc (radius = 0.34 + 0.015*kick)
    LDF     s1, k_0_015
    LDF     s2, k_0_34
    fmadd   s1, s9, s1, s2
    fsub    s2, s1, s25             // edge = radius - r
    fcmp    s2, #0.0
    b.le    .Lhg_sky_store
    LDF     s3, k_40
    fmul    s2, s2, s3
    fmov    s3, #1.0
    fminnm  s2, s2, s3
    fmul    s2, s2, s18             // apply stripes
    // Sun color gradient top (hot gold-white) -> bottom (hot coral-magenta)
    fadd    s3, s17, s1
    fadd    s4, s1, s1
    fdiv    s3, s3, s4              // 0 at bottom, 1 at top
    LDF     s4, k_3_2
    fmadd   s22, s2, s4, s22        // intense HDR R
    LDF     s4, k_2_1
    fmul    s4, s4, s3
    LDF     s5, k_0_22
    fadd    s4, s4, s5
    fmadd   s23, s2, s4, s23        // G gradient
    LDF     s4, k_0_55
    fmadd   s24, s2, s4, s24        // magenta B
    b       .Lhg_sky_store

.Lhg_aurora:
    // Mode 1 (title): Cinematic sweeping aurora ribbons behind NEONDOJO
    // wave = sin(nx * 2.2 + t * 0.7) * 0.14 + 0.48
    LDF     s0, k_2_2
    fmul    s0, s21, s0
    LDF     s1, k_0_7
    fmadd   s0, s8, s1, s0
    bl      fast_sin
    LDF     s1, k_0_14
    LDF     s2, k_0_48
    fmadd   s0, s0, s1, s2
    fsub    s0, s12, s0             // dy to ribbon
    fabs    s0, s0
    LDF     s1, k_0_06
    fadd    s0, s0, s1
    LDF     s1, k_0_018
    fdiv    s0, s1, s0
    fmul    s0, s0, s0              // sharp glowing aurora curve
    // Tint cyan on left, coral-magenta on right
    LDF     s1, k_0_35
    fmul    s1, s21, s1
    fmov    s2, #0.5
    fadd    s1, s1, s2
    fmov    s2, wzr
    fmaxnm  s1, s1, s2
    fmov    s2, #1.0
    fminnm  s1, s1, s2              // mix 0..1
    fsub    s2, s2, s1              // 1 - mix
    // Add cyan * (1-mix) + magenta * mix
    LDF     s3, k_1_2
    fmul    s4, s0, s1
    fmadd   s22, s4, s3, s22        // R
    fmul    s4, s0, s2
    fmadd   s23, s4, s3, s23        // G
    LDF     s3, k_1_4
    fmadd   s24, s0, s3, s24        // B

.Lhg_sky_store:
    stp     s22, s23, [x21], #8
    str     s24, [x21], #4
    str     wzr, [x21], #4
    add     w3, w3, #1
    cmp     w3, #WIDTH
    b.lt    .Lhg_sky_x
    b       .Lhg_row_next

    // --- GROUND / WATER PERSPECTIVE NEON GRID ROW (y >= horizon_y) ---
.Lhg_ground_row:
    // depth z = 0.72 / ( -ny_rel + 0.018 )
    fneg    s0, s12
    LDF     s1, k_0_018
    fadd    s0, s0, s1
    LDF     s1, k_0_72
    fdiv    s13, s1, s0             // s13 = z (perspective depth)

    // Distance fog = exp(-z * 0.13)
    LDF     s0, k_neg0_13
    fmul    s0, s13, s0
    bl      fast_exp
    fmov    s14, s0                 // s14 = fog (1 near, 0 at horizon)

    // Horizon rim light = 1 - fog
    fmov    s1, #1.0
    fsub    s15, s1, s14            // strong right at horizon

    // Scrolling Z coordinate: z_scr = z + t * 2.4
    LDF     s0, k_2_4
    fmadd   s16, s8, s0, s13        // s16 = z_scr
    // Horizontal grid line intensity (constant across entire row)
    frintm  s0, s16
    fsub    s0, s16, s0             // frac(z_scr)
    fmov    s1, #0.5
    fsub    s0, s0, s1
    fabs    s0, s0                  // dist to half
    fsub    s0, s1, s0              // dist to integer line in [0, 0.5]
    // Sharp anti-aliased glow: line_z = exp(-d * 42)
    LDF     s1, k_neg42
    fmul    s0, s0, s1
    bl      fast_exp
    fmov    s17, s0                 // s17 = line_z

    // Water shimmer wave for sun reflection (opening)
    fmov    s0, #6.0
    fmul    s0, s13, s0
    fmov    s1, #4.0
    fmsub   s0, s8, s1, s0
    bl      fast_sin
    LDF     s1, k_0_04
    fmul    s18, s0, s1             // ripple offset

    mov     w3, #0
    LDF     s19, k_inv_180
    LDF     s20, k_neg320
.Lhg_gnd_x:
    scvtf   s0, w3, #1
    fadd    s0, s0, s20
    fmul    s21, s0, s19            // nx
    fmul    s25, s21, s13           // u = nx * z

    // Vertical grid line intensity: dist to nearest integer u
    frintm  s0, s25
    fsub    s0, s25, s0
    fmov    s1, #0.5
    fsub    s0, s0, s1
    fabs    s0, s0
    fsub    s0, s1, s0              // d_u in [0, 0.5]
    // Fast sharp glow: 0.00055 / (d_u*d_u + 0.00045)
    fmul    s0, s0, s0
    LDF     s1, k_0_00045
    fadd    s0, s0, s1
    LDF     s1, k_0_00055
    fdiv    s0, s1, s0
    fmov    s1, #1.5
    fminnm  s0, s0, s1              // line_u

    fmaxnm  s26, s0, s17            // combined grid line
    fmul    s26, s26, s14           // fade by fog
    // Beat pulse boost on grid
    LDF     s1, k_0_8
    fmov    s2, #1.0
    fmadd   s1, s9, s1, s2
    fmul    s26, s26, s1

    // Base dark wet floor + horizon reflection tint
    LDF     s22, k_0_018
    LDF     s23, k_0_035
    LDF     s24, k_0_065
    LDF     s1, k_0_22
    fmadd   s22, s15, s1, s22
    LDF     s1, k_0_32
    fmadd   s23, s15, s1, s23
    LDF     s1, k_0_52
    fmadd   s24, s15, s1, s24

    // Color grid lines: neon cyan center, subtle magenta tint outer edges
    LDF     s1, k_0_15
    fmadd   s22, s26, s1, s22       // R
    fmov    s1, #1.25
    fmadd   s23, s26, s1, s23       // G (electric cyan)
    LDF     s1, k_1_65
    fmadd   s24, s26, s1, s24       // B

    // opening: Sun specular reflection column shimmering across the dark ocean grid
    cbnz    w20, .Lhg_gnd_store
    fadd    s0, s21, s18            // rippled nx
    fabs    s0, s0
    LDF     s1, k_0_09
    fadd    s0, s0, s1
    LDF     s1, k_0_028
    fdiv    s0, s1, s0
    fmul    s0, s0, s0
    fmul    s0, s0, s14
    LDF     s1, k_2_2
    fmadd   s22, s0, s1, s22
    LDF     s1, k_0_55
    fmadd   s23, s0, s1, s23
    fmov    s1, #0.75
    fmadd   s24, s0, s1, s24

.Lhg_gnd_store:
    stp     s22, s23, [x21], #8
    str     s24, [x21], #4
    str     wzr, [x21], #4
    add     w3, w3, #1
    cmp     w3, #WIDTH
    b.lt    .Lhg_gnd_x

.Lhg_row_next:
    add     w1, w1, #1
    cmp     w1, #HEIGHT
    b.lt    .Lhg_row

    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

// ============================================================================
// PASS: TWINKLING PARALLAX STARFIELD (additive HDR splats in upper sky)
// ============================================================================
.p2align 2
pass_stars:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!
    add     x19, x28, #OFF_STARS
    add     x20, x28, #OFF_HDR
    mov     w1, #0                  // 256 stars
.Lstar_loop:
    ldp     s0, s1, [x19], #8       // rx, ry
    ldp     s2, s10, [x19], #8      // phase, bright (s10 preserved across fast_sin)
    // x = rx * 1276 + 1
    LDF     s4, k_638
    fmul    s0, s0, s4
    fcvtzs  w2, s0, #1
    add     w2, w2, #1
    // y = ry * 328 + 2
    LDF     s4, k_164
    fmul    s1, s1, s4
    fcvtzs  w3, s1, #1
    add     w3, w3, #2
    // Twinkle = 0.55 + 0.45 * sin(t * 2.5 + phase * 6.28)
    fmov    s4, #2.5
    LDF     s5, k_tau
    fmul    s5, s2, s5
    fmadd   s0, s8, s4, s5
    bl      fast_sin
    LDF     s4, k_0_45
    LDF     s5, k_0_55
    fmadd   s0, s0, s4, s5
    fmul    s0, s0, s10
    fmul    s0, s0, s0
    LDF     s4, k_2_2
    fmul    s0, s0, s4              // HDR intensity
    // Compute pixel address: HDR + (y*WIDTH + x)*16
    mov     w4, #WIDTH
    madd    w4, w3, w4, w2
    add     x5, x20, x4, lsl #4
    ldp     s4, s5, [x5]
    ldr     s6, [x5, #8]
    fmov    s7, #0.75
    fmadd   s4, s0, s7, s4          // cool starlight R
    LDF     s7, k_0_95
    fmadd   s5, s0, s7, s5          // G
    fadd    s6, s6, s0              // B
    stp     s4, s5, [x5]
    str     s6, [x5, #8]
    add     w1, w1, #1
    cmp     w1, #STAR_COUNT
    b.lt    .Lstar_loop
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

// ============================================================================
// PASS: PROCEDURAL JAPANESE TORII GATE SDF (Neon-Rimmed + Water Reflection)
// pass_torii_gate(w0 = mode: 0=large gate, 1=crest)
// ============================================================================
.p2align 2
pass_torii_gate:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!
    stp     x23, x24, [sp, #-16]!

    mov     w19, w0                 // mode
    add     x20, x28, #OFF_HDR

    // Bounding box & scale:
    // Mode 0 (opening Hero Torii): center (320, 128), scale = 1/78, y in [18..330), x in [148..492]
    // Mode 1 (title Crown):    center (320, 62),  scale = 1/28, y in [14..108],  x in [235..405]
    cbnz    w19, .Ltorii_crown_cfg
    mov     w21, #(18 * SCALE)                // y_min
    mov     w22, #(330 * SCALE)               // y_max (full reflected Torii roof + fade)
    mov     w23, #(148 * SCALE)               // x_min
    mov     w24, #(492 * SCALE)               // x_max
    LDF     s10, k_128              // cy
    LDF     s11, k_inv_78           // inv_scale
    fmov    s12, #1.0              // brightness
    b       .Ltorii_run
.Ltorii_crown_cfg:
    mov     w21, #(14 * SCALE)
    mov     w22, #(108 * SCALE)
    mov     w23, #(235 * SCALE)
    mov     w24, #(405 * SCALE)
    LDF     s10, k_62               // cy
    LDF     s11, k_inv_28           // inv_scale
    LDF     s12, k_0_65             // softer crown brightness
.Ltorii_run:
    // Beat glow boost
    LDF     s0, k_0_45
    fmov    s1, #1.0
    fmadd   s0, s9, s0, s1
    fmul    s12, s12, s0

    mov     w1, w21                 // y
.Ltorii_y:
    // Check if below horizon (y > 172) in Mode 0 -> mirrored water reflection
    fmov    s13, #1.0               // alpha = 1.0
    fmov    s14, wzr                // x_ripple = 0
    scvtf   s15, w1, #1
    cbnz    w19, .Ltorii_py_ok
    cmp     w1, #(172 * SCALE)
    b.le    .Ltorii_py_ok
    // Reflect y around 172: y_eff = 344 - y
    mov     w2, #(344 * SCALE)
    sub     w2, w2, w1
    scvtf   s15, w2, #1
    LDF     s13, k_0_32             // dimmer reflection
    // Water ripple: sin(y * 0.35 - t * 6.0) * 0.045
    scvtf   s0, w1, #1
    LDF     s1, k_0_35
    fmul    s0, s0, s1
    fmov    s1, #6.0
    fmsub   s0, s8, s1, s0
    bl      fast_sin
    LDF     s1, k_0_045
    fmul    s14, s0, s1
.Ltorii_py_ok:
    // py = (cy - y_eff) * inv_scale (up is positive)
    fsub    s15, s10, s15
    fmul    s15, s15, s11           // s15 = py

    mov     w2, w23                 // x
.Ltorii_x:
    scvtf   s0, w2, #1
    LDF     s1, k_320
    fsub    s0, s0, s1
    fmul    s0, s0, s11
    fadd    s16, s0, s14            // s16 = px

    // Evaluate minimum distance over 7 Torii segments
    LEA     x3, torii_segs
    mov     w4, #7
    LDF     s17, k_100              // min_d = 100.0
.Ltorii_seg:
    fmov    s0, s16
    fmov    s1, s15
    ldp     s2, s3, [x3], #8
    ldp     s4, s5, [x3], #8
    bl      sd_segment
    fminnm  s17, s17, s0
    subs    w4, w4, #1
    b.ne    .Ltorii_seg

    // halo = 1.65 * exp(-d * 13.0)
    fmov    s0, #-13.0
    fmul    s0, s17, s0
    bl      fast_exp
    LDF     s1, k_1_65
    fmul    s0, s0, s1
    fmul    s0, s0, s12
    fmul    s0, s0, s13

    // Dark obsidian silhouette occlusion inside thick beam (mode 0, above horizon)
    mov     w5, #WIDTH
    madd    w5, w1, w5, w2
    add     x6, x20, x5, lsl #4
    ldp     s4, s5, [x6]
    ldr     s6, [x6, #8]
    cbnz    w19, 1f
    cmp     w1, #(172 * SCALE)
    b.gt    1f
    LDF     s1, k_0_055
    fcmp    s17, s1
    b.gt    1f
    LDF     s1, k_0_15              // silhouette darkens sun behind torii pillars
    fmul    s4, s4, s1
    fmul    s5, s5, s1
    fmul    s6, s6, s1
1:  // Add hot coral-magenta neon rim (R=1.35, G=0.24, B=0.52) + white-hot core
    LDF     s1, k_1_35
    fmadd   s4, s0, s1, s4
    LDF     s1, k_0_24
    fmadd   s5, s0, s1, s5
    LDF     s1, k_0_52
    fmadd   s6, s0, s1, s6
    // White-hot core when d <= 0.028
    LDF     s1, k_0_028
    fcmp    s17, s1
    b.gt    2f
    LDF     s1, k_0_65
    fmul    s2, s0, s1
    fadd    s4, s4, s2
    fadd    s5, s5, s2
    fadd    s6, s6, s2
2:  stp     s4, s5, [x6]
    str     s6, [x6, #8]

    add     w2, w2, #1
    cmp     w2, w24
    b.lt    .Ltorii_x
    add     w1, w1, #1
    cmp     w1, w22
    b.lt    .Ltorii_y

    ldp     x23, x24, [sp], #16
    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

// Moonlit crossing. Cache two moving silhouettes per column, then sample
// those same contours below the waterline with a row-dependent displacement.
// s0 = horizontal phase, returns a ridged height in s0. Preserves s8..s31.
ridge_height:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    fmov    s5, s0
    bl      fast_sin
    fabs    s6, s0
    fmov    s1, #3.75
    fmadd   s0, s5, s1, s1
    bl      fast_sin
    fabs    s0, s0
    fmov    s1, #0.375
    fmadd   s6, s0, s1, s6
    fmov    s1, #11.5
    fmul    s0, s5, s1
    bl      fast_sin
    fabs    s0, s0
    fmov    s1, #0.125
    fmadd   s0, s0, s1, s6
    ldp     x29, x30, [sp], #16
    ret

.p2align 2
pass_crossing:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!
    add     x19, x28, #OFF_HDR
    add     x20, x28, #OFF_RIDGES
    fmov    s0, #9.0
    fsub    s0, s8, s0
    LDF     s1, k_0_085
    fmul    s10, s0, s1             // moon drifts across the valley
    mov     w2, #0
    mov     x3, x20
.Lridge_column:
    sub     w4, w2, #(WIDTH / 2)
    scvtf   s11, w4, #1
    LDF     s0, k_inv_180
    fmul    s11, s11, s0
    fmov    s0, #2.25
    fmul    s0, s11, s0
    fmov    s1, #0.25
    fmadd   s0, s8, s1, s0
    bl      ridge_height
    LDF     s1, k_0_22
    fmov    s2, #0.1875
    fmadd   s12, s0, s1, s2
    fmov    s0, #3.5
    fmul    s0, s11, s0
    fmov    s1, #0.875
    fmadd   s0, s8, s1, s0
    bl      ridge_height
    LDF     s1, k_0_14
    LDF     s2, k_0_035
    fmadd   s0, s0, s1, s2
    stp     s12, s0, [x3], #8
    add     w2, w2, #1
    cmp     w2, #WIDTH
    b.lo    .Lridge_column

    mov     w1, #0
.Lcross_row:
    mov     w4, #(220 * SCALE)
    sub     w4, w4, w1
    scvtf   s11, w4, #1
    LDF     s0, k_inv_180
    fmul    s11, s11, s0
    fmov    s12, #1.0               // reflection attenuation
    mov     w6, #0
    tbz     w4, #31, .Lcross_sky
    fneg    s11, s11
    // Wave spacing expands toward the viewer. Use the same offset for
    // the moon and the ridges to keep their reflections attached.
    LDF     s0, k_320
    fmov    s1, #0.1875
    fadd    s1, s11, s1
    fdiv    s0, s0, s1
    fmov    s1, #6.0
    fmadd   s0, s8, s1, s0
    bl      fast_sin
    fmul    s1, s0, s11
    fmov    s2, #28.0
    fmul    s1, s1, s2
    fcvtzs  w6, s1
    fmov    s1, #0.1875
    fmul    s1, s1, s11             // calmer surface near the shoreline
    fmov    s2, #0.375
    fmadd   s12, s0, s1, s2
.Lcross_sky:
    fmov    s0, #0.625
    fsub    s14, s11, s0
    fmul    s14, s14, s14           // squared height relative to eclipse
    fmov    s0, #1.25
    fsub    s15, s0, s11
    fmul    s15, s15, s15           // horizon haze
    mov     w7, #(WIDTH - 1)
    mov     w2, #0
.Lcross_pixel:
    add     w3, w2, w6
    cmp     w3, #0
    csel    w3, wzr, w3, lt
    cmp     w3, w7
    csel    w3, w7, w3, gt
    add     x4, x20, x3, lsl #3
    ldp     s17, s18, [x4]
    fcmp    s11, s18
    b.lt    .Lnear_peak
    fcmp    s11, s17
    b.lt    .Lfar_peak

    sub     w3, w3, #(WIDTH / 2)
    scvtf   s0, w3, #1
    LDF     s1, k_inv_180
    fmul    s0, s0, s1
    fsub    s0, s0, s10
    fmadd   s0, s0, s0, s14
    fsqrt   s0, s0
    fmov    s1, #0.34375
    fsub    s0, s0, s1
    // A dark disk against a peach sky. Two falloffs form a narrow
    // incandescent ring and a softer corona that pulses on the kick.
    LDF     s20, k_0_012
    LDF     s21, k_0_018
    LDF     s22, k_0_07
    fcmp    s0, #0.0
    b.lt    .Lcorona
    LDF     s1, k_0_42
    fmadd   s20, s15, s1, s20
    LDF     s1, k_0_07
    fmadd   s21, s15, s1, s21
    fmov    s1, #0.25
    fmadd   s22, s15, s1, s22
.Lcorona:
    fabs    s0, s0
    LDF     s1, k_0_012
    fadd    s1, s0, s1
    LDF     s2, k_0_035
    fdiv    s1, s2, s1
    fmul    s2, s1, s1
    fmov    s3, #0.5
    fmadd   s3, s9, s3, s3
    fmadd   s20, s1, s3, s20
    fadd    s20, s20, s2
    fmov    s3, #0.5
    fmadd   s21, s2, s3, s21
    fmov    s3, #0.25
    fmadd   s22, s2, s3, s22
    b       .Lcross_store
.Lfar_peak:
    fsub    s0, s17, s11
    LDF     s20, k_0_075
    LDF     s21, k_0_04
    LDF     s22, k_0_18
    b       .Lridge_rim
.Lnear_peak:
    fsub    s0, s18, s11
    LDF     s20, k_0_012
    LDF     s21, k_0_015
    LDF     s22, k_0_055
.Lridge_rim:
    LDF     s1, k_0_00018
    fmadd   s0, s0, s0, s1
    fdiv    s0, s1, s0
    LDF     s1, k_0_38
    fmadd   s21, s0, s1, s21
    fadd    s22, s22, s0
.Lcross_store:
    fmul    s20, s20, s12
    fmul    s21, s21, s12
    fmul    s22, s22, s12
    stp     s20, s21, [x19], #8
    str     s22, [x19], #4
    str     wzr, [x19], #4
    add     w2, w2, #1
    cmp     w2, #WIDTH
    b.lo    .Lcross_pixel
    add     w1, w1, #1
    cmp     w1, #HEIGHT
    b.lo    .Lcross_row
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

// ============================================================================
// TUNNEL — NEON DOJO WARP TUNNEL (Backgammon-Chevron Ribs + Core Glow)
// ============================================================================
.p2align 2
pass_neon_tunnel:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!

    add     x19, x28, #OFF_HDR

    // Dynamic Lissajous tunnel vanishing point cx(t), cy(t)
    LDF     s0, k_0_9
    fmul    s0, s8, s0
    bl      fast_sin
    LDF     s1, k_0_22
    fmul    s11, s0, s1             // s11 = cx
    fmov    s0, #1.25
    fmul    s0, s8, s0
    bl      fast_cos
    LDF     s1, k_0_16
    fmul    s12, s0, s1             // s12 = cy

    // Tunnel scroll & rotation
    LDF     s0, k_2_4
    fmul    s13, s8, s0             // s13 = z_scroll
    LDF     s0, k_0_45
    fmul    s14, s8, s0             // s14 = rot

    mov     w1, #0                  // pixel row
.Ltun_y:
    scvtf   s0, w1, #1
    LDF     s1, k_180
    fsub    s0, s0, s1
    LDF     s1, k_inv_180
    fmul    s0, s0, s1
    fsub    s15, s0, s12            // s15 = dy

    mov     w2, #0                  // pixel column
.Ltun_x:
    scvtf   s0, w2, #1
    LDF     s1, k_320
    fsub    s0, s0, s1
    LDF     s1, k_inv_180
    fmul    s0, s0, s1
    fsub    s16, s0, s11            // s16 = dx

    // r = sqrt(dx^2 + dy^2), z = 1.0 / (r + 0.055)
    fmul    s0, s16, s16
    fmadd   s0, s15, s15, s0
    fsqrt   s17, s0                 // s17 = r
    LDF     s0, k_0_055
    fadd    s0, s17, s0
    fmov    s1, #1.0
    fdiv    s18, s1, s0             // s18 = z

    // ang = atan2(dy, dx) + rot
    fmov    s0, s15
    fmov    s1, s16
    bl      fast_atan2
    fadd    s19, s0, s14            // ang + rot

    // Normalize angle into 12 backgammon sectors: sec = ang * (12 / 2pi)
    LDF     s0, k_12_over_tau
    fmul    s20, s19, s0            // sec_f
    frintm  s21, s20                // floor(sec)
    fsub    s22, s20, s21           // frac(sec) in [0, 1)
    fcvtzs  w3, s21                 // integer sector (even=cyan, odd=coral)

    // Backgammon triangle chevron along tunnel wall
    // chevron = abs(frac(sec) - 0.5) * 2.0
    fmov    s0, #0.5
    fsub    s1, s22, s0
    fabs    s1, s1
    fadd    s23, s1, s1             // chevron in [0, 1]

    // Z-rib pattern: u = frac(z * 0.72 + z_scroll + chevron * 0.42)
    LDF     s0, k_0_72
    fmadd   s0, s18, s0, s13
    LDF     s1, k_0_42
    fmadd   s0, s23, s1, s0
    frintm  s1, s0
    fsub    s0, s0, s1              // u in [0, 1)

    // Sharp neon rib ridge near u = 0 / 1
    fmov    s1, #0.5
    fsub    s0, s0, s1
    fabs    s0, s0
    fsub    s0, s1, s0              // dist to rib [0, 0.5]
    fmul    s0, s0, s0
    LDF     s1, k_0_0008
    fadd    s0, s0, s1
    LDF     s1, k_0_0016
    fdiv    s24, s1, s0             // HDR rib energy

    // Longitudinal spoke lines near sector edges (frac(sec) ~ 0)
    fmov    s1, #0.5
    fsub    s0, s22, s1
    fabs    s0, s0
    fsub    s0, s1, s0
    fmul    s0, s0, s0
    LDF     s1, k_0_002
    fadd    s0, s0, s1
    LDF     s1, k_0_0012
    fdiv    s0, s1, s0
    fadd    s24, s24, s0

    // Distance attenuation (darkens smoothly into depth, brightens near camera)
    LDF     s0, k_1_45
    fmul    s0, s17, s0
    fmov    s1, #1.5
    fminnm  s0, s0, s1
    fmul    s24, s24, s0

    // Beat pulse boost
    LDF     s0, k_0_95
    fmov    s1, #1.0
    fmadd   s0, s9, s0, s1
    fmul    s24, s24, s0

    // Sector color: even = Electric Cyan (0.08, 1.05, 1.45), odd = Hot Coral (1.45, 0.22, 0.58)
    tst     w3, #1
    b.ne    1f
    LDF     s25, k_0_08
    LDF     s26, k_1_05
    LDF     s27, k_1_45
    b       2f
1:  LDF     s25, k_1_45
    LDF     s26, k_0_22
    LDF     s27, k_0_58
2:  fmul    s25, s25, s24
    fmul    s26, s26, s24
    fmul    s27, s27, s24

    // Central vanishing-point HDR energy core: (0.045 + 0.04*kick) / (r^2 + 0.012)
    fmul    s0, s17, s17
    LDF     s1, k_0_012
    fadd    s0, s0, s1
    LDF     s1, k_0_045
    LDF     s2, k_0_04
    fmadd   s1, s9, s2, s1
    fdiv    s0, s1, s0
    LDF     s1, k_0_55
    fmadd   s25, s0, s1, s25
    LDF     s1, k_0_95
    fmadd   s26, s0, s1, s26
    LDF     s1, k_1_35
    fmadd   s27, s0, s1, s27

    stp     s25, s26, [x19], #8
    str     s27, [x19], #4
    str     wzr, [x19], #4

    add     w2, w2, #1
    cmp     w2, #WIDTH
    b.lt    .Ltun_x
    add     w1, w1, #1
    cmp     w1, #HEIGHT
    b.lt    .Ltun_y

    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

// ============================================================================
// PASS: ORBITING 3D HDR PLASMA BOKEH ORBS
// ============================================================================
.p2align 2
pass_tunnel_orbs:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!

    add     x19, x28, #OFF_HDR

    mov     w20, #0                 // 6 orbiting neon bokeh spheres
.Lorb_loop:
    scvtf   s0, w20
    LDF     s1, k_1_047             // 2pi / 6
    fmul    s10, s0, s1             // phase offset
    // Z cycles smoothly toward camera: z = 0.55 + 3.2 * (1 - frac(t*0.35 + i/6))
    LDF     s1, k_0_35
    LDF     s2, k_0_1667
    fmul    s2, s0, s2
    fmadd   s1, s8, s1, s2
    frintm  s2, s1
    fsub    s1, s1, s2              // 0..1
    fmov    s2, #1.0
    fsub    s1, s2, s1
    LDF     s2, k_3_2
    LDF     s3, k_0_55
    fmadd   s11, s1, s2, s3         // s11 = z (0.55 .. 3.75)

    // 3D orbit (ox, oy) projected to screen
    LDF     s1, k_1_4
    fmadd   s0, s8, s1, s10
    bl      fast_cos
    LDF     s1, k_0_72
    fmul    s0, s0, s1
    fdiv    s0, s0, s11
    LDF     s1, k_180
    LDF     s2, k_320
    fmadd   s12, s0, s1, s2         // screen cx

    LDF     s1, k_1_4
    fmadd   s0, s8, s1, s10
    bl      fast_sin
    LDF     s1, k_0_52
    fmul    s0, s0, s1
    fdiv    s0, s0, s11
    LDF     s1, k_180
    fmadd   s13, s0, s1, s1         // screen cy

    // Radius in pixels: rad = 36.0 / z
    LDF     s0, k_36
    fdiv    s14, s0, s11            // radius
    LDF     s0, k_64
    fminnm  s14, s14, s0

    // Project the sphere into framebuffer pixels before clipping.
    fadd    s12, s12, s12
    fadd    s13, s13, s13
    fadd    s14, s14, s14
    // Color: even = cyan, odd = coral-gold
    tst     w20, #1
    b.ne    1f
    LDF     s15, k_0_15
    LDF     s16, k_1_35
    LDF     s17, k_1_85
    b       2f
1:  LDF     s15, k_1_85
    LDF     s16, k_0_38
    LDF     s17, k_0_65
2:  bl      draw_glow
    add     w20, w20, #1
    cmp     w20, #6
    b.lt    .Lorb_loop

    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

// x19 = HDR, s12/s13 = center in pixels, s14 = radius, s15..17 = color.
// Clobbers x1..8, x17, s0..7, s18..19. Clip before computing addresses.
.p2align 2
draw_glow:
    fsub    s0, s12, s14
    fcvtzs  w1, s0                  // x0
    fadd    s0, s12, s14
    fcvtps  w2, s0                  // x1
    fsub    s0, s13, s14
    fcvtzs  w3, s0                  // y0
    fadd    s0, s13, s14
    fcvtps  w4, s0                  // y1
    cmp     w1, #0
    csel    w1, wzr, w1, lt
    cmp     w3, #0
    csel    w3, wzr, w3, lt
    mov     w5, #WIDTH
    cmp     w2, w5
    csel    w2, w5, w2, gt
    mov     w5, #HEIGHT
    cmp     w4, w5
    csel    w4, w5, w4, gt
    cmp     w1, w2
    b.ge    .Lglow_done
    cmp     w3, w4
    b.ge    .Lglow_done

    fmov    s0, #1.0
    fdiv    s18, s0, s14            // inv_rad

    mov     w5, w3                  // y
.Lorb_y:
    scvtf   s0, w5
    fsub    s0, s0, s13
    fmul    s0, s0, s18             // dy/r
    fmul    s19, s0, s0             // dy^2
    mov     w6, w1                  // x
.Lorb_x:
    scvtf   s0, w6
    fsub    s0, s0, s12
    fmul    s0, s0, s18
    fmadd   s0, s0, s0, s19         // d^2 in [0, 2]
    fmov    s1, #1.0
    fcmp    s0, s1
    b.ge    3f
    // Soft bokeh glow: (1 - d^2)^2 * 0.45 / (d^2 + 0.14)
    fsub    s2, s1, s0
    fmul    s2, s2, s2
    LDF     s3, k_0_14
    fadd    s3, s0, s3
    LDF     s4, k_0_45
    fmul    s2, s2, s4
    fdiv    s2, s2, s3
    mov     w7, #WIDTH
    madd    w7, w5, w7, w6
    add     x8, x19, x7, lsl #4
    ldp     s4, s5, [x8]
    ldr     s6, [x8, #8]
    fmadd   s4, s2, s15, s4
    fmadd   s5, s2, s16, s5
    fmadd   s6, s2, s17, s6
    stp     s4, s5, [x8]
    str     s6, [x8, #8]
3:  add     w6, w6, #1
    cmp     w6, w2
    b.lt    .Lorb_x
    add     w5, w5, #1
    cmp     w5, w4
    b.lt    .Lorb_y

.Lglow_done:
    ret

// Rotating (2,3) torus knot. The twelve strands wrap around a common
// centerline. Perspective changes both the projected size and the glow.
.p2align 2
pass_knot:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!
    add     x19, x28, #OFF_HDR

    // A soft violet glow behind the knot. The framebuffer is reused
    // between unrelated scenes, so every pixel gets a fresh background.
    mov     x3, x19
    mov     w1, #0
    LDF     s10, k_inv_180
    LDF     s11, k_0_055
    LDF     s12, k_0_14
    LDF     s13, k_0_025
.Lknot_y:
    sub     w2, w1, #(HEIGHT / 2)
    scvtf   s0, w2, #1
    fmul    s0, s0, s10
    fmov    s1, #0.75
    fmadd   s1, s0, s0, s1
    mov     w2, #0
.Lknot_x:
    sub     w4, w2, #(WIDTH / 2)
    scvtf   s0, w4, #1
    fmul    s0, s0, s10
    fmadd   s0, s0, s0, s1
    fmov    s2, #1.0
    fdiv    s0, s2, s0
    fmul    s2, s0, s11
    fmul    s3, s0, s13
    fmul    s4, s0, s12
    stp     s2, s3, [x3], #8
    str     s4, [x3], #4
    str     wzr, [x3], #4
    add     w2, w2, #1
    cmp     w2, #WIDTH
    b.lo    .Lknot_x
    add     w1, w1, #1
    cmp     w1, #HEIGHT
    b.lo    .Lknot_y

    fmov    s0, #0.875
    fmul    s0, s8, s0
    bl      fast_sin
    fmov    s1, #0.625
    fmul    s10, s0, s1             // sin(tilt)
    fmov    s1, #1.0
    fmsub   s1, s10, s10, s1
    fsqrt   s11, s1                 // cos(tilt)
    mov     w20, #0
.Lknot_sample:
    // Reuse the centerline and its azimuth for all strands at this u.
    scvtf   s20, w20, #10           // u = sample / 1024 turns
    fmov    s0, #2.0
    LDF     s1, k_0_12
    fmul    s1, s1, s8
    fmadd   s0, s20, s0, s1
    fmov    s21, s0
    bl      fast_sin_phase
    fmov    s22, s0
    fmov    s1, #0.25
    fadd    s0, s21, s1
    bl      fast_sin_phase
    fmov    s21, s0                 // s21,s22 = cos,sin of azimuth
    fmov    s1, #3.0
    fmul    s0, s20, s1
    fmov    s23, s0
    bl      fast_sin_phase
    fmov    s1, #0.25
    fmul    s24, s0, s1             // z
    fadd    s0, s23, s1
    bl      fast_sin_phase
    fmov    s1, #0.25
    fmov    s2, #0.53125
    fmadd   s23, s0, s1, s2         // radius
    fmov    s0, #7.0
    fmov    s1, #0.3125
    fmul    s1, s8, s1
    fmadd   s25, s20, s0, s1        // strand twist and travel
    mov     w21, #0
.Lknot_strand:
    scvtf   s0, w21
    LDF     s1, k_inv_12
    fmadd   s26, s0, s1, s25
    fmov    s0, s26
    bl      fast_sin_phase
    LDF     s1, k_0_085
    fmadd   s27, s0, s1, s24
    fmov    s0, #0.25
    fadd    s0, s26, s0
    bl      fast_sin_phase
    LDF     s1, k_0_085
    fmadd   s26, s0, s1, s23
    fmul    s12, s26, s21           // x
    fmul    s13, s26, s22           // y
    fmul    s0, s27, s11
    fmadd   s0, s13, s10, s0        // rotated z
    fmul    s13, s13, s11
    fmsub   s13, s27, s10, s13      // rotated y

    fmov    s1, #0.375
    fmov    s2, #1.0
    fmadd   s1, s0, s1, s2
    fdiv    s1, s2, s1              // perspective
    LDF     s2, k_knot_width
    fmul    s2, s2, s1
    LDF     s3, k_640
    fmadd   s12, s12, s2, s3
    LDF     s2, k_knot_height
    fmul    s2, s2, s1
    LDF     s3, k_360
    fmadd   s13, s13, s2, s3
    fmov    s2, #2.0
    fmov    s3, #3.75
    fmadd   s14, s9, s2, s3
    fmul    s14, s14, s1
    // Keep individual strands visible where the loops cross.
    fmul    s1, s1, s1
    fmov    s2, #0.4375
    fmul    s1, s1, s2
    cmp     w21, #6
    b.hs    .Lknot_warm
    LDF     s15, k_0_08
    fmov    s16, #1.125
    fmov    s17, #2.0
    b       .Lknot_color
.Lknot_warm:
    fmov    s15, #2.0
    fmov    s16, #0.25
    fmov    s17, #0.625
.Lknot_color:
    fmul    s15, s15, s1
    fmul    s16, s16, s1
    fmul    s17, s17, s1
    // A bright bead travels around the first strand every four seconds.
    cbnz    w21, .Lknot_draw
    fmov    s1, #0.25
    fmsub   s0, s8, s1, s20
    frintn  s1, s0
    fsub    s0, s0, s1
    fabs    s0, s0
    LDF     s1, k_0_012
    fcmp    s0, s1
    b.hs    .Lknot_draw
    fmov    s1, #3.0
    fmul    s14, s14, s1
    fmov    s15, #1.5
.Lknot_draw:
    bl      draw_glow
    add     w21, w21, #1
    cmp     w21, #12
    b.lo    .Lknot_strand
    add     w20, w20, #1
    cmp     w20, #1024
    b.lo    .Lknot_sample

    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

// ============================================================================
// ARENA — NEON BACKGAMMON ARENA (Perspective Board, 24 Points,
//         Animated Luminous Checkers, Harmonic Ripple Waves & Aurora Sky)
// ============================================================================
.p2align 2
pass_bg_arena:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!

    add     x19, x28, #OFF_HDR

    // Both checkers use the same horizontal displacement, mirrored about u=0.
    LDF     s0, k_1_57
    fmul    s0, s8, s0
    bl      fast_sin
    LDF     s1, k_0_45
    fmul    s10, s0, s1

    // Gentle camera yaw pan across arena
    fmov    s0, #0.5
    fmul    s0, s8, s0
    bl      fast_sin
    LDF     s1, k_0_22
    fmul    s11, s0, s1             // s11 = pan_x

    mov     w1, #0                  // pixel row
.Lbg_y:
    cmp     w1, #(142 * SCALE)
    b.ge    .Lbg_plane_row

    // --- UPPER COSMIC AURORA SKY (y < 142) ---
    mov     w2, #(142 * SCALE)
    sub     w2, w2, w1
    scvtf   s12, w2, #1
    LDF     s0, k_inv_142
    fmul    s12, s12, s0            // h in (0..1]
    fmov    s0, #-3.5
    fmul    s0, s12, s0
    bl      fast_exp
    fmov    s13, s0                 // horizon glow
    mov     w2, #0
.Lbg_sky_x:
    scvtf   s0, w2, #1
    LDF     s1, k_320
    fsub    s0, s0, s1
    LDF     s1, k_inv_180
    fmul    s14, s0, s1             // nx
    // Aurora ribbon: sin(nx*3.0 - t*1.25)
    fmov    s0, #3.0
    fmul    s0, s14, s0
    fmov    s1, #1.25
    fmsub   s0, s8, s1, s0
    bl      fast_sin
    LDF     s1, k_0_18
    LDF     s2, k_0_45
    fmadd   s0, s0, s1, s2
    fsub    s0, s12, s0
    fabs    s0, s0
    LDF     s1, k_0_07
    fadd    s0, s0, s1
    LDF     s1, k_0_018
    fdiv    s0, s1, s0
    fmul    s0, s0, s0
    LDF     s1, k_0_015
    LDF     s2, k_0_035
    LDF     s3, k_0_09
    fmov    s4, #0.25
    fmadd   s1, s13, s4, s1
    LDF     s4, k_0_45
    fmadd   s2, s13, s4, s2
    LDF     s4, k_0_68
    fmadd   s3, s13, s4, s3
    fmov    s4, #1.25
    fmadd   s1, s0, s4, s1
    LDF     s4, k_0_45
    fmadd   s2, s0, s4, s2
    LDF     s4, k_1_45
    fmadd   s3, s0, s4, s3
    stp     s1, s2, [x19], #8
    str     s3, [x19], #4
    str     wzr, [x19], #4
    add     w2, w2, #1
    cmp     w2, #WIDTH
    b.lt    .Lbg_sky_x
    b       .Lbg_y_next

    // --- PERSPECTIVE NEON BACKGAMMON BOARD PLANE (y >= 142) ---
.Lbg_plane_row:
    sub     w2, w1, #(136 * SCALE)
    scvtf   s0, w2, #1
    LDF     s1, k_inv_180
    fmul    s0, s0, s1
    LDF     s1, k_0_88
    fdiv    s12, s1, s0             // s12 = z (board depth ~0.7 .. 20)
    // Fog
    LDF     s0, k_neg0_14
    fmul    s0, s12, s0
    bl      fast_exp
    fmov    s13, s0                 // fog
    // Board v coordinate in [0, 1] when z in [0.95, 3.35]
    LDF     s0, k_0_95
    fsub    s0, s12, s0
    LDF     s1, k_inv_2_4
    fmul    s14, s0, s1             // s14 = bv in [0..1] on board

    mov     w2, #0
.Lbg_gnd_x:
    scvtf   s0, w2, #1
    LDF     s1, k_320
    fsub    s0, s0, s1
    LDF     s1, k_inv_180
    fmul    s0, s0, s1
    fmul    s15, s0, s12
    fadd    s15, s15, s11           // s15 = u (world x)

    // Base dark cosmic grid outside board
    LDF     s22, k_0_015
    LDF     s23, k_0_028
    LDF     s24, k_0_055

    // Check if inside Backgammon Board: |u| <= 1.56 && bv in [0, 1]
    fabs    s16, s15
    LDF     s0, k_1_56
    fcmp    s16, s0
    b.gt    .Lbg_outside
    fcmp    s14, #0.0
    b.lt    .Lbg_outside
    fmov    s0, #1.0
    fcmp    s14, s0
    b.gt    .Lbg_outside

    // --- INSIDE THE NEON BACKGAMMON BOARD ---
    // Normalize u into [-1, 1] -> bu = u / 1.56
    LDF     s0, k_inv_1_56
    fmul    s17, s15, s0            // bu in [-1, 1]
    fabs    s18, s17                // |bu| in [0, 1]

    // Subtle board obsidian fill + harmonic concentric beat wave
    fmov    s0, #0.5
    fsub    s1, s14, s0             // bv - 0.5
    fmul    s0, s17, s17
    fmadd   s0, s1, s1, s0
    fsqrt   s19, s0                 // dist from board center
    fmov    s0, #14.0
    fmul    s0, s19, s0
    fmov    s1, #6.0
    fmsub   s0, s8, s1, s0
    bl      fast_sin
    fmov    s1, wzr
    fmaxnm  s0, s0, s1
    fmul    s0, s0, s0
    LDF     s1, k_0_16
    fmul    s0, s0, s1
    fmov    s1, #0.25
    fmadd   s22, s0, s1, s22
    LDF     s1, k_0_85
    fmadd   s23, s0, s1, s23
    fmov    s1, #1.25
    fmadd   s24, s0, s1, s24

    // Outer frame & central bar neon glow (|bu| ~ 1.0, |bu| < 0.045, bv ~ 0 or 1)
    fmov    s0, #1.0
    fsub    s1, s0, s18             // dist to side border
    fminnm  s2, s14, s0
    fsub    s3, s0, s14
    fminnm  s2, s2, s3              // dist to top/bottom border
    fminnm  s1, s1, s2
    fminnm  s1, s1, s18             // also central bar at bu == 0
    fmul    s1, s1, s1
    LDF     s2, k_0_00035
    fadd    s1, s1, s2
    LDF     s2, k_0_0008
    fdiv    s1, s2, s1
    fmov    s2, #0.25
    fmadd   s22, s1, s2, s22
    LDF     s2, k_1_15
    fmadd   s23, s1, s2, s23
    LDF     s2, k_1_55
    fmadd   s24, s1, s2, s24

    // 24 Backgammon Triangular Points (6 per quadrant, |bu| in [0.06, 0.96])
    LDF     s0, k_0_06
    fcmp    s18, s0
    b.lt    .Lbg_checkers
    LDF     s0, k_0_96
    fcmp    s18, s0
    b.gt    .Lbg_checkers
    // Map [0.06..0.96] -> 6 points: p_f = (|bu| - 0.06) * (6 / 0.90)
    LDF     s0, k_0_06
    fsub    s0, s18, s0
    LDF     s1, k_6_6667
    fmul    s0, s0, s1              // 0..6
    frintm  s1, s0
    fcvtzs  w3, s1                  // point idx 0..5
    fsub    s2, s0, s1              // frac in [0..1]
    fmov    s3, #0.5
    fsub    s2, s2, s3
    fabs    s2, s2
    fadd    s2, s2, s2              // 0 at center of triangle, 1 at base corners
    // Distance from near/far edge: edge_v = min(bv, 1 - bv)
    fmov    s3, #1.0
    fsub    s4, s3, s14
    fminnm  s4, s14, s4             // 0 at edge, 0.5 at middle
    // Triangle condition: edge_v < 0.42 * (1 - s2)
    fsub    s5, s3, s2
    LDF     s6, k_0_42
    fmul    s5, s5, s6
    fsub    s6, s5, s4              // > 0 inside triangle
    fcmp    s6, #0.0
    b.le    .Lbg_checkers
    // Glowing triangle edge + soft fill
    // Edge highlight when s6 is small
    fmul    s7, s6, s6
    LDF     s0, k_0_00055
    fadd    s7, s7, s0
    LDF     s0, k_0_0009
    fdiv    s7, s0, s7
    LDF     s0, k_0_14
    fadd    s7, s7, s0
    // Alternate colors by (point_idx ^ (bv > 0.5))
    fmov    s0, #0.5
    fcmp    s14, s0
    cinc    w3, w3, gt
    tst     w3, #1
    b.ne    1f
    // Cyan point
    LDF     s0, k_0_12
    fmadd   s22, s7, s0, s22
    LDF     s0, k_0_95
    fmadd   s23, s7, s0, s23
    LDF     s0, k_1_35
    fmadd   s24, s7, s0, s24
    b       .Lbg_checkers
1:  // Coral-magenta point
    LDF     s0, k_1_35
    fmadd   s22, s7, s0, s22
    LDF     s0, k_0_22
    fmadd   s23, s7, s0, s23
    LDF     s0, k_0_52
    fmadd   s24, s7, s0, s24

.Lbg_checkers:
    // Cyan checker at (displacement, 0.24).
    fsub    s1, s17, s10
    LDF     s2, k_0_24
    fsub    s2, s14, s2
    fmul    s1, s1, s1
    fmadd   s1, s2, s2, s1
    fsqrt   s1, s1
    LDF     s2, k_0_075
    fsub    s3, s1, s2
    fabs    s3, s3                  // ring distance
    fmul    s3, s3, s3
    LDF     s4, k_0_00018
    fadd    s3, s3, s4
    LDF     s4, k_0_00075
    fdiv    s3, s4, s3
    LDF     s4, k_0_18
    fmadd   s22, s3, s4, s22
    LDF     s4, k_1_45
    fmadd   s23, s3, s4, s23
    LDF     s4, k_1_85
    fmadd   s24, s3, s4, s24
    // Coral checker at (-displacement, 0.76).
    fadd    s1, s17, s10
    LDF     s2, k_0_76
    fsub    s2, s14, s2
    fmul    s1, s1, s1
    fmadd   s1, s2, s2, s1
    fsqrt   s1, s1
    LDF     s2, k_0_075
    fsub    s3, s1, s2
    fabs    s3, s3
    fmul    s3, s3, s3
    LDF     s4, k_0_00018
    fadd    s3, s3, s4
    LDF     s4, k_0_00075
    fdiv    s3, s4, s3
    LDF     s4, k_1_85
    fmadd   s22, s3, s4, s22
    LDF     s4, k_0_28
    fmadd   s23, s3, s4, s23
    LDF     s4, k_0_62
    fmadd   s24, s3, s4, s24
    b       .Lbg_gnd_store

.Lbg_outside:
    // Subtle dark cyan grid surrounding the floating arena
    frintm  s0, s15
    fsub    s0, s15, s0
    fmov    s1, #0.5
    fsub    s0, s0, s1
    fabs    s0, s0
    fsub    s0, s1, s0
    fmul    s0, s0, s0
    LDF     s1, k_0_0008
    fadd    s0, s0, s1
    LDF     s1, k_0_00035
    fdiv    s0, s1, s0
    fmul    s0, s0, s13
    LDF     s1, k_0_65
    fmadd   s23, s0, s1, s23
    LDF     s1, k_0_95
    fmadd   s24, s0, s1, s24

.Lbg_gnd_store:
    stp     s22, s23, [x19], #8
    str     s24, [x19], #4
    str     wzr, [x19], #4
    add     w2, w2, #1
    cmp     w2, #WIDTH
    b.lt    .Lbg_gnd_x

.Lbg_y_next:
    add     w1, w1, #1
    cmp     w1, #HEIGHT
    b.lt    .Lbg_y

    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

// ============================================================================
// PASS: FLOATING GLOWING 3-1 NEON DICE
// ============================================================================
.p2align 2
pass_dice_31:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!

    add     x19, x28, #OFF_HDR

    // Floating bob animation
    fmov    s0, #2.5
    fmul    s0, s8, s0
    bl      fast_sin
    fmov    s1, #8.0
    LDF     s2, k_88
    fmadd   s10, s0, s1, s2         // die_cy ~ 88 +- 8

    // Draw 2 dice: Left die (3-pip) at cx=276, Right die (1-pip) at cx=364
    // Size half-width = 22px, bounding box y in [44..132], x in [236..404]
    mov     w1, #(44 * SCALE)
.Ldice_y:
    scvtf   s0, w1, #1
    fsub    s11, s0, s10            // dy
    mov     w2, #(236 * SCALE)
.Ldice_x:
    // Test left die (cx=276, w3=0) vs right die (cx=364, w3=1)
    mov     w3, #0
    LDF     s12, k_276
    cmp     w2, #(320 * SCALE)
    b.lt    1f
    mov     w3, #1
    LDF     s12, k_364
1:  scvtf   s0, w2, #1
    fsub    s12, s0, s12            // dx
    // Rounded box SDF: half=22, r=5
    fabs    s0, s12
    fabs    s1, s11
    fmov    s2, #17.0
    fsub    s0, s0, s2
    fsub    s1, s1, s2
    fmov    s3, wzr
    fmaxnm  s4, s0, s3
    fmaxnm  s5, s1, s3
    fmul    s4, s4, s4
    fmadd   s4, s5, s5, s4
    fsqrt   s4, s4
    fmaxnm  s5, s0, s1
    fminnm  s5, s5, s3
    fadd    s4, s4, s5
    fmov    s5, #5.0
    fsub    s13, s4, s5             // signed dist to die border

    // Neon rim glow around die border: 2.2 / (d^2 + 1.5)
    fmul    s0, s13, s13
    fmov    s1, #1.5
    fadd    s0, s0, s1
    LDF     s1, k_2_2
    fdiv    s14, s1, s0

    // Pips inside die (when s13 < 0)
    fmov    s15, wzr                // pip glow
    fcmp    s13, #0.0
    b.ge    .Ldice_write
    // Center pip (present on BOTH 3-die and 1-die)
    fmul    s0, s12, s12
    fmadd   s0, s11, s11, s0
    fmov    s1, #14.0
    fcmp    s0, s1
    b.gt    2f
    fmov    s15, #4.5
2:  cbnz    w3, .Ldice_write        // right die is 1-pip only
    // Left die extra diagonal pips at (-10, -10) and (+10, +10)
    fmov    s1, #10.0
    fadd    s2, s12, s1
    fadd    s3, s11, s1
    fmul    s0, s2, s2
    fmadd   s0, s3, s3, s0
    fmov    s4, #14.0
    fcmp    s0, s4
    b.gt    3f
    fmov    s15, #4.5
3:  fsub    s2, s12, s1
    fsub    s3, s11, s1
    fmul    s0, s2, s2
    fmadd   s0, s3, s3, s0
    fcmp    s0, s4
    b.gt    .Ldice_write
    fmov    s15, #4.5

.Ldice_write:
    mov     w4, #WIDTH
    madd    w4, w1, w4, w2
    add     x5, x19, x4, lsl #4
    ldp     s4, s5, [x5]
    ldr     s6, [x5, #8]
    // Dark translucent glass body inside die
    fcmp    s13, #0.0
    b.ge    4f
    LDF     s0, k_0_35
    fmul    s4, s4, s0
    fmul    s5, s5, s0
    fmul    s6, s6, s0
4:  // Left die rim = Cyan, Right die rim = Coral-Magenta
    cbnz    w3, 5f
    LDF     s0, k_0_18
    fmadd   s4, s14, s0, s4
    fmov    s0, #1.25
    fmadd   s5, s14, s0, s5
    LDF     s0, k_1_65
    fmadd   s6, s14, s0, s6
    b       6f
5:  LDF     s0, k_1_65
    fmadd   s4, s14, s0, s4
    LDF     s0, k_0_28
    fmadd   s5, s14, s0, s5
    LDF     s0, k_0_62
    fmadd   s6, s14, s0, s6
6:  // Add white-hot glowing pips
    fadd    s4, s4, s15
    fadd    s5, s5, s15
    fadd    s6, s6, s15
    stp     s4, s5, [x5]
    str     s6, [x5, #8]

    add     w2, w2, #1
    cmp     w2, #(404 * SCALE)
    b.lt    .Ldice_x
    add     w1, w1, #1
    cmp     w1, #(132 * SCALE)
    b.lt    .Ldice_y

    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

// ============================================================================
// TITLE — "NEONDOJO" VECTOR SDF WORDMARK + WATER REFLECTION
// Dual-tone Electric Cyan ("NEON") + Hot Coral-Magenta ("DOJO"), white-hot
// neon tube core, animated ignition flicker, diagonal sheen, mirrored rippled
// reflection on the horizon floor below, and neon underline bar.
// ============================================================================
.p2align 2
pass_neondojo_wordmark:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!
    stp     x23, x24, [sp, #-16]!

    add     x19, x28, #OFF_HDR

    LDF     s0, k_title_time
    fsub    s11, s8, s0             // seconds since the reveal

    // Sweeping specular sheen X position in wordmark coords [-6..+6] every 4s
    fmov    s0, #0.25
    fmul    s0, s11, s0
    frintm  s1, s0
    fsub    s0, s0, s1              // 0..1
    fmov    s1, #18.0
    fmov    s2, #-9.0
    fmadd   s12, s0, s1, s2         // s12 = sheen_x

    // Wordmark layout in design points:
    //   8 letters, total width 10.45 units * 46 px/unit = 480.7 px -> x in [80..560]
    //   Letter height 1.6 units * 46 = 73.6 px -> y in [112..186], baseline at y=186
    //   Horizon at y=204 -> mirrored reflection spans y in [218..310]
    mov     w1, #(72 * SCALE)                 // y
.Lwm_y:
    // Determine if main wordmark (y <= 204) or mirrored reflection (y > 204)
    fmov    s13, #1.0               // refl_atten = 1.0
    fmov    s14, wzr                // x_ripple = 0
    scvtf   s15, w1, #1
    cmp     w1, #(204 * SCALE)
    b.le    1f
    // Reflection: mirror around y=204 -> y_eff = 408 - y
    mov     w2, #(408 * SCALE)
    sub     w2, w2, w1
    scvtf   s15, w2, #1
    // Fade reflection by distance from horizon
    sub     w2, w1, #(204 * SCALE)
    scvtf   s0, w2, #1
    LDF     s1, k_inv_120
    fmul    s0, s0, s1
    fmov    s1, #1.0
    fsub    s0, s1, s0
    fmov    s1, wzr
    fmaxnm  s0, s0, s1
    LDF     s1, k_0_38
    fmul    s13, s0, s1             // refl_atten
    // Horizontal water ripple
    scvtf   s0, w1, #1
    LDF     s1, k_0_42
    fmul    s0, s0, s1
    fmov    s1, #6.0
    fmsub   s0, s8, s1, s0
    bl      fast_sin
    LDF     s1, k_0_07
    fmul    s14, s0, s1             // ripple in wordmark units
1:
    // wy = (186.0 - y_eff) / 46.0 (0 = baseline, 1.6 = top of letters)
    LDF     s0, k_186
    fsub    s0, s0, s15
    LDF     s1, k_inv_46
    fmul    s15, s0, s1             // s15 = wy

    // Quick vertical reject if wy outside [-0.75, 2.35]
    fmov    s0, #-0.75
    fcmp    s15, s0
    b.lt    .Lwm_y_next
    LDF     s0, k_2_35
    fcmp    s15, s0
    b.gt    .Lwm_y_next

    mov     w2, #(24 * SCALE)                 // x
.Lwm_x:
    // wx = (x - 320.0) / 46.0 + x_ripple (wordmark spans [-5.225, +5.225])
    scvtf   s0, w2, #1
    LDF     s1, k_320
    fsub    s0, s0, s1
    LDF     s1, k_inv_46
    fmul    s0, s0, s1
    fadd    s16, s0, s14            // s16 = wx

    // Track closest distance to CYAN letters (0..3: NEON) and CORAL letters (4..7: DOJO)
    LDF     s17, k_100              // d_cyan
    LDF     s18, k_100              // d_coral

    // Loop over 8 letters using compact glyph descriptor table
    LEA     x20, wordmark_letters
    LEA     x21, wordmark_segs
    mov     w22, #0                 // letter idx 0..7
.Lwm_let_loop:
    // Letter origin lx = -5.225 + idx * 1.35
    scvtf   s0, w22
    LDF     s1, k_1_35
    LDF     s2, k_neg5_225
    fmadd   s19, s0, s1, s2         // lx
    fsub    s20, s16, s19           // local_x = wx - lx

    // Fast horizontal AABB reject: skip letter if local_x < -0.55 or > 1.55
    LDF     s0, k_neg0_55
    fcmp    s20, s0
    b.lt    .Lwm_let_skip
    LDF     s0, k_1_55
    fcmp    s20, s0
    b.gt    .Lwm_let_skip

    // Check staggered neon ignition reveal: ignite_t = idx * 0.14
    scvtf   s0, w22
    LDF     s1, k_0_14
    fmul    s0, s0, s1
    fcmp    s11, s0
    b.lt    .Lwm_let_skip

    // Load (seg_offset, seg_count) for this letter
    add     x3, x20, x22, lsl #2
    ldrh    w23, [x3]
    ldrh    w24, [x3, #2]
    add     x23, x21, x23, lsl #4   // ptr to letter's segments (16 B each)

.Lwm_seg_loop:
    fmov    s0, s20                 // local_x
    fmov    s1, s15                 // wy
    ldp     s2, s3, [x23], #8
    ldp     s4, s5, [x23], #8
    bl      sd_segment
    cmp     w22, #4
    b.ge    2f
    fminnm  s17, s17, s0            // NEON (cyan)
    b       3f
2:  fminnm  s18, s18, s0            // DOJO (coral-magenta)
3:  subs    w24, w24, #1
    b.ne    .Lwm_seg_loop

.Lwm_let_skip:
    add     w22, w22, #1
    cmp     w22, #8
    b.lt    .Lwm_let_loop

    // Also evaluate sleek neon underline accent bar at wy = -0.26, wx in [-5.1, +5.1]
    fmov    s0, s16
    fmov    s1, s15
    LDF     s2, k_neg5_1
    LDF     s3, k_neg0_26
    LDF     s4, k_5_1
    LDF     s5, k_neg0_26
    bl      sd_segment
    // Split underline color: left half cyan, right half coral
    fcmp    s16, #0.0
    b.ge    4f
    fminnm  s17, s17, s0
    b       5f
4:  fminnm  s18, s18, s0
5:
    // Quick skip if far from both cyan & coral tubes
    fminnm  s0, s17, s18
    LDF     s1, k_0_65
    fcmp    s0, s1
    b.gt    .Lwm_x_next

    // Tube intensity falls off with distance to the nearest stroke.
    //   outer halo = 1.15 * exp(-d * 9.5)   (real Gaussian bloom adds wide aura)
    //   inner core = 4.50 * exp(-d * 34.0)  (white-hot neon tube)
    fsub    s0, s16, s12
    fsub    s0, s0, s15             // diagonal sheen coord
    fabs    s0, s0
    LDF     s1, k_0_35
    fadd    s0, s0, s1
    fdiv    s0, s1, s0
    fmul    s0, s0, s0              // sheen in (0..1]
    LDF     s1, k_0_85
    fmov    s2, #1.0
    fmadd   s19, s0, s1, s2         // sheen_mul = 1 + 0.85*sheen
    // Beat kick + reveal flash boost
    LDF     s1, k_0_38
    fmadd   s19, s9, s1, s19
    fmul    s19, s19, s13           // apply reflection attenuation

    // Cyan tube intensity (s20 = seamless exp halo, s21 = core)
    fmov    s0, #-9.5
    fmul    s0, s17, s0
    bl      fast_exp
    LDF     s1, k_1_15
    fmul    s20, s0, s1
    fmul    s20, s20, s19
    LDF     s0, k_neg34
    fmul    s0, s17, s0
    bl      fast_exp
    fmov    s1, #4.5
    fmul    s21, s0, s1
    fmul    s21, s21, s19

    // Coral-magenta tube intensity (s22 = seamless exp halo, s23 = core)
    fmov    s0, #-9.5
    fmul    s0, s18, s0
    bl      fast_exp
    LDF     s1, k_1_15
    fmul    s22, s0, s1
    fmul    s22, s22, s19
    LDF     s0, k_neg34
    fmul    s0, s18, s0
    bl      fast_exp
    fmov    s1, #4.5
    fmul    s23, s0, s1
    fmul    s23, s23, s19

    // Composite additively into HDR buffer
    mov     w3, #WIDTH
    madd    w3, w1, w3, w2
    add     x4, x19, x3, lsl #4
    ldp     s4, s5, [x4]
    ldr     s6, [x4, #8]

    // Cyan halo (0.08, 1.08, 1.55) + white-hot core
    LDF     s0, k_0_08
    fmadd   s4, s20, s0, s4
    LDF     s0, k_1_08
    fmadd   s5, s20, s0, s5
    LDF     s0, k_1_55
    fmadd   s6, s20, s0, s6
    fmov    s0, #0.75
    fmadd   s4, s21, s0, s4
    fadd    s5, s5, s21
    fadd    s6, s6, s21

    // Coral-Magenta halo (1.55, 0.24, 0.62) + white-hot core
    LDF     s0, k_1_55
    fmadd   s4, s22, s0, s4
    LDF     s0, k_0_24
    fmadd   s5, s22, s0, s5
    LDF     s0, k_0_62
    fmadd   s6, s22, s0, s6
    fadd    s4, s4, s23
    fmov    s0, #0.75
    fmadd   s5, s23, s0, s5
    LDF     s0, k_0_85
    fmadd   s6, s23, s0, s6

    stp     s4, s5, [x4]
    str     s6, [x4, #8]

.Lwm_x_next:
    add     w2, w2, #1
    cmp     w2, #(616 * SCALE)
    b.lt    .Lwm_x
.Lwm_y_next:
    add     w1, w1, #1
    cmp     w1, #(328 * SCALE)
    b.lt    .Lwm_y

    ldp     x23, x24, [sp], #16
    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

// ============================================================================
// PASS: DRIFTING GLOWING NEON EMBERS (title and knot overlay)
// ============================================================================
.p2align 2
pass_embers:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!
    add     x19, x28, #OFF_STARS
    add     x19, x19, #(STAR_COUNT * 16)
    add     x20, x28, #OFF_HDR

    mov     w1, #0                  // 96 rising glowing embers
.Lemb_loop:
    ldp     s13, s15, [x19], #8      // s13=rx, s15=ry (preserved across fast_sin)
    ldp     s2,  s14, [x19], #8     // s2=speed, s14=color_sel
    // Rise upward: y_f = 1 - frac(ry + t * (0.04 + 0.06*speed))
    LDF     s4, k_0_06
    LDF     s5, k_0_04
    fmadd   s4, s2, s4, s5
    fmadd   s15, s8, s4, s15
    frintm  s4, s15
    fsub    s15, s15, s4
    fmov    s4, #1.0
    fsub    s15, s4, s15
    // Gentle horizontal sway
    LDF     s4, k_1_4
    LDF     s5, k_tau
    fmul    s5, s13, s5
    fmadd   s0, s8, s4, s5
    bl      fast_sin
    LDF     s4, k_0_02
    fmadd   s0, s0, s4, s13
    LDF     s4, k_634
    fmul    s0, s0, s4
    fcvtzs  w2, s0, #1
    add     w2, w2, #3
    cmp     w2, #2
    b.lt    .Lemb_next
    cmp     w2, #(WIDTH - 3)
    b.gt    .Lemb_next
    LDF     s4, k_354
    fmul    s15, s15, s4
    fcvtzs  w3, s15, #1
    add     w3, w3, #3
    // Horizontal three-pixel spark (center bright, neighbors 0.42x)
    LDF     s6, k_2_4               // intensity
    fmov    s4, #0.5
    fcmp    s14, s4
    b.gt    1f
    LDF     s10, k_0_15
    fmov    s11, #1.25
    LDF     s12, k_1_65
    b       2f
1:  LDF     s10, k_1_65
    LDF     s11, k_0_32
    LDF     s12, k_0_62
2:  fmul    s10, s10, s6
    fmul    s11, s11, s6
    fmul    s12, s12, s6
    mov     w4, #WIDTH
    madd    w4, w3, w4, w2
    add     x5, x20, x4, lsl #4
    // Center pixel
    ldp     s4, s5, [x5]
    ldr     s6, [x5, #8]
    fadd    s4, s4, s10
    fadd    s5, s5, s11
    fadd    s6, s6, s12
    stp     s4, s5, [x5]
    str     s6, [x5, #8]
    // Left & right halo neighbors (0.42x)
    LDF     s7, k_0_42
    fmul    s10, s10, s7
    fmul    s11, s11, s7
    fmul    s12, s12, s7
    sub     x6, x5, #16
    ldp     s4, s5, [x6]
    ldr     s6, [x6, #8]
    fadd    s4, s4, s10
    fadd    s5, s5, s11
    fadd    s6, s6, s12
    stp     s4, s5, [x6]
    str     s6, [x6, #8]
    add     x6, x5, #16
    ldp     s4, s5, [x6]
    ldr     s6, [x6, #8]
    fadd    s4, s4, s10
    fadd    s5, s5, s11
    fadd    s6, s6, s12
    stp     s4, s5, [x6]
    str     s6, [x6, #8]
.Lemb_next:
    add     w1, w1, #1
    cmp     w1, #EMBER_COUNT
    b.lt    .Lemb_loop
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

// ============================================================================
// SEPARABLE HDR BLOOM PASS (NEON SIMD)
// 1. Downsample 1280x720 -> 320x180 with bright-pass threshold (0.52)
// 2. Two iterations of separable 7-tap Gaussian H + V blur in NEON (v0.4s)
// ============================================================================
.p2align 2
pass_hdr_bloom:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!

    add     x19, x28, #OFF_HDR
    add     x20, x28, #OFF_BLOOMA
    add     x21, x28, #OFF_BLOOMB

    // Step 1: 4x4 downsample + soft bright-pass extract -> Bloom A
    fmov    s0, #0.25
    dup     v16.4s, v0.s[0]         // 0.25 (average 4 tapped samples)
    LDF     s0, k_0_52
    dup     v17.4s, v0.s[0]         // bright-pass threshold 0.52
    movi    v18.4s, #0

    mov     w1, #0                  // bloom row
.Lbl_ds_y:
    lsl     w2, w1, #2              // y = by * 4
    mov     w3, #WIDTH
    mul     w2, w2, w3
    add     x4, x19, x2, lsl #4     // row y
    add     x5, x4, #(WIDTH * 2 * 16) // row y+2
    mov     w6, #BW
    mul     w6, w1, w6
    add     x7, x20, x6, lsl #4     // dst row

    mov     w8, #0                  // bloom column
.Lbl_ds_x:
    // Sample 2x2 strided sub-quad inside 4x4 cell in NEON
    ldr     q0, [x4]
    ldr     q1, [x4, #32]
    ldr     q2, [x5]
    ldr     q3, [x5, #32]
    fadd    v0.4s, v0.4s, v1.4s
    fadd    v2.4s, v2.4s, v3.4s
    fadd    v0.4s, v0.4s, v2.4s
    fmul    v0.4s, v0.4s, v16.4s
    fsub    v0.4s, v0.4s, v17.4s
    fmaxnm  v0.4s, v0.4s, v18.4s    // max(0, avg - threshold)
    str     q0, [x7], #16
    add     x4, x4, #64
    add     x5, x5, #64
    add     w8, w8, #1
    cmp     w8, #BW
    b.lt    .Lbl_ds_x

    add     w1, w1, #1
    cmp     w1, #BH
    b.lt    .Lbl_ds_y

    // Step 2: 2 iterations of separable 7-tap Gaussian blur (weights 1,3,6,8,6,3,1 / 28)
    LDF     s0, k_w0
    dup     v20.4s, v0.s[0]         // 8/28
    LDF     s0, k_w1
    dup     v21.4s, v0.s[0]         // 6/28
    LDF     s0, k_w2
    dup     v22.4s, v0.s[0]         // 3/28
    LDF     s0, k_w3
    dup     v23.4s, v0.s[0]         // 1/28

    mov     w22, #2                 // 2 full H+V blur passes for wide cinematic glow
.Lbl_iter:
    // --- Horizontal Blur: Bloom A -> Bloom B ---
    mov     w1, #0
.Lbl_h_y:
    mov     w2, #BW
    mul     w2, w1, w2
    add     x4, x20, x2, lsl #4     // src row
    add     x5, x21, x2, lsl #4     // dst row
    mov     w3, #0
.Lbl_h_x:
    // Clamp offsets [-3..+3]
    ldr     q0, [x4, x3, lsl #4]
    fmul    v0.4s, v0.4s, v20.4s

    sub     w6, w3, #1
    cmp     w6, #0
    csel    w6, wzr, w6, lt
    add     w7, w3, #1
    cmp     w7, #(BW - 1)
    mov     w8, #(BW - 1)
    csel    w7, w8, w7, gt
    ldr     q1, [x4, x6, lsl #4]
    ldr     q2, [x4, x7, lsl #4]
    fadd    v1.4s, v1.4s, v2.4s
    fmla    v0.4s, v1.4s, v21.4s

    sub     w6, w3, #2
    cmp     w6, #0
    csel    w6, wzr, w6, lt
    add     w7, w3, #2
    cmp     w7, w8
    csel    w7, w8, w7, gt
    ldr     q1, [x4, x6, lsl #4]
    ldr     q2, [x4, x7, lsl #4]
    fadd    v1.4s, v1.4s, v2.4s
    fmla    v0.4s, v1.4s, v22.4s

    sub     w6, w3, #3
    cmp     w6, #0
    csel    w6, wzr, w6, lt
    add     w7, w3, #3
    cmp     w7, w8
    csel    w7, w8, w7, gt
    ldr     q1, [x4, x6, lsl #4]
    ldr     q2, [x4, x7, lsl #4]
    fadd    v1.4s, v1.4s, v2.4s
    fmla    v0.4s, v1.4s, v23.4s

    str     q0, [x5, x3, lsl #4]
    add     w3, w3, #1
    cmp     w3, #BW
    b.lt    .Lbl_h_x
    add     w1, w1, #1
    cmp     w1, #BH
    b.lt    .Lbl_h_y

    // --- Vertical Blur: Bloom B -> Bloom A ---
    mov     w1, #0                  // y
    mov     w8, #(BH - 1)
.Lbl_v_y:
    // Precompute 7 clamped row base pointers for y-3..y+3
    mov     w9, #BW
    mul     w2, w1, w9
    add     x10, x21, x2, lsl #4    // row y
    add     x11, x20, x2, lsl #4    // dst row y

    sub     w6, w1, #1
    cmp     w6, #0
    csel    w6, wzr, w6, lt
    mul     w6, w6, w9
    add     x12, x21, x6, lsl #4    // y-1
    add     w7, w1, #1
    cmp     w7, w8
    csel    w7, w8, w7, gt
    mul     w7, w7, w9
    add     x13, x21, x7, lsl #4    // y+1

    sub     w6, w1, #2
    cmp     w6, #0
    csel    w6, wzr, w6, lt
    mul     w6, w6, w9
    add     x14, x21, x6, lsl #4    // y-2
    add     w7, w1, #2
    cmp     w7, w8
    csel    w7, w8, w7, gt
    mul     w7, w7, w9
    add     x15, x21, x7, lsl #4    // y+2

    sub     w6, w1, #3
    cmp     w6, #0
    csel    w6, wzr, w6, lt
    mul     w6, w6, w9
    add     x16, x21, x6, lsl #4    // y-3
    add     w7, w1, #3
    cmp     w7, w8
    csel    w7, w8, w7, gt
    mul     w7, w7, w9
    add     x17, x21, x7, lsl #4    // y+3

    mov     w3, #0
.Lbl_v_x:
    ldr     q0, [x10, x3, lsl #4]
    fmul    v0.4s, v0.4s, v20.4s
    ldr     q1, [x12, x3, lsl #4]
    ldr     q2, [x13, x3, lsl #4]
    fadd    v1.4s, v1.4s, v2.4s
    fmla    v0.4s, v1.4s, v21.4s
    ldr     q1, [x14, x3, lsl #4]
    ldr     q2, [x15, x3, lsl #4]
    fadd    v1.4s, v1.4s, v2.4s
    fmla    v0.4s, v1.4s, v22.4s
    ldr     q1, [x16, x3, lsl #4]
    ldr     q2, [x17, x3, lsl #4]
    fadd    v1.4s, v1.4s, v2.4s
    fmla    v0.4s, v1.4s, v23.4s
    str     q0, [x11, x3, lsl #4]
    add     w3, w3, #1
    cmp     w3, #BW
    b.lt    .Lbl_v_x

    add     w1, w1, #1
    cmp     w1, #BH
    b.lt    .Lbl_v_y

    subs    w22, w22, #1
    b.ne    .Lbl_iter

    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

// ============================================================================
// PASS: ACES FILMIC TONEMAP + BILINEAR BLOOM + CHROMATIC ABERRATION +
//       VIGNETTE + SCENE FADE + GAMMA -> BGRA8 (0xFFRRGGBB)
// pass_tonemap_bgra(x0 = dst_bgra_ptr)
// ============================================================================
.p2align 2
pass_tonemap_bgra:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!

    add     x19, x28, #OFF_HDR
    add     x20, x28, #OFF_BLOOMA
    mov     x21, x0                 // dst BGRA8

    // Fade in over one second and fade out over the final bar.
    fmov    s10, #1.0
    fmov    s11, wzr
    fcmp    s8, s10
    b.ge    1f
    fmul    s10, s8, s8
    b       .Ltm_env_done
1:  LDF     s0, k_38
    fcmp    s8, s0
    b.le    2f
    LDF     s1, k_40
    fsub    s10, s1, s8
    fmov    s1, #0.5
    fmul    s10, s10, s1
    fmul    s10, s10, s10
    b       .Ltm_env_done
2:  // Soften the first four cuts with a short exposure dip. The final
    // cut blooms into the title in sync with the cymbal and lead.
    LDF     s0, k_title_time
    fsub    s0, s8, s0
    fcmp    s0, #0.0
    b.ge    .Ltitle_flash
    fmov    s0, #6.0
    fdiv    s1, s8, s0
    frintn  s1, s1
    fmov    s2, #4.0
    fcmp    s1, s2
    b.gt    .Ltm_env_done
    fmsub   s1, s1, s0, s8
    fabs    s1, s1
    fmov    s2, #5.0
    fmov    s3, #0.375
    fmadd   s1, s1, s2, s3
    fminnm  s10, s10, s1
    b       .Ltm_env_done
.Ltitle_flash:
    fmov    s1, #-8.0
    fmul    s0, s0, s1
    bl      fast_exp
    fmov    s1, #1.5
    fmul    s11, s0, s1
.Ltm_env_done:

    // Subtle beat-reactive chromatic aberration offset: 0 at rest, 1..2 px on kick
    LDF     s0, k_1_85
    fmul    s0, s9, s0
    fcvtzs  w22, s0                 // ca_px in [0..1] (2 on peak kicks)

    // ACES filmic constants in NEON vectors
    LDF     s0, k_aces_a
    dup     v20.4s, v0.s[0]         // 2.51
    LDF     s0, k_aces_b
    dup     v21.4s, v0.s[0]         // 0.03
    LDF     s0, k_aces_c
    dup     v22.4s, v0.s[0]         // 2.43
    LDF     s0, k_aces_d
    dup     v23.4s, v0.s[0]         // 0.59
    LDF     s0, k_aces_e
    dup     v24.4s, v0.s[0]         // 0.14
    LDF     s0, k_0_78
    dup     v25.4s, v0.s[0]         // bloom strength 0.78
    LDF     s0, k_255
    dup     v26.4s, v0.s[0]         // 255.0
    movi    v27.4s, #0
    fmov    s0, #1.0
    dup     v28.4s, v0.s[0]         // 1.0
    dup     v29.4s, v11.s[0]        // flash_add

    mov     w1, #0                  // pixel row
.Ltm_y:
    // Row vignette Y term: vy = ((y - 180) / 180)^2
    sub     w2, w1, #(180 * SCALE)
    scvtf   s0, w2, #1
    LDF     s1, k_inv_180
    fmul    s0, s0, s1
    fmul    s12, s0, s0             // ny^2

    // Subtle CRT/cinema scanline micro-texture (0.965 on odd rows)
    fmov    s13, #1.0
    tst     w1, #1
    b.eq    3f
    LDF     s13, k_0_965
3:  fmul    s13, s13, s10           // row_scale = exposure * scanline

    // Bloom row pointers (bilinear y)
    lsr     w3, w1, #2              // by0 = y >> 2
    add     w4, w3, #1
    mov     w5, #(BH - 1)
    cmp     w4, w5
    csel    w4, w5, w4, gt          // by1
    and     w6, w1, #3
    scvtf   s14, w6
    fmov    s0, #0.25
    fmul    s14, s14, s0            // fy in {0, 0.25, 0.5, 0.75}
    fmov    s0, #1.0
    fsub    s15, s0, s14            // 1 - fy
    dup     v16.4s, v14.s[0]        // fy
    dup     v17.4s, v15.s[0]        // 1 - fy

    mov     w5, #BW
    mul     w3, w3, w5
    mul     w4, w4, w5
    add     x6, x20, x3, lsl #4     // bloom row 0
    add     x7, x20, x4, lsl #4     // bloom row 1

    mov     w5, #WIDTH
    mul     w3, w1, w5
    add     x8, x19, x3, lsl #4     // HDR row base

    mov     w2, #0                  // pixel column
.Ltm_x:
    // Chromatic aberration: R from x - ca, G from x, B from x + ca
    sub     w3, w2, w22
    cmp     w3, #0
    csel    w3, wzr, w3, lt
    add     w4, w2, w22
    mov     w5, #(WIDTH - 1)
    cmp     w4, w5
    csel    w4, w5, w4, gt

    add     x9,  x8, x3, lsl #4
    add     x10, x8, x2, lsl #4
    add     x11, x8, x4, lsl #4
    ldr     s0, [x9]                // R (shifted left)
    ldr     s1, [x10, #4]           // G (center)
    ldr     s2, [x11, #8]           // B (shifted right)
    ins     v0.s[1], v1.s[0]
    ins     v0.s[2], v2.s[0]

    // Bilinear Bloom sample at (x/4, y/4)
    lsr     w3, w2, #2              // bx0
    add     w4, w3, #1
    mov     w5, #(BW - 1)
    cmp     w4, w5
    csel    w4, w5, w4, gt          // bx1
    and     w9, w2, #3
    scvtf   s3, w9
    fmov    s4, #0.25
    fmul    s3, s3, s4              // fx
    fmov    s4, #1.0
    fsub    s4, s4, s3              // 1 - fx
    dup     v18.4s, v3.s[0]
    dup     v19.4s, v4.s[0]

    ldr     q1, [x6, x3, lsl #4]    // b00
    ldr     q2, [x6, x4, lsl #4]    // b10
    fmul    v1.4s, v1.4s, v19.4s
    fmla    v1.4s, v2.4s, v18.4s    // top lerp

    ldr     q3, [x7, x3, lsl #4]    // b01
    ldr     q4, [x7, x4, lsl #4]    // b11
    fmul    v3.4s, v3.4s, v19.4s
    fmla    v3.4s, v4.4s, v18.4s    // bot lerp

    fmul    v1.4s, v1.4s, v17.4s
    fmla    v1.4s, v3.4s, v16.4s    // bilinear bloom

    // HDR + bloom * 0.78 + flash
    fmla    v0.4s, v1.4s, v25.4s
    fadd    v0.4s, v0.4s, v29.4s

    // Radial vignette * row_scale
    sub     w3, w2, #(320 * SCALE)
    scvtf   s3, w3, #1
    LDF     s4, k_inv_320
    fmul    s3, s3, s4
    fmadd   s3, s3, s3, s12         // nx^2 + ny^2
    LDF     s4, k_0_32
    fmov    s5, #1.0
    fmsub   s3, s3, s4, s5          // vig = 1 - 0.32 * r^2
    fmov    s4, #0.25
    fmaxnm  s3, s3, s4
    fmul    s3, s3, s13             // * exposure * scanline
    dup     v5.4s, v3.s[0]
    fmul    v0.4s, v0.4s, v5.4s

    // ACES Filmic Tonemap in NEON:
    // num = c * (2.51*c + 0.03)
    // den = c * (2.43*c + 0.59) + 0.14
    mov     v1.16b, v21.16b
    fmla    v1.4s, v0.4s, v20.4s    // 2.51*c + 0.03
    fmul    v1.4s, v0.4s, v1.4s     // num
    mov     v2.16b, v23.16b
    fmla    v2.4s, v0.4s, v22.4s    // 2.43*c + 0.59
    mov     v3.16b, v24.16b
    fmla    v3.4s, v0.4s, v2.4s     // den
    fdiv    v0.4s, v1.4s, v3.4s     // tonemapped linear [0..1]

    // Clamp [0, 1] and apply sRGB gamma (~sqrt)
    fmaxnm  v0.4s, v0.4s, v27.4s
    fminnm  v0.4s, v0.4s, v28.4s
    fsqrt   v0.4s, v0.4s            // gamma ~2.0
    fmul    v0.4s, v0.4s, v26.4s    // * 255.0
    fcvtzs  v0.4s, v0.4s            // int32 R, G, B

    // Pack BGRA8 little-endian (0xFFRRGGBB: B in bits 0..7, G in 8..15, R in 16..23)
    umov    w3, v0.s[0]             // R
    umov    w4, v0.s[1]             // G
    umov    w5, v0.s[2]             // B
    orr     w5, w5, w4, lsl #8
    orr     w5, w5, w3, lsl #16
    orr     w5, w5, #0xFF000000
    str     w5, [x21], #4

    add     w2, w2, #1
    cmp     w2, #WIDTH
    b.lt    .Ltm_x

    add     w1, w1, #1
    cmp     w1, #HEIGHT
    b.lt    .Ltm_y

    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

// ============================================================================
// macOS NATIVE GUI (AppKit + CoreGraphics + QuartzCore) & AUDIOQUEUE RUNTIME
// ============================================================================

// x19 points to runtime state. Cache selectors used on every frame.
.macro CACHE_SEL name, slot
    LEA     x0, \name
    bl      _sel_registerName
    str     x0, [x19, #\slot]
.endm

// x0 = C string -> x0 = autoreleased NSString
.p2align 2
make_nsstr:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!
    mov     x19, x0
    LEA     x0, str_NSString
    bl      _objc_getClass
    mov     x20, x0
    LEA     x0, sel_stringWithUTF8String
    bl      _sel_registerName
    mov     x1, x0
    mov     x0, x20
    mov     x2, x19
    bl      _objc_msgSend
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

.p2align 2
mac_init_window:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!

    add     x19, x28, #OFF_STATE

    bl      _objc_autoreleasePoolPush
    mov     x22, x0

    // app = [NSApplication sharedApplication]
    LEA     x0, str_NSApplication
    bl      _objc_getClass
    mov     x20, x0
    LEA     x0, sel_sharedApplication
    bl      _sel_registerName
    mov     x1, x0
    mov     x0, x20
    bl      _objc_msgSend
    mov     x20, x0                 // x20 = app
    str     x20, [x19, #ST_NS_APP]

    // [app setActivationPolicy:0] (NSApplicationActivationPolicyRegular)
    LEA     x0, sel_setActivationPolicy
    bl      _sel_registerName
    mov     x1, x0
    mov     x0, x20
    mov     x2, #0
    bl      _objc_msgSend

    // The normal window uses 640x360 points, --2x uses 1280x720 points.
    LEA     x0, str_NSWindow
    bl      _objc_getClass
    mov     x21, x0
    LEA     x0, sel_alloc
    bl      _sel_registerName
    mov     x1, x0
    mov     x0, x21
    bl      _objc_msgSend
    mov     x21, x0
    LEA     x0, sel_initWindow
    bl      _sel_registerName
    mov     x1, x0
    mov     x0, x21
    fmov    d0, xzr
    fmov    d1, xzr
    LDF     d2, k_640_d
    LDF     d3, k_360_d
    ldr     w2, [x19, #ST_LARGE]
    cbz     w2, .Lwindow_size
    fadd    d2, d2, d2
    fadd    d3, d3, d3
.Lwindow_size:
    mov     x2, #3                  // Titled | Closable
    mov     x3, #2                  // NSBackingStoreBuffered
    mov     x4, #0                  // defer = NO
    bl      _objc_msgSend
    mov     x21, x0                 // x21 = window
    str     x21, [x19, #ST_NS_WIN]

    // [win setTitle:@"NeonDojo — 64K ARM64 Intro"]
    LEA     x0, str_win_title
    bl      make_nsstr
    mov     x20, x0                 // title survives selector lookup
    LEA     x0, sel_setTitle
    bl      _sel_registerName
    mov     x2, x20
    mov     x1, x0
    mov     x0, x21
    bl      _objc_msgSend

    // [win center]
    LEA     x0, sel_center
    bl      _sel_registerName
    mov     x1, x0
    mov     x0, x21
    bl      _objc_msgSend

    // view = [win contentView]; [view setWantsLayer:YES]; layer = [view layer]
    LEA     x0, sel_contentView
    bl      _sel_registerName
    mov     x1, x0
    mov     x0, x21
    bl      _objc_msgSend
    mov     x20, x0                 // view
    LEA     x0, sel_setWantsLayer
    bl      _sel_registerName
    mov     x1, x0
    mov     x0, x20
    mov     x2, #1
    bl      _objc_msgSend
    LEA     x0, sel_layer
    bl      _sel_registerName
    mov     x1, x0
    mov     x0, x20
    bl      _objc_msgSend
    str     x0, [x19, #ST_CA_LAYER]

    // The image always has 1280x720 pixels. Size its layer in AppKit points.
    LEA     x0, sel_setContentsScale
    bl      _sel_registerName
    mov     x1, x0
    ldr     x0, [x19, #ST_CA_LAYER]
    fmov    d0, #2.0
    ldr     w2, [x19, #ST_LARGE]
    cbz     w2, .Llayer_scale
    fmov    d0, #1.0
.Llayer_scale:
    bl      _objc_msgSend

    // [win makeKeyAndOrderFront:nil]
    LEA     x0, sel_makeKeyAndOrderFront
    bl      _sel_registerName
    mov     x1, x0
    mov     x0, x21
    mov     x2, #0
    bl      _objc_msgSend

    // [app activateIgnoringOtherApps:YES]
    LEA     x0, sel_activate
    bl      _sel_registerName
    mov     x1, x0
    ldr     x0, [x19, #ST_NS_APP]
    mov     x2, #1
    bl      _objc_msgSend

    // Create CGColorSpaceCreateDeviceRGB once
    bl      _CGColorSpaceCreateDeviceRGB
    str     x0, [x19, #ST_CG_CS]

    // Cache NSDefaultRunLoopMode ("kCFRunLoopDefaultMode") + hot selectors
    LEA     x0, str_default_mode
    bl      make_nsstr
    // Retain mode string so it survives pool pop
    mov     x20, x0
    LEA     x0, sel_retain
    bl      _sel_registerName
    mov     x1, x0
    mov     x0, x20
    bl      _objc_msgSend
    str     x0, [x19, #ST_NS_MODE]

    CACHE_SEL sel_nextEvent, ST_SEL_NEXTEV
    CACHE_SEL sel_sendEvent, ST_SEL_SENDEV
    CACHE_SEL sel_type, ST_SEL_TYPE
    CACHE_SEL sel_keyCode, ST_SEL_KEYCODE
    CACHE_SEL sel_isVisible, ST_SEL_VISIBLE
    CACHE_SEL sel_setContents, ST_SEL_SETCONT
    LEA     x0, str_CATransaction
    bl      _objc_getClass
    str     x0, [x19, #ST_CLS_CATX]
    CACHE_SEL sel_flush, ST_SEL_FLUSH

    mov     x0, x22
    bl      _objc_autoreleasePoolPop

    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

// AudioQueue Output Callback (runs on CoreAudio real-time thread)
// aq_callback(x0 = arena_base, x1 = inAQ, x2 = inBuffer)
.p2align 2
aq_callback:
    // The callback thread receives its own arena pointer in x0.
    add     x12, x0, #OFF_STATE
    ldr     x3, [x12, #ST_PCM_OFF]
    LOAD32  x4, PCM_BYTES
    cmp     x3, x4
    b.hs    .Laq_cb_done

    sub     x5, x4, x3              // remaining bytes
    mov     x6, #AQ_BUF_BYTES
    cmp     x5, x6
    csel    x5, x6, x5, hi          // chunk = min(16384, remaining)
    add     x6, x3, x5
    str     x6, [x12, #ST_PCM_OFF]

    mov     x7, #OFF_PCM
    add     x7, x0, x7
    add     x7, x7, x3              // src ptr
    ldr     x8, [x2, #8]            // dst = inBuffer->mAudioData
    str     w5, [x2, #16]           // inBuffer->mAudioDataByteSize = chunk

    // Copy chunk bytes (always multiple of 16)
    lsr     x9, x5, #4
.Laq_copy:
    ldp     x10, x11, [x7], #16
    stp     x10, x11, [x8], #16
    subs    x9, x9, #1
    b.ne    .Laq_copy

    // AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, NULL)
    mov     x0, x1
    mov     x1, x2
    mov     x2, #0
    mov     x3, #0
    b       _AudioQueueEnqueueBuffer
.Laq_cb_done:
    ret

.p2align 2
mac_init_audio:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!

    add     x19, x28, #OFF_STATE

    // AudioQueueNewOutput receives the arena as callback user data.
    LEA     x0, audio_format
    LEA     x1, aq_callback
    mov     x2, x28
    mov     x3, #0
    mov     x4, #0
    mov     x5, #0
    add     x6, x19, #ST_AQ_REF
    bl      _AudioQueueNewOutput
    cbnz    w0, .Laq_init_ret

    // Allocate & prime 3 audio buffers
    mov     w20, #0
.Laq_prime:
    ldr     x0, [x19, #ST_AQ_REF]
    mov     w1, #AQ_BUF_BYTES
    add     x2, x19, #ST_AQ_BUFFER
    bl      _AudioQueueAllocateBuffer
    cbnz    w0, .Laq_init_ret

    // Once enqueued, the queue owns the buffer until the next callback.
    mov     x0, x28
    ldr     x1, [x19, #ST_AQ_REF]
    ldr     x2, [x19, #ST_AQ_BUFFER]
    bl      aq_callback
    add     w20, w20, #1
    cmp     w20, #3
    b.lt    .Laq_prime

    ldr     x0, [x19, #ST_AQ_REF]
    mov     x1, #0
    bl      _AudioQueueStart

.Laq_init_ret:
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

.p2align 2
mac_stop_audio:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    add     x8, x28, #OFF_STATE
    ldr     x0, [x8, #ST_AQ_REF]
    cbz     x0, 1f
    mov     w1, #1
    bl      _AudioQueueStop
    add     x8, x28, #OFF_STATE
    ldr     x0, [x8, #ST_AQ_REF]
    mov     w1, #1
    bl      _AudioQueueDispose
1:  ldp     x29, x30, [sp], #16
    ret

// ============================================================================
// REAL-TIME 60FPS MAIN LOOP (Hardware CNTVCT_EL0 timing + raw SYS_select sleep)
// ============================================================================
.p2align 2
mac_run_loop:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!
    stp     x23, x24, [sp, #-16]!
    sub     sp, sp, #48             // stack args for CGImageCreate + timeval

    add     x19, x28, #OFF_STATE

    mrs     x20, cntfrq_el0         // tick frequency (24 MHz on Apple Silicon)
    mrs     x21, cntvct_el0         // start tick

.Lmain_frame_loop:
    // Compute elapsed frame_idx = (now - start) * 60 / freq
    mrs     x0, cntvct_el0
    sub     x0, x0, x21
    mov     x1, #FPS
    mul     x0, x0, x1
    udiv    x22, x0, x20            // x22 = current frame_idx (0..2399)
    cmp     x22, #TOTAL_FRAMES
    b.hs    .Lmain_loop_exit

    // Autorelease pool for this frame
    bl      _objc_autoreleasePoolPush
    mov     x23, x0

    // Pump all pending AppKit events non-blocking
.Lpump_events:
    ldr     x0, [x19, #ST_NS_APP]
    ldr     x1, [x19, #ST_SEL_NEXTEV]
    mov     x2, #-1                 // NSEventMaskAny
    mov     x3, #0                  // untilDate: nil
    ldr     x4, [x19, #ST_NS_MODE]
    mov     x5, #1                  // dequeue: YES
    bl      _objc_msgSend
    cbz     x0, .Lpump_done
    mov     x24, x0                 // event
    // Check if KeyDown (type == 10) && keyCode == 53 (Escape)
    ldr     x1, [x19, #ST_SEL_TYPE]
    bl      _objc_msgSend
    cmp     x0, #10
    b.ne    1f
    mov     x0, x24
    ldr     x1, [x19, #ST_SEL_KEYCODE]
    bl      _objc_msgSend
    cmp     x0, #53                 // ESC key
    b.eq    .Lmain_pop_exit
1:  ldr     x0, [x19, #ST_NS_APP]
    ldr     x1, [x19, #ST_SEL_SENDEV]
    mov     x2, x24
    bl      _objc_msgSend
    b       .Lpump_events
.Lpump_done:

    // Exit if user closed the window ([win isVisible] == 0)
    ldr     x0, [x19, #ST_NS_WIN]
    ldr     x1, [x19, #ST_SEL_VISIBLE]
    bl      _objc_msgSend
    cbz     x0, .Lmain_pop_exit

    // Double-buffered BGRA8 destination
    ldr     x0, [x19, #ST_FB_FLIP]
    eor     x0, x0, #1
    str     x0, [x19, #ST_FB_FLIP]
    mov     x24, #OFF_FB0
    cbz     x0, 2f
    mov     x24, #OFF_FB1
2:  add     x24, x28, x24           // active FB ptr

    // Render procedural HDR frame + bloom + ACES tonemap
    mov     w0, w22
    mov     x1, x24
    bl      render_frame

    // Wrap FB in CGDataProvider -> CGImage -> [layer setContents:img] -> [CATransaction flush]
    mov     x0, #0
    mov     x1, x24
    LOAD32  x2, FB_BYTES
    mov     x3, #0
    bl      _CGDataProviderCreateWithData
    mov     x24, x0                 // dp

    // CGImageCreate(1280, 720, 8, 32, 5120, cs, 0x2006, dp, NULL, false, 0)
    stp     xzr, xzr, [sp, #0]      // decode=NULL, shouldInterpolate=0, intent=0
    str     xzr, [sp, #16]
    mov     x0, #WIDTH
    mov     x1, #HEIGHT
    mov     x2, #8
    mov     x3, #32
    mov     x4, #(WIDTH * 4)
    ldr     x5, [x19, #ST_CG_CS]
    movz    x6, #0x2006             // ByteOrder32Little | AlphaNoneSkipFirst
    mov     x7, x24
    bl      _CGImageCreate
    mov     x2, x0                  // cgImage
    stp     x2, xzr, [sp, #32]

    ldr     x0, [x19, #ST_CA_LAYER]
    ldr     x1, [x19, #ST_SEL_SETCONT]
    bl      _objc_msgSend

    // Commit this frame before pacing to the next tick.
    ldr     x0, [x19, #ST_CLS_CATX]
    ldr     x1, [x19, #ST_SEL_FLUSH]
    bl      _objc_msgSend

    ldp     x0, xzr, [sp, #32]
    bl      _CGImageRelease
    mov     x0, x24
    bl      _CGDataProviderRelease

    mov     x0, x23
    bl      _objc_autoreleasePoolPop

    // Pace to next 60fps boundary via raw BSD SYS_select(0,0,0,0,&tv)
    add     x0, x22, #1
    mul     x0, x0, x20
    mov     x1, #FPS
    udiv    x0, x0, x1
    add     x0, x21, x0             // target_tick for next frame
    mrs     x1, cntvct_el0
    cmp     x1, x0
    b.hs    .Lmain_frame_loop
    sub     x0, x0, x1              // remaining ticks
    LOAD32  x1, USEC_PER_SEC
    mul     x0, x0, x1
    udiv    x0, x0, x20             // remaining usec
    // Cap sleep to 16000 us
    mov     x1, #16000
    cmp     x0, x1
    csel    x0, x1, x0, hi
    str     xzr, [sp, #24]          // tv_sec = 0
    str     w0,  [sp, #32]          // tv_usec
    str     wzr, [sp, #36]
    mov     x0, #0
    mov     x1, #0
    mov     x2, #0
    mov     x3, #0
    add     x4, sp, #24
    mov     x16, #SYS_select
    svc     #0x80
    b       .Lmain_frame_loop

.Lmain_pop_exit:
    mov     x0, x23
    bl      _objc_autoreleasePoolPop
.Lmain_loop_exit:
    add     sp, sp, #48
    ldp     x23, x24, [sp], #16
    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

// ============================================================================
// Offline export. Each frame is rendered once, regardless of encoder speed.
// stdout contains only tightly packed BGRA. A pipe may take several writes.
// ============================================================================
.p2align 2
stream_frames:
    mov     w19, #0
.Lstream_frame:
    mov     w0, w19
    add     x1, x28, #OFF_FB0
    bl      render_frame
    add     x20, x28, #OFF_FB0
    LOAD32  x21, FB_BYTES
.Lstream_write:
    mov     x0, #1
    mov     x1, x20
    mov     x2, x21
    mov     x16, #SYS_write
    svc     #0x80
    b.cs    .Lfatal_exit
    cbz     x0, .Lfatal_exit
    add     x20, x20, x0
    subs    x21, x21, x0
    b.ne    .Lstream_write
    add     w19, w19, #1
    cmp     w19, #TOTAL_FRAMES
    b.lo    .Lstream_frame
    b       .Lsuccess

export_wav:
    LEA     x0, str_wav_name
    LEA     x1, wav_header_44
    mov     x2, #44
    mov     x3, #OFF_PCM
    add     x3, x28, x3
    LOAD32  x4, PCM_BYTES
    b       write_media_file

// HEADLESS SELF-TEST / BENCHMARK MODE (--verify)
// Renders keyframes and the final fade, dumps 1280x720 PPMs + 40s WAV via raw
// BSD open/write/close syscalls, and prints exact frame-time metrics.
// ============================================================================
.p2align 2
run_verify_mode:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!
    stp     x23, x24, [sp, #-16]!
    sub     sp, sp, #16

    mov     x19, x0                 // synth ticks
    mrs     x20, cntfrq_el0

    bl      export_wav

    // One PPM per scene plus a sample of the final fade.
    LEA     x21, verify_frames      // uint32 frame indices
    LEA     x22, verify_names       // 16-byte filename slots
    mov     w23, #0
    mov     x24, #0                 // total render ticks
.Lver_loop:
    ldr     w0, [x21, x23, lsl #2]
    add     x1, x28, #OFF_FB0
    mrs     x10, cntvct_el0
    str     x10, [sp]
    bl      render_frame
    mrs     x11, cntvct_el0
    ldr     x10, [sp]
    sub     x11, x11, x10
    add     x24, x24, x11

    // Convert BGRA8 (OFF_FB0) -> RGB24 (OFF_FB1) for P6 PPM dump
    add     x0, x28, #OFF_FB0
    add     x1, x28, #OFF_FB1
    LOAD32  w2, PIXELS
.Lppm_conv:
    ldr     w3, [x0], #4
    lsr     w4, w3, #16             // R
    lsr     w5, w3, #8              // G
    strb    w4, [x1], #1
    strb    w5, [x1], #1
    strb    w3, [x1], #1            // B
    subs    w2, w2, #1
    b.ne    .Lppm_conv

    add     x0, x22, x23, lsl #4   // 16-byte name slots
    LEA     x1, str_ppm_hdr
    mov     x2, #16
    add     x3, x28, #OFF_FB1
    LOAD32  x4, PPM_BYTES
    bl      write_media_file

    add     w23, w23, #1
    cmp     w23, #VERIFY_COUNT
    b.lt    .Lver_loop

    // Print summary: "synth_ms=XXXX avg_frame_us=XXXXX\n" via raw SYS_write
    // synth_ms = x19 * 1000 / freq
    mov     x0, #1000
    mul     x0, x19, x0
    udiv    x19, x0, x20
    // avg_frame_us = (x24 / VERIFY_COUNT) * 1,000,000 / freq
    mov     x0, #VERIFY_COUNT
    udiv    x24, x24, x0
    LOAD32  x0, USEC_PER_SEC
    mul     x0, x24, x0
    udiv    x24, x0, x20

    LEA     x1, str_stat1
    mov     x2, #9
    mov     x0, #1
    mov     x16, #SYS_write
    svc     #0x80
    mov     x0, x19
    bl      print_u64
    LEA     x1, str_stat2
    mov     x2, #14
    mov     x0, #1
    mov     x16, #SYS_write
    svc     #0x80
    mov     x0, x24
    bl      print_u64
    LEA     x1, str_nl
    mov     x2, #1
    mov     x0, #1
    mov     x16, #SYS_write
    svc     #0x80

    add     sp, sp, #16
    ldp     x23, x24, [sp], #16
    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret

// x0 = path, x1/x2 = header pointer/length, x3/x4 = payload pointer/length.
// A failed or short write must not produce a successful verification result.
.p2align 2
write_media_file:
    mov     x9, x1
    mov     x10, x2
    mov     x1, #0x0601             // O_WRONLY | O_CREAT | O_TRUNC
    mov     x2, #0x01a4             // 0644
    mov     x16, #SYS_open
    svc     #0x80
    b.cs    .Lfatal_exit
    mov     x11, x0                 // fd

    mov     x1, x9
    mov     x2, x10
    mov     x16, #SYS_write
    svc     #0x80
    b.cs    .Lfatal_exit
    cmp     x0, x10
    b.ne    .Lfatal_exit

    mov     x0, x11
    mov     x1, x3
    mov     x2, x4
    mov     x16, #SYS_write
    svc     #0x80
    b.cs    .Lfatal_exit
    cmp     x0, x4
    b.ne    .Lfatal_exit

    mov     x0, x11
    mov     x16, #SYS_close
    svc     #0x80
    b.cs    .Lfatal_exit
    ret

// print_u64(x0 = value) via raw SYS_write
.p2align 2
print_u64:
    sub     sp, sp, #32
    add     x1, sp, #31
    mov     x2, #0
    mov     x3, #10
1:  udiv    x4, x0, x3
    msub    x5, x4, x3, x0
    add     w5, w5, #'0'
    strb    w5, [x1], #-1
    add     x2, x2, #1
    mov     x0, x4
    cbnz    x0, 1b
    add     x1, x1, #1
    mov     x0, #1
    mov     x16, #SYS_write
    svc     #0x80
    add     sp, sp, #32
    ret

// ============================================================================
// READ-ONLY DATA & PROCEDURAL VECTOR TABLES (__TEXT,__const -> zero __DATA)
// ============================================================================
.section __TEXT,__const
.p2align 4

// Float32 constants
k_tau:              .float 6.283185307
k_pi:               .float 3.141592654
k_half_pi:          .float 1.570796327
k_tau_over_4096:    .float 0.0015339808
k_4096_over_tau:    .float 651.8986469
k_4096_f:           .float 4096.0
k_12_over_tau:      .float 1.909859317
k_sin_c3:           .float -0.16666667
k_sin_c5:           .float 0.00833333
k_sin_c7:           .float -0.00019841
k_log2e:            .float 1.44269504
k_exp_c1:           .float 0.6931472
k_exp_c2:           .float 0.2402265
k_exp_c3:           .float 0.0555041
k_neg80:            .float -80.0
k_eps:              .float 0.000001
k_eps_env:          .float 0.0002
k_atan_c1:          .float 0.995354
k_atan_c2:          .float 0.288679
k_atan_c3:          .float 0.079331
k_inv_u24:          .float 5.9604645e-8
k_inv_i31:          .float 4.6566129e-10
k_inv_48000:        .float 2.0833333e-5
k_inv_24000:        .float 4.1666667e-5
k_inv_96000:        .float 0.0000104166667
k_32767:            .float 32767.0
k_neg32767:         .float -32767.0
k_inv_60:           .float 0.016666668
k_inv_180:          .float 0.005555556
k_inv_142:          .float 0.007042254
k_inv_320:          .float 0.003125
k_inv_120:          .float 0.008333334
k_inv_78:           .float 0.012820513
k_inv_28:           .float 0.035714287
k_inv_46:           .float 0.021739130
k_inv_2_4:          .float 0.41666666
k_inv_1_56:         .float 0.64102566

// Synth constants
k_135:              .float 135.0
k_42:               .float 42.0
k_kick_dec:         .float 0.99968
k_snare_dec:        .float 0.99935
k_hat_dec:          .float 0.99820
k_crash_dec:        .float 0.99993
k_bass_dec:         .float 0.99962
k_arp_dec:          .float 0.99958
k_lead_dec:         .float 0.99982
k_detune_up:        .float 1.0065

// Numeric float literals
k_0_00018:          .float 0.00018
k_0_00035:          .float 0.00035
k_0_00045:          .float 0.00045
k_0_00055:          .float 0.00055
k_0_00075:          .float 0.00075
k_0_0008:           .float 0.0008
k_0_0009:           .float 0.0009
k_0_0012:           .float 0.0012
k_0_0016:           .float 0.0016
k_0_002:            .float 0.002
k_0_012:            .float 0.012
k_0_015:            .float 0.015
k_0_018:            .float 0.018
k_0_02:             .float 0.02
k_0_028:            .float 0.028
k_0_035:            .float 0.035
k_0_04:             .float 0.04
k_0_045:            .float 0.045
k_0_055:            .float 0.055
k_0_06:             .float 0.06
k_0_065:            .float 0.065
k_0_07:             .float 0.07
k_0_075:            .float 0.075
k_0_08:             .float 0.08
k_0_085:            .float 0.085
k_0_09:             .float 0.09
k_0_12:             .float 0.12
k_0_14:             .float 0.14
k_0_15:             .float 0.15
k_0_16:             .float 0.16
k_0_1667:           .float 0.16666667
k_0_18:             .float 0.18
k_0_22:             .float 0.22
k_0_24:             .float 0.24
k_0_26:             .float 0.26
k_0_28:             .float 0.28
k_0_30:             .float 0.30
k_0_32:             .float 0.32
k_0_34:             .float 0.34
k_0_35:             .float 0.35
k_0_38:             .float 0.38
k_0_42:             .float 0.42
k_0_45:             .float 0.45
k_0_48:             .float 0.48
k_0_52:             .float 0.52
k_0_55:             .float 0.55
k_0_58:             .float 0.58
k_0_62:             .float 0.62
k_0_65:             .float 0.65
k_0_68:             .float 0.68
k_0_7:              .float 0.70
k_0_72:             .float 0.72
k_0_76:             .float 0.76
k_0_78:             .float 0.78
k_0_8:              .float 0.80
k_0_85:             .float 0.85
k_0_88:             .float 0.88
k_0_9:              .float 0.90
k_0_95:             .float 0.95
k_0_96:             .float 0.96
k_0_965:            .float 0.965
k_1_047:            .float 1.0471976
k_1_05:             .float 1.05
k_1_08:             .float 1.08
k_1_15:             .float 1.15
k_1_2:              .float 1.20
k_1_35:             .float 1.35
k_1_4:              .float 1.40
k_1_45:             .float 1.45
k_1_55:             .float 1.55
k_1_56:             .float 1.56
k_1_57:             .float 1.5708
k_1_65:             .float 1.65
k_1_85:             .float 1.85
k_2_35:             .float 2.35
k_2_1:              .float 2.10
k_2_2:              .float 2.20
k_2_4:              .float 2.40
k_3_2:              .float 3.20
k_5_1:              .float 5.10
k_6_6667:           .float 6.6666665
k_36:               .float 36.0
k_title_time:       .float 32.0
k_38:               .float 38.0
k_0_025:            .float 0.025
k_inv_12:           .float 0.083333333
k_knot_width:       .float 485.0
k_knot_height:      .float 328.0
k_640:              .float 640.0
k_360:              .float 360.0
k_40:               .float 40.0
k_62:               .float 62.0
k_64:               .float 64.0
k_88:               .float 88.0
k_100:              .float 100.0
k_128:              .float 128.0
k_130:              .float 130.0
k_164:              .float 164.0
k_180:              .float 180.0
k_186:              .float 186.0
k_255:              .float 255.0
k_276:              .float 276.0
k_320:              .float 320.0
k_354:              .float 354.0
k_364:              .float 364.0
k_634:              .float 634.0
k_638:              .float 638.0
k_neg0_12:          .float -0.12
k_neg0_13:          .float -0.13
k_neg0_14:          .float -0.14
k_neg0_15:          .float -0.15
k_neg0_26:          .float -0.26
k_neg0_55:          .float -0.55
k_neg5_1:           .float -5.10
k_neg5_225:         .float -5.225
k_neg34:            .float -34.0
k_neg42:            .float -42.0
k_neg320:           .float -320.0

// Bloom 7-tap Gaussian weights (8, 6, 3, 1 / 28)
k_w0:               .float 0.2857143
k_w1:               .float 0.2142857
k_w2:               .float 0.1071429
k_w3:               .float 0.0357143

// ACES Filmic constants
k_aces_a:           .float 2.51
k_aces_b:           .float 0.03
k_aces_c:           .float 2.43
k_aces_d:           .float 0.59
k_aces_e:           .float 0.14

.p2align 3
k_640_d:            .double 640.0
k_360_d:            .double 360.0

// AudioStreamBasicDescription for interleaved stereo PCM.
audio_format:
    .double 48000.0
    .word   0x6c70636d, 0x0c        // 'lpcm', signed integer | packed
    .word   PCM_STRIDE, 1           // bytes per packet, frames per packet
    .word   PCM_STRIDE, 2, 16, 0    // bytes per frame, channels, bits, reserved

// Six sections at 120 BPM. One 16-byte row per bar. The least significant
// bit of each mask triggers the first sixteenth. Phrase zero leaves space.
//       chord  kick    snare   hats    bass    arp     lead  crash
.p2align 2
score:
    // Gate: a heartbeat, then a short pickup.
    .hword 0,   0x0001, 0x0000, 0x0000, 0x0101, 0x0000, 0,    0
    .hword 1,   0x0101, 0x0000, 0x4040, 0x1111, 0x0000, 0,    0
    .hword 2,   0x1101, 0x1000, 0x4444, 0x5111, 0x4400, 0,    0
    // Mountains: introduce the theme over a half-time backbeat.
    .hword 0,   0x0401, 0x0100, 0x4444, 0x4141, 0x1414, 1,    2
    .hword 4,   0x0441, 0x0100, 0x5454, 0x4941, 0x1414, 2,    0
    .hword 5,   0x1101, 0xd100, 0x7555, 0x1555, 0x1555, 3,    0
    // Tunnel: straight kicks and a double-time arpeggio.
    .hword 0,   0x1111, 0x1010, 0xdddd, 0xdddd, 0xffff, 0,    3
    .hword 1,   0x1111, 0x1010, 0xffff, 0xdddd, 0xffff, 0,    0
    .hword 2,   0x1911, 0x5010, 0xffff, 0x5ddd, 0x7fff, 0,    0
    // Arena: syncopated bass and an answer to the opening theme.
    .hword 4,   0x0541, 0x1010, 0x5555, 0x4949, 0x4444, 2,    2
    .hword 1,   0x0941, 0x1010, 0x5555, 0x5949, 0x4444, 4,    0
    .hword 5,   0x0141, 0x0510, 0x0555, 0x0149, 0x0555, 3,    0
    // Knot: strip back to pads and chimes, then build to the reveal.
    .hword 1,   0x0001, 0x0000, 0x0000, 0x0101, 0x5151, 0,    2
    .hword 2,   0x0101, 0x0000, 0x4444, 0x1111, 0x5555, 0,    0
    .hword 3,   0x1111, 0x1010, 0x5555, 0x5555, 0xdddd, 5,    0
    .hword 5,   0x0111, 0x7d10, 0x7fff, 0x1ddd, 0x3fff, 3,    0
    // Title: full theme and a sustained D minor resolution.
    .hword 0,   0x1111, 0x1010, 0xdddd, 0xdddd, 0x5555, 6,    4
    .hword 1,   0x1111, 0x1010, 0xdddd, 0xdddd, 0x5555, 4,    0
    .hword 2,   0x1111, 0x5010, 0x5555, 0x5555, 0x1555, 7,    0
    .hword 0,   0x0001, 0x0000, 0x0000, 0x0001, 0x0000, 8,    1

synth_bass_hz:
    .float 73.416, 58.270, 65.406, 55.000, 49.000, 55.000
synth_chords:
    .float 146.832, 174.614, 220.000, 329.628   // Dm(add9)
    .float 116.541, 146.832, 174.614, 220.000   // Bbmaj7
    .float 130.813, 164.814, 195.998, 293.665   // C(add9)
    .float 110.000, 130.813, 164.814, 195.998   // Am7
    .float 146.832, 195.998, 233.082, 349.228   // Gm7
    .float 110.000, 138.591, 164.814, 195.998   // A7
synth_arp_pat:
    .byte 0, 1, 2, 1, 3, 2, 1, 2, 0, 2, 3, 1, 2, 1, 3, 2

// Indices: rest, A4, Bb4, C5, C#5, D5, E5, F5, G5, A5, C6, D6.
synth_lead_hz:
    .float 0, 440.0, 466.16, 523.25, 554.37, 587.33
    .float 659.25, 698.46, 783.99, 880.0, 1046.50, 1174.66
lead_phrases:
    .byte 5, 0, 1, 0, 0, 5, 7, 0
    .byte 8, 0, 7, 5, 0, 0, 2, 0
    .byte 6, 0, 4, 0, 1, 0, 0, 0
    .byte 7, 0, 5, 0, 9, 8, 7, 5
    .byte 6, 0, 8, 0, 9, 0, 10, 0
    .byte 5, 0, 1, 5, 7, 0, 9, 0
    .byte 8, 0, 6, 8, 10, 0, 9, 8
    .byte 5, 0, 0, 0, 0, 0, 0, 0

// --- Japanese Torii Gate Vector Segments (7 strokes: ax, ay, bx, by) ---
.p2align 2
torii_segs:
    .float -1.25,  0.84,  1.25,  0.84   // Top kasagi lintel
    .float -1.25,  0.84, -1.48,  0.98   // Left upturned eave tip
    .float  1.25,  0.84,  1.48,  0.98   // Right upturned eave tip
    .float -1.04,  0.48,  1.04,  0.48   // Lower nuki tie-beam
    .float -0.68,  0.82, -0.78, -0.56   // Left pillar
    .float  0.68,  0.82,  0.78, -0.56   // Right pillar
    .float  0.00,  0.82,  0.00,  0.50   // Central gakuzuka tablet

// NEONDOJO letters share glyphs. Each pair holds a segment index and count.
.p2align 2
wordmark_letters:
    .hword  0, 3    // N
    .hword  3, 4    // E
    .hword  7, 8    // O
    .hword  0, 3    // N
    .hword 15, 6    // D
    .hword  7, 8    // O
    .hword 21, 5    // J
    .hword  7, 8    // O

wordmark_segs:
    // 0..2: N
    .float 0.00, 0.00, 0.00, 1.60
    .float 0.00, 1.60, 1.00, 0.00
    .float 1.00, 0.00, 1.00, 1.60
    // 3..6: E
    .float 0.00, 0.00, 0.00, 1.60
    .float 0.00, 1.60, 1.00, 1.60
    .float 0.00, 0.80, 0.80, 0.80
    .float 0.00, 0.00, 1.00, 0.00
    // 7..14: O (sleek chamfered octagon)
    .float 0.22, 1.60, 0.78, 1.60
    .float 0.78, 1.60, 1.00, 1.34
    .float 1.00, 1.34, 1.00, 0.26
    .float 1.00, 0.26, 0.78, 0.00
    .float 0.78, 0.00, 0.22, 0.00
    .float 0.22, 0.00, 0.00, 0.26
    .float 0.00, 0.26, 0.00, 1.34
    .float 0.00, 1.34, 0.22, 1.60
    // 15..20: D (beveled right profile)
    .float 0.00, 0.00, 0.00, 1.60
    .float 0.00, 1.60, 0.70, 1.60
    .float 0.70, 1.60, 1.00, 1.28
    .float 1.00, 1.28, 1.00, 0.32
    .float 1.00, 0.32, 0.70, 0.00
    .float 0.70, 0.00, 0.00, 0.00
    // 21..25: J
    .float 0.22, 1.60, 1.00, 1.60
    .float 0.80, 1.60, 0.80, 0.28
    .float 0.80, 0.28, 0.56, 0.00
    .float 0.56, 0.00, 0.22, 0.00
    .float 0.22, 0.00, 0.00, 0.28

// --- Verify Mode Constants & WAV Header (48kHz, 16-bit stereo, 40s) ---
.p2align 2
verify_frames:
    .word 180, 540, 900, 1260, 1680, 2100, 2340
.p2align 4
verify_names:
    .asciz "act1_torii.ppm"
    .p2align 4
    .asciz "crossing.ppm"
    .p2align 4
    .asciz "act2_tunnel.ppm"
    .p2align 4
    .asciz "act3_arena.ppm"
    .p2align 4
    .asciz "knot.ppm"
    .p2align 4
    .asciz "act4_word.ppm"
    .p2align 4
    .asciz "act5_outro.ppm"
    .p2align 4

wav_header_44:
    .ascii "RIFF"
    .word  36 + PCM_BYTES
    .ascii "WAVEfmt "
    .word  16                           // PCM fmt chunk size
    .hword 1, 2                         // PCM, stereo
    .word  SAMPLE_RATE, SAMPLE_RATE * PCM_STRIDE
    .hword PCM_STRIDE, 16               // blockAlign, bitsPerSample
    .ascii "data"
    .word  PCM_BYTES

options:
    .asciz "--2x", "--verify", "--wav", "--frames", "--help", ""
usage:
    .ascii "Usage: neondojo_intro [--2x | --verify | --wav | --frames | --help]\n"
    .ascii "  --2x       Play in a 1280x720 point window\n"
    .ascii "  --verify   Export stills and audio to the current directory\n"
    .ascii "  --wav      Write neondojo_audio.wav only\n"
    .ascii "  --frames   Stream raw 1280x720 BGRA at 60 fps to stdout\n"
usage_end:

// --- Objective-C Class, Selector & UI Strings ---
str_NSApplication:          .asciz "NSApplication"
str_NSWindow:               .asciz "NSWindow"
str_NSString:               .asciz "NSString"
str_CATransaction:          .asciz "CATransaction"
str_win_title:              .asciz "NeonDojo — 64K ARM64 Intro"
str_default_mode:           .asciz "kCFRunLoopDefaultMode"
sel_sharedApplication:      .asciz "sharedApplication"
sel_setActivationPolicy:    .asciz "setActivationPolicy:"
sel_alloc:                  .asciz "alloc"
sel_initWindow:             .asciz "initWithContentRect:styleMask:backing:defer:"
sel_setTitle:               .asciz "setTitle:"
sel_center:                 .asciz "center"
sel_contentView:            .asciz "contentView"
sel_setWantsLayer:          .asciz "setWantsLayer:"
sel_layer:                  .asciz "layer"
sel_setContentsScale:       .asciz "setContentsScale:"
sel_makeKeyAndOrderFront:   .asciz "makeKeyAndOrderFront:"
sel_activate:               .asciz "activateIgnoringOtherApps:"
sel_stringWithUTF8String:   .asciz "stringWithUTF8String:"
sel_retain:                 .asciz "retain"
sel_nextEvent:              .asciz "nextEventMatchingMask:untilDate:inMode:dequeue:"
sel_sendEvent:              .asciz "sendEvent:"
sel_type:                   .asciz "type"
sel_keyCode:                .asciz "keyCode"
sel_isVisible:              .asciz "isVisible"
sel_setContents:            .asciz "setContents:"
sel_flush:                  .asciz "flush"
str_wav_name:               .asciz "neondojo_audio.wav"
str_ppm_hdr:                .ascii "P6\n1280 720\n255\n"
str_stat1:                  .ascii "synth_ms="
str_stat2:                  .ascii " avg_frame_us="
str_nl:                     .ascii "\n"

// Let AppKit allocate a high-resolution backing store for this unbundled app.
.section __TEXT,__info_plist
    .ascii "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
    .ascii "<plist version=\"1.0\"><dict>"
    .ascii "<key>NSHighResolutionCapable</key><true/>"
    .ascii "</dict></plist>\n"
