#ifndef CAUDIOFX_DENORMAL_H
#define CAUDIOFX_DENORMAL_H

/// Enables flush-to-zero (and denormals-are-zero on x86) for the calling
/// thread's floating-point unit. Denormal operands on the real-time audio
/// thread cost orders of magnitude more than normal ones and produce
/// inaudible sub-noise-floor tails that never fully die; flushing them to
/// zero keeps render deterministic and cheap. Call once at the top of each
/// render block, since the OS owns the audio thread and its FPU state.
void audiofx_enable_denormal_flush(void);

#endif
