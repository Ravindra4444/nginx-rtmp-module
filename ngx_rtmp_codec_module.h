
/*
 * Copyright (C) Roman Arutyunyan
 */


#ifndef _NGX_RTMP_CODEC_H_INCLUDED_
#define _NGX_RTMP_CODEC_H_INCLUDED_


#include <ngx_config.h>
#include <ngx_core.h>
#include "ngx_rtmp.h"


/* Audio codecs */
enum {
    /* Uncompressed codec id is actually 0,
     * but we use another value for consistency */
    NGX_RTMP_AUDIO_UNCOMPRESSED     = 16,
    NGX_RTMP_AUDIO_ADPCM            = 1,
    NGX_RTMP_AUDIO_MP3              = 2,
    NGX_RTMP_AUDIO_LINEAR_LE        = 3,
    NGX_RTMP_AUDIO_NELLY16          = 4,
    NGX_RTMP_AUDIO_NELLY8           = 5,
    NGX_RTMP_AUDIO_NELLY            = 6,
    NGX_RTMP_AUDIO_G711A            = 7,
    NGX_RTMP_AUDIO_G711U            = 8,
    NGX_RTMP_AUDIO_AAC              = 10,
    NGX_RTMP_AUDIO_SPEEX            = 11,
    NGX_RTMP_AUDIO_MP3_8            = 14,
    NGX_RTMP_AUDIO_DEVSPEC          = 15,
};


/* Video codecs */
enum {
    NGX_RTMP_VIDEO_JPEG             = 1,
    NGX_RTMP_VIDEO_SORENSON_H263    = 2,
    NGX_RTMP_VIDEO_SCREEN           = 3,
    NGX_RTMP_VIDEO_ON2_VP6          = 4,
    NGX_RTMP_VIDEO_ON2_VP6_ALPHA    = 5,
    NGX_RTMP_VIDEO_SCREEN2          = 6,
    NGX_RTMP_VIDEO_H264             = 7,
    NGX_RTMP_VIDEO_HEVC             = 12
};


u_char * ngx_rtmp_get_audio_codec_name(ngx_uint_t id);
u_char * ngx_rtmp_get_video_codec_name(ngx_uint_t id);


typedef struct {
    ngx_uint_t                  width;
    ngx_uint_t                  height;
    ngx_uint_t                  duration;
    ngx_uint_t                  frame_rate;
    ngx_uint_t                  video_data_rate;
    ngx_uint_t                  video_codec_id;
    ngx_uint_t                  audio_data_rate;
    ngx_uint_t                  audio_codec_id;
    ngx_uint_t                  aac_profile;
    ngx_uint_t                  aac_chan_conf;
    ngx_uint_t                  aac_sbr;
    ngx_uint_t                  aac_ps;
    ngx_uint_t                  avc_profile;
    ngx_uint_t                  avc_compat;
    ngx_uint_t                  avc_level;
    ngx_uint_t                  avc_nal_bytes;
    ngx_uint_t                  avc_ref_frames;
    ngx_uint_t                  hevc_profile_space;
    ngx_uint_t                  hevc_tier_flag;
    ngx_uint_t                  hevc_profile_idc;
    ngx_uint_t                  hevc_level_idc;
    ngx_uint_t                  hevc_nal_bytes;
    uint32_t                    hevc_compat_flags;
    u_char                      hevc_constraint_flags[6];
    ngx_uint_t                  video_ex_header;    /* E-RTMP publisher */
    ngx_uint_t                  meta_video_codec_id; /* raw onMetaData id */
    ngx_uint_t                  sample_rate;    /* 5512, 11025, 22050, 44100 */
    ngx_uint_t                  sample_size;    /* 1=8bit, 2=16bit */
    ngx_uint_t                  audio_channels; /* 1, 2 */
    u_char                      profile[32];
    u_char                      level[32];

    ngx_chain_t                *avc_header;
    ngx_chain_t                *hevc_header;
    ngx_chain_t                *aac_header;

    ngx_chain_t                *meta;
    ngx_uint_t                  meta_version;
} ngx_rtmp_codec_ctx_t;


/*
 * Parsed RTMP video message header, legacy FLV or Enhanced RTMP.
 *
 * Legacy:  [FrameType:4|CodecID:4] [AVCPacketType:8] [CTS:24]       = 5 bytes
 * E-RTMP:  [1|FrameType:3|PacketType:4] [FourCC:32] ([CTS:24] if
 *          PacketType == CodedFrames)                                = 5 or 8
 */

#define NGX_RTMP_VIDEO_TAG_HEADER       0   /* sequence header / start    */
#define NGX_RTMP_VIDEO_TAG_FRAMES       1   /* NAL units follow           */
#define NGX_RTMP_VIDEO_TAG_END          2   /* end of sequence            */
#define NGX_RTMP_VIDEO_TAG_OTHER        3   /* metadata, multitrack, ...  */

#define NGX_RTMP_FOURCC(a, b, c, d)                                          \
    (((uint32_t) (a) << 24) | ((uint32_t) (b) << 16) |                       \
     ((uint32_t) (c) << 8) | (uint32_t) (d))

#define NGX_RTMP_FOURCC_HVC1            NGX_RTMP_FOURCC('h', 'v', 'c', '1')
#define NGX_RTMP_FOURCC_AVC1            NGX_RTMP_FOURCC('a', 'v', 'c', '1')


typedef struct {
    ngx_uint_t                  ex_header;
    ngx_uint_t                  frame_type;   /* 1 key, 2 inter, 3 disp. */
    ngx_uint_t                  tag_type;     /* NGX_RTMP_VIDEO_TAG_*    */
    ngx_uint_t                  codec_id;     /* NGX_RTMP_VIDEO_* or 0   */
    uint32_t                    fourcc;       /* E-RTMP only             */
    int32_t                     cts;          /* signed, milliseconds    */
    size_t                      hdr_len;      /* bytes before payload    */
} ngx_rtmp_video_tag_t;


ngx_int_t ngx_rtmp_codec_parse_video_tag(ngx_chain_t *in,
    ngx_rtmp_video_tag_t *t);


extern ngx_module_t  ngx_rtmp_codec_module;


#endif /* _NGX_RTMP_LIVE_H_INCLUDED_ */
