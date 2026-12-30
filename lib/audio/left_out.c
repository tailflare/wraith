// In place of vgmstream's decoders whose licenses don't allow us to use them: Relic's, CompressWave and MIO. Their files aren't opened.

#include "coding/coding.h"
#include "base/codec_info.h"

const codec_info_t relic_decoder = {0};
const codec_info_t compresswave_decoder = {0};
const codec_info_t mio_decoder = {0};

void* init_relic(int channels, int bitrate, int codec_rate) {
    return NULL;
}

int32_t relic_bytes_to_samples(size_t bytes, int channels, int bitrate) {
    return 0;
}

void* init_compresswave(STREAMFILE* sf) {
    return NULL;
}

STREAMFILE* compresswave_get_streamfile(VGMSTREAM* v) {
    return NULL;
}

void* init_mio(STREAMFILE* sf, int* p_loop_point) {
    return NULL;
}
