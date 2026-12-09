#include "OpusControl.h"
int sipkit_opus_configure(OpusEncoder *encoder, int bitrate, int complexity,
                          int fec, int packet_loss_percent, int dtx) {
    int result;
    if ((result = opus_encoder_ctl(encoder, OPUS_SET_BITRATE(bitrate))) != OPUS_OK) return result;
    if ((result = opus_encoder_ctl(encoder, OPUS_SET_COMPLEXITY(complexity))) != OPUS_OK) return result;
    if ((result = opus_encoder_ctl(encoder, OPUS_SET_INBAND_FEC(fec))) != OPUS_OK) return result;
    if ((result = opus_encoder_ctl(encoder, OPUS_SET_PACKET_LOSS_PERC(packet_loss_percent))) != OPUS_OK) return result;
    return opus_encoder_ctl(encoder, OPUS_SET_DTX(dtx));
}
