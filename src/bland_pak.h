#ifndef BLAND_PAK_H
#define BLAND_PAK_H

/*
 * bland_pak.h - Compact indexed binary container, integrity hashes, and
 * reversible executable BCJ filters shared by tools/pack.c and main.c.
 */

#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define BLAND_PAK_MAGIC_START "BLNDPAK1"
#define BLAND_PAK_MAGIC_END   "1KAPDNLB"

#define BLAND_MAX_TOOLS       32
#define BLAND_TOOL_NAME_MAX   32
#define BLAND_ENTRY_WIRE_SIZE 72
#define BLAND_FOOTER_WIRE_SIZE 32

enum BlandCodec {
    BLAND_CODEC_RAW     = 0,
    BLAND_CODEC_DEFLATE = 1,
    BLAND_CODEC_XZ      = 2
};

enum BlandFilter {
    BLAND_FILTER_NONE  = 0,
    BLAND_FILTER_X86   = 1,
    BLAND_FILTER_ARM64 = 2
};

typedef struct BlandPakEntry {
    char     name[BLAND_TOOL_NAME_MAX];
    uint64_t offset;       /* Offset relative to payload start */
    uint64_t comp_size;    /* Compressed stream byte length */
    uint64_t raw_size;     /* Original uncompressed byte length */
    uint64_t content_hash; /* 64-bit FNV-1a hash of uncompressed binary */
    uint32_t raw_crc32;    /* IEEE CRC-32 of uncompressed binary */
    uint8_t  codec;        /* enum BlandCodec */
    uint8_t  filter;       /* enum BlandFilter */
    uint8_t  flags;
    uint8_t  reserved;
} BlandPakEntry;

typedef struct BlandPakFooter {
    uint8_t  magic_start[8];
    uint64_t payload_size; /* Total bytes: streams + TOC + footer */
    uint32_t entry_count;
    uint32_t toc_crc32;
    uint8_t  magic_end[8];
} BlandPakFooter;

/* Portable little-endian serialization */
static inline void bland_put_u32_le(uint8_t *dst, uint32_t v)
{
    dst[0] = (uint8_t)(v & 0xFFu);
    dst[1] = (uint8_t)((v >> 8) & 0xFFu);
    dst[2] = (uint8_t)((v >> 16) & 0xFFu);
    dst[3] = (uint8_t)((v >> 24) & 0xFFu);
}

static inline uint32_t bland_get_u32_le(const uint8_t *src)
{
    return ((uint32_t)src[0]) |
           ((uint32_t)src[1] << 8) |
           ((uint32_t)src[2] << 16) |
           ((uint32_t)src[3] << 24);
}

static inline void bland_put_u64_le(uint8_t *dst, uint64_t v)
{
    bland_put_u32_le(dst, (uint32_t)(v & 0xFFFFFFFFULL));
    bland_put_u32_le(dst + 4, (uint32_t)((v >> 32) & 0xFFFFFFFFULL));
}

static inline uint64_t bland_get_u64_le(const uint8_t *src)
{
    return ((uint64_t)bland_get_u32_le(src)) |
           ((uint64_t)bland_get_u32_le(src + 4) << 32);
}

static inline void bland_serialize_entry(uint8_t out[BLAND_ENTRY_WIRE_SIZE], const BlandPakEntry *e)
{
    memset(out, 0, BLAND_ENTRY_WIRE_SIZE);
    memcpy(out, e->name, BLAND_TOOL_NAME_MAX - 1);
    bland_put_u64_le(out + 32, e->offset);
    bland_put_u64_le(out + 40, e->comp_size);
    bland_put_u64_le(out + 48, e->raw_size);
    bland_put_u64_le(out + 56, e->content_hash);
    bland_put_u32_le(out + 64, e->raw_crc32);
    out[68] = e->codec;
    out[69] = e->filter;
    out[70] = e->flags;
    out[71] = e->reserved;
}

static inline void bland_deserialize_entry(BlandPakEntry *e, const uint8_t in[BLAND_ENTRY_WIRE_SIZE])
{
    memset(e, 0, sizeof(*e));
    memcpy(e->name, in, BLAND_TOOL_NAME_MAX - 1);
    e->name[BLAND_TOOL_NAME_MAX - 1] = '\0';
    e->offset       = bland_get_u64_le(in + 32);
    e->comp_size    = bland_get_u64_le(in + 40);
    e->raw_size     = bland_get_u64_le(in + 48);
    e->content_hash = bland_get_u64_le(in + 56);
    e->raw_crc32    = bland_get_u32_le(in + 64);
    e->codec        = in[68];
    e->filter       = in[69];
    e->flags        = in[70];
    e->reserved     = in[71];
}

