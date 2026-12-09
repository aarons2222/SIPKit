#ifndef SIPKIT_OPUS_CONTROL_H
#define SIPKIT_OPUS_CONTROL_H
#include <opus.h>
/* Fixed-argument entry point for libopus's variadic codec controls. */
int sipkit_opus_configure(OpusEncoder *encoder, int bitrate, int complexity,
                          int fec, int packet_loss_percent, int dtx);
#endif