static inline void bland_serialize_footer(uint8_t out[BLAND_FOOTER_WIRE_SIZE], const BlandPakFooter *f)
{
    memcpy(out, BLAND_PAK_MAGIC_START, 8);
    bland_put_u64_le(out + 8, f->payload_size);
    bland_put_u32_le(out + 16, f->entry_count);
    bland_put_u32_le(out + 20, f->toc_crc32);
    memcpy(out + 24, BLAND_PAK_MAGIC_END, 8);
}

static inline int bland_deserialize_footer(BlandPakFooter *f, const uint8_t in[BLAND_FOOTER_WIRE_SIZE])
{
    if (memcmp(in, BLAND_PAK_MAGIC_START, 8) != 0 ||
        memcmp(in + 24, BLAND_PAK_MAGIC_END, 8) != 0) {
        return -1;
    }
    memcpy(f->magic_start, in, 8);
    f->payload_size = bland_get_u64_le(in + 8);
    f->entry_count  = bland_get_u32_le(in + 16);
    f->toc_crc32    = bland_get_u32_le(in + 20);
    memcpy(f->magic_end, in + 24, 8);
    return 0;
}

/* 64-bit FNV-1a content hash */
static inline uint64_t bland_fnv1a64(const uint8_t *data, size_t len)
{
    uint64_t h = 14695981039346656037ULL;
    size_t i;
    for (i = 0; i < len; ++i) {
        h ^= (uint64_t)data[i];
        h *= 1099511628211ULL;
    }
    return h;
}

/* Compact tableless/nibble IEEE CRC-32 (small footprint, fast, zero external tables) */
static inline uint32_t bland_crc32(const uint8_t *data, size_t len)
{
    static const uint32_t tbl[16] = {
        0x00000000u, 0x1DB71064u, 0x3B6E20C8u, 0x26D930ACu,
        0x76DC4190u, 0x6B6B51F4u, 0x4DB26158u, 0x5005713Cu,
        0xEDB88320u, 0xF00F9344u, 0xD6D6A3E8u, 0xCB61B38Cu,
        0x9B64C2B0u, 0x86D3D2D4u, 0xA00AE278u, 0xBDBDF21Cu
    };
    uint32_t crc = 0xFFFFFFFFu;
    size_t i;
    for (i = 0; i < len; ++i) {
        crc ^= data[i];
        crc = (crc >> 4) ^ tbl[crc & 0x0Fu];
        crc = (crc >> 4) ^ tbl[crc & 0x0Fu];
    }
    return ~crc;
}

/*
 * Strictly bijective executable BCJ filters (encode and decode are exact
 * mathematical inverses on any arbitrary byte buffer).
 */
static inline void bland_bcj_x86(uint8_t *buf, size_t len, int encode)
{
    size_t i = 0;
    if (len < 5) {
        return;
    }
    while (i <= len - 5) {
        uint8_t op = buf[i];
        if (op == 0xE8u || op == 0xE9u) {
            uint32_t v = bland_get_u32_le(buf + i + 1);
            if (encode) {
                v += (uint32_t)i;
            } else {
                v -= (uint32_t)i;
            }
            bland_put_u32_le(buf + i + 1, v);
            i += 5;
        } else {
            i += 1;
        }
    }
}

static inline void bland_bcj_arm64(uint8_t *buf, size_t len, int encode)
{
    size_t i;
    for (i = 0; i + 4 <= len; i += 4) {
        uint32_t insn = bland_get_u32_le(buf + i);
        if ((insn & 0xFC000000u) == 0x94000000u) {
            uint32_t imm = insn & 0x03FFFFFFu;
            uint32_t pc_words = (uint32_t)(i >> 2);
            if (encode) {
                imm = (imm + pc_words) & 0x03FFFFFFu;
            } else {
                imm = (imm - pc_words) & 0x03FFFFFFu;
            }
            bland_put_u32_le(buf + i, 0x94000000u | imm);
        }
    }
}

static inline void bland_apply_filter(uint8_t *buf, size_t len, uint8_t filter, int encode)
{
    if (filter == BLAND_FILTER_X86) {
        bland_bcj_x86(buf, len, encode);
    } else if (filter == BLAND_FILTER_ARM64) {
        bland_bcj_arm64(buf, len, encode);
    }
}

static inline const char *bland_codec_name(uint8_t codec, uint8_t filter)
{
    if (codec == BLAND_CODEC_XZ) {
        if (filter == BLAND_FILTER_X86) return "lzma2+x86";
        if (filter == BLAND_FILTER_ARM64) return "lzma2+arm64";
        return "lzma2";
    }
    if (codec == BLAND_CODEC_DEFLATE) {
        if (filter == BLAND_FILTER_X86) return "deflate+x86";
        if (filter == BLAND_FILTER_ARM64) return "deflate+arm64";
        return "deflate";
    }
    return "raw";
}

#endif /* BLAND_PAK_H */
