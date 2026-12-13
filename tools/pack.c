/*
 * tools/pack.c - Build-time space-optimizing binary bundler for blandtools.
 *
 * Inspects each target subtool executable (ELF / Mach-O / PE), selects the
 * architecture-appropriate BCJ branch filter (x86 or ARM64), compresses with
 * LZMA2-9e (when liblzma is enabled) or DEFLATE-9 (via vendored pure-C zlib),
 * round-trip verifies integrity (CRC-32 + 64-bit FNV-1a), and writes either:
 *   1) A self-contained executable (stub + indexed BLNDPAK1 trailer),
 *   2) A standalone .pak archive, and/or
 *   3) A portable C source array (--c-out) for section-embedded builds.
 */

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if !defined(_WIN32)
#include <sys/stat.h>
#endif

#include "../src/bland_pak.h"
#include "zlib.h"

#if defined(BLAND_USE_LZMA)
#include <lzma.h>
#endif

static uint8_t *read_entire_file(const char *path, size_t *out_len)
{
    FILE *fp = fopen(path, "rb");
    long sz;
    uint8_t *buf;
    if (!fp) {
        fprintf(stderr, "pack: cannot open '%s': %s\n", path, strerror(errno));
        return NULL;
    }
    if (fseek(fp, 0, SEEK_END) != 0 || (sz = ftell(fp)) < 0 || fseek(fp, 0, SEEK_SET) != 0) {
        fprintf(stderr, "pack: failed to stat '%s'\n", path);
        fclose(fp);
        return NULL;
    }
    buf = (uint8_t *)malloc((size_t)sz + 1);
    if (!buf) {
        fprintf(stderr, "pack: out of memory reading '%s'\n", path);
        fclose(fp);
        return NULL;
    }
    if (sz > 0 && fread(buf, 1, (size_t)sz, fp) != (size_t)sz) {
        fprintf(stderr, "pack: short read on '%s'\n", path);
        free(buf);
        fclose(fp);
        return NULL;
    }
    fclose(fp);
    *out_len = (size_t)sz;
    return buf;
}

/* Auto-detect target CPU architecture from ELF, Mach-O, or PE binary header */
static uint8_t detect_binary_filter(const uint8_t *data, size_t len)
{
    /* ELF: 0x7F 'E' 'L' 'F', e_machine at offset 18 (LE) */
    if (len >= 20 && data[0] == 0x7Fu && data[1] == 'E' && data[2] == 'L' && data[3] == 'F') {
        uint16_t mach = (uint16_t)(data[18] | ((uint16_t)data[19] << 8));
        if (mach == 3u || mach == 62u) { /* EM_386 or EM_X86_64 */
            return BLAND_FILTER_X86;
        }
        if (mach == 183u) { /* EM_AARCH64 */
            return BLAND_FILTER_ARM64;
        }
    }

    /* Mach-O 64-bit LE: magic 0xFEEDFACF (CF FA ED FE), cputype at offset 4 */
    if (len >= 12 && data[0] == 0xCFu && data[1] == 0xFAu && data[2] == 0xEDu && data[3] == 0xFEu) {
        uint32_t cpu = bland_get_u32_le(data + 4);
        if (cpu == 0x01000007u || cpu == 0x00000007u) { /* CPU_TYPE_X86_64 / X86 */
            return BLAND_FILTER_X86;
        }
        if (cpu == 0x0100000Cu) { /* CPU_TYPE_ARM64 */
            return BLAND_FILTER_ARM64;
        }
    }

    /* PE/COFF: 'M' 'Z', e_lfanew at 0x3C -> 'P' 'E' 0 0 + Machine (uint16) */
    if (len >= 0x40 && data[0] == 'M' && data[1] == 'Z') {
        uint32_t pe_off = bland_get_u32_le(data + 0x3C);
        if ((size_t)pe_off + 6 <= len &&
            data[pe_off] == 'P' && data[pe_off + 1] == 'E' &&
            data[pe_off + 2] == 0 && data[pe_off + 3] == 0) {
            uint16_t mach = (uint16_t)(data[pe_off + 4] | ((uint16_t)data[pe_off + 5] << 8));
            if (mach == 0x014Cu || mach == 0x8664u) { /* I386 or AMD64 */
                return BLAND_FILTER_X86;
            }
            if (mach == 0xAA64u) { /* ARM64 */
                return BLAND_FILTER_ARM64;
            }
        }
    }

    return BLAND_FILTER_NONE;
}

static uint8_t parse_arch_override(const char *arch)
{
    if (!arch || strcmp(arch, "auto") == 0) return 0xFFu;
    if (strcmp(arch, "x86_64") == 0 || strcmp(arch, "amd64") == 0 || strcmp(arch, "x86") == 0) {
        return BLAND_FILTER_X86;
    }
    if (strcmp(arch, "arm64") == 0 || strcmp(arch, "aarch64") == 0) {
        return BLAND_FILTER_ARM64;
    }
    return BLAND_FILTER_NONE;
}

static int compress_deflate_bcj(const uint8_t *raw, size_t raw_len, uint8_t filter,
                                uint8_t **out_buf, size_t *out_len)
{
    uint8_t *filtered = (uint8_t *)malloc(raw_len > 0 ? raw_len : 1);
    uLongf bound;
    uint8_t *comp;
    int rc;

    if (!filtered) return -1;
    if (raw_len > 0) {
        memcpy(filtered, raw, raw_len);
        bland_apply_filter(filtered, raw_len, filter, 1);
    }

    bound = compressBound((uLong)raw_len);
    comp = (uint8_t *)malloc((size_t)bound);
    if (!comp) {
        free(filtered);
        return -1;
    }

    rc = compress2(comp, &bound, filtered, (uLong)raw_len, 9);
    free(filtered);
    if (rc != Z_OK) {
        free(comp);
        return -1;
    }

    /* Round-trip verify */
    {
        uint8_t *ver = (uint8_t *)malloc(raw_len > 0 ? raw_len : 1);
        uLongf ver_len = (uLongf)raw_len;
        if (!ver) {
            free(comp);
            return -1;
        }
        if (uncompress(ver, &ver_len, comp, bound) != Z_OK || (size_t)ver_len != raw_len) {
            free(ver);
            free(comp);
            return -1;
        }
        bland_apply_filter(ver, raw_len, filter, 0);
        if (raw_len > 0 && memcmp(ver, raw, raw_len) != 0) {
            fprintf(stderr, "pack: internal error: BCJ+DEFLATE round-trip mismatch\n");
            free(ver);
            free(comp);
            return -1;
        }
        free(ver);
    }

    *out_buf = comp;
    *out_len = (size_t)bound;
    return 0;
}

#if defined(BLAND_USE_LZMA)
static int compress_xz_bcj(const uint8_t *raw, size_t raw_len, uint8_t filter,
                           uint8_t **out_buf, size_t *out_len)
{
    lzma_options_lzma opt_lzma;
    lzma_filter filters[3];
    size_t fi = 0;
    size_t cap = raw_len + (raw_len >> 3) + 4096;
    uint8_t *comp;
    size_t out_pos = 0;
    lzma_ret ret;

    if (lzma_lzma_preset(&opt_lzma, 9u | LZMA_PRESET_EXTREME)) {
        return -1;
    }

    if (filter == BLAND_FILTER_X86) {
        filters[fi].id = LZMA_FILTER_X86;
        filters[fi].options = NULL;
        fi++;
    } else if (filter == BLAND_FILTER_ARM64) {
#ifdef LZMA_FILTER_ARM64
        filters[fi].id = LZMA_FILTER_ARM64;
        filters[fi].options = NULL;
        fi++;
#endif
    }

    filters[fi].id = LZMA_FILTER_LZMA2;
    filters[fi].options = &opt_lzma;
    fi++;
    filters[fi].id = LZMA_VLI_UNKNOWN;
    filters[fi].options = NULL;

    comp = (uint8_t *)malloc(cap);
    if (!comp) return -1;

    ret = lzma_stream_buffer_encode(filters, LZMA_CHECK_CRC64, NULL,
                                    raw, raw_len, comp, &out_pos, cap);
    if (ret != LZMA_OK) {
        free(comp);
        return -1;
    }

    /* Round-trip verify with lzma_stream_buffer_decode */
    {
        uint8_t *ver = (uint8_t *)malloc(raw_len > 0 ? raw_len : 1);
        uint64_t memlimit = UINT64_MAX;
        size_t in_pos = 0;
        size_t ver_pos = 0;
        if (!ver) {
            free(comp);
            return -1;
        }
        ret = lzma_stream_buffer_decode(&memlimit, 0, NULL,
                                        comp, &in_pos, out_pos,
                                        ver, &ver_pos, raw_len);
        if (ret != LZMA_OK || ver_pos != raw_len ||
            (raw_len > 0 && memcmp(ver, raw, raw_len) != 0)) {
            fprintf(stderr, "pack: internal error: XZ round-trip verification failed\n");
            free(ver);
            free(comp);
            return -1;
        }
        free(ver);
    }

    *out_buf = comp;
    *out_len = out_pos;
    return 0;
}
#endif

/* If stub already has an older BLNDPAK1 trailer appended, strip it cleanly */
static size_t strip_existing_trailer(const uint8_t *stub, size_t stub_len)
{
    BlandPakFooter f;
    if (stub_len >= BLAND_FOOTER_WIRE_SIZE &&
        bland_deserialize_footer(&f, stub + stub_len - BLAND_FOOTER_WIRE_SIZE) == 0 &&
        f.payload_size <= (uint64_t)stub_len &&
        f.payload_size >= BLAND_FOOTER_WIRE_SIZE) {
        return stub_len - (size_t)f.payload_size;
    }
    return stub_len;
}

static int write_c_embed(const char *c_path, const uint8_t *pak, size_t pak_len)
{
    FILE *fp = fopen(c_path, "wb");
    size_t i;
    if (!fp) {
        fprintf(stderr, "pack: cannot write '%s': %s\n", c_path, strerror(errno));
        return -1;
    }
    fprintf(fp, "/* Auto-generated by tools/pack - DO NOT EDIT */\n");
    fprintf(fp, "#include <stddef.h>\n\n");
    fprintf(fp, "const unsigned char bland_embedded_pak[%zu] = {\n", pak_len > 0 ? pak_len : 1);
    for (i = 0; i < pak_len; ++i) {
        if ((i & 15u) == 0) fprintf(fp, "    ");
        fprintf(fp, "0x%02Xu,", pak[i]);
        if ((i & 15u) == 15u || i + 1 == pak_len) fprintf(fp, "\n");
        else fprintf(fp, " ");
    }
    fprintf(fp, "};\n");
    fprintf(fp, "const size_t bland_embedded_pak_len = %zuu;\n", pak_len);
    if (fclose(fp) != 0) return -1;
    return 0;
}

static void print_usage(FILE *out)
{
    fprintf(out,
        "Usage: pack [options] <tool_name>=<binary_path> [...]\n\n"
        "Options:\n"
        "  --stub <path>      Input orchestrator executable stub\n"
        "  --out <path>       Output self-contained executable (stub + payload trailer)\n"
        "  --pak-out <path>   Write standalone .pak archive\n"
        "  --c-out <path>     Write portable C source array for section-embedded builds\n"
        "  --arch <arch>      BCJ filter: auto (default), x86_64, arm64, none\n"
        "  --codec <codec>    auto (default), xz, deflate, raw\n");
}

int main(int argc, char **argv)
{
    const char *stub_path = NULL;
    const char *out_path = NULL;
    const char *pak_out_path = NULL;
    const char *c_out_path = NULL;
    const char *arch_str = "auto";
    const char *codec_pref = "auto";

    BlandPakEntry entries[BLAND_MAX_TOOLS];
    uint8_t *streams[BLAND_MAX_TOOLS];
    uint32_t count = 0;
    uint64_t cur_offset = 0;
    uint64_t total_raw = 0;
    uint64_t total_comp = 0;
    uint8_t arch_override;
    int i;

    for (i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--stub") == 0 && i + 1 < argc) {
            stub_path = argv[++i];
        } else if (strcmp(argv[i], "--out") == 0 && i + 1 < argc) {
            out_path = argv[++i];
        } else if (strcmp(argv[i], "--pak-out") == 0 && i + 1 < argc) {
            pak_out_path = argv[++i];
        } else if (strcmp(argv[i], "--c-out") == 0 && i + 1 < argc) {
            c_out_path = argv[++i];
        } else if (strcmp(argv[i], "--arch") == 0 && i + 1 < argc) {
            arch_str = argv[++i];
        } else if (strcmp(argv[i], "--codec") == 0 && i + 1 < argc) {
            codec_pref = argv[++i];
        } else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
            print_usage(stdout);
            return 0;
        } else if (strchr(argv[i], '=') != NULL) {
            const char *eq = strchr(argv[i], '=');
            size_t name_len = (size_t)(eq - argv[i]);
            const char *bin_path = eq + 1;
            size_t raw_len = 0;
            uint8_t *raw_buf;
            uint8_t filter;
            uint8_t *best_buf = NULL;
            size_t best_len = 0;
            uint8_t best_codec = BLAND_CODEC_RAW;
            uint8_t best_filter = BLAND_FILTER_NONE;

            if (count >= BLAND_MAX_TOOLS) {
                fprintf(stderr, "pack: too many tools (max %d)\n", BLAND_MAX_TOOLS);
                return 1;
            }
            if (name_len == 0 || name_len >= BLAND_TOOL_NAME_MAX) {
                fprintf(stderr, "pack: invalid tool name in '%s'\n", argv[i]);
                return 1;
            }

            raw_buf = read_entire_file(bin_path, &raw_len);
            if (!raw_buf) return 1;

            arch_override = parse_arch_override(arch_str);
            filter = (arch_override == 0xFFu) ? detect_binary_filter(raw_buf, raw_len) : arch_override;

            /* Start with raw baseline */
            best_buf = (uint8_t *)malloc(raw_len > 0 ? raw_len : 1);
            if (!best_buf) {
                free(raw_buf);
                return 1;
            }
            if (raw_len > 0) memcpy(best_buf, raw_buf, raw_len);
            best_len = raw_len;
            best_codec = BLAND_CODEC_RAW;
            best_filter = BLAND_FILTER_NONE;

            if (strcmp(codec_pref, "raw") != 0) {
#if defined(BLAND_USE_LZMA)
                if (strcmp(codec_pref, "auto") == 0 || strcmp(codec_pref, "xz") == 0) {
                    uint8_t *xz_buf = NULL;
                    size_t xz_len = 0;
                    if (compress_xz_bcj(raw_buf, raw_len, filter, &xz_buf, &xz_len) == 0) {
                        if (xz_len < best_len || strcmp(codec_pref, "xz") == 0) {
                            free(best_buf);
                            best_buf = xz_buf;
                            best_len = xz_len;
                            best_codec = BLAND_CODEC_XZ;
                            best_filter = filter;
                        } else {
                            free(xz_buf);
                        }
                    } else if (strcmp(codec_pref, "xz") == 0) {
                        fprintf(stderr, "pack: XZ compression failed for '%s'\n", bin_path);
                        free(best_buf);
                        free(raw_buf);
                        return 1;
                    }
                }
#else
                if (strcmp(codec_pref, "xz") == 0) {
                    fprintf(stderr, "pack: built without BLAND_USE_LZMA; cannot force --codec xz\n");
                    free(best_buf);
                    free(raw_buf);
                    return 1;
                }
#endif

                if (strcmp(codec_pref, "auto") == 0 || strcmp(codec_pref, "deflate") == 0) {
                    uint8_t *def_buf = NULL;
                    size_t def_len = 0;
                    if (compress_deflate_bcj(raw_buf, raw_len, filter, &def_buf, &def_len) == 0) {
                        if (def_len < best_len || strcmp(codec_pref, "deflate") == 0) {
                            free(best_buf);
                            best_buf = def_buf;
                            best_len = def_len;
                            best_codec = BLAND_CODEC_DEFLATE;
                            best_filter = filter;
                        } else {
                            free(def_buf);
                        }
                    }
                    /* Also check plain deflate without BCJ in case binary has lots of non-code data */
                    if (filter != BLAND_FILTER_NONE) {
                        uint8_t *plain_buf = NULL;
                        size_t plain_len = 0;
                        if (compress_deflate_bcj(raw_buf, raw_len, BLAND_FILTER_NONE, &plain_buf, &plain_len) == 0) {
                            if (plain_len < best_len) {
                                free(best_buf);
                                best_buf = plain_buf;
                                best_len = plain_len;
                                best_codec = BLAND_CODEC_DEFLATE;
                                best_filter = BLAND_FILTER_NONE;
                            } else {
                                free(plain_buf);
                            }
                        }
                    }
                }
            }

            memset(&entries[count], 0, sizeof(entries[count]));
            memcpy(entries[count].name, argv[i], name_len);
            entries[count].name[name_len] = '\0';
            entries[count].offset       = cur_offset;
            entries[count].comp_size    = (uint64_t)best_len;
            entries[count].raw_size     = (uint64_t)raw_len;
            entries[count].content_hash = bland_fnv1a64(raw_buf, raw_len);
            entries[count].raw_crc32    = bland_crc32(raw_buf, raw_len);
            entries[count].codec        = best_codec;
            entries[count].filter       = best_filter;

            streams[count] = best_buf;
            cur_offset += (uint64_t)best_len;
            total_raw  += (uint64_t)raw_len;
            total_comp += (uint64_t)best_len;
            count++;

            free(raw_buf);
        } else {
            fprintf(stderr, "pack: unrecognized argument '%s'\n", argv[i]);
            print_usage(stderr);
            return 1;
        }
    }

    if (count == 0) {
        fprintf(stderr, "pack: at least one <tool>=<path> entry is required\n");
        return 1;
    }
    if (!out_path && !pak_out_path && !c_out_path) {
        fprintf(stderr, "pack: specify at least one of --out, --pak-out, or --c-out\n");
        return 1;
    }
    if (out_path && !stub_path) {
        fprintf(stderr, "pack: --out requires --stub <orchestrator_binary>\n");
        return 1;
    }

    /* Assemble complete payload buffer: [streams...][TOC][Footer] */
    {
        size_t toc_bytes = (size_t)count * BLAND_ENTRY_WIRE_SIZE;
        size_t pak_len = (size_t)cur_offset + toc_bytes + BLAND_FOOTER_WIRE_SIZE;
        uint8_t *pak = (uint8_t *)malloc(pak_len);
        uint8_t *toc_ptr;
        BlandPakFooter footer;
        uint32_t idx;

        if (!pak) {
            fprintf(stderr, "pack: out of memory assembling archive\n");
            return 1;
        }

        for (idx = 0; idx < count; ++idx) {
            if (entries[idx].comp_size > 0) {
                memcpy(pak + (size_t)entries[idx].offset, streams[idx], (size_t)entries[idx].comp_size);
            }
            free(streams[idx]);
        }

        toc_ptr = pak + (size_t)cur_offset;
        for (idx = 0; idx < count; ++idx) {
            bland_serialize_entry(toc_ptr + (size_t)idx * BLAND_ENTRY_WIRE_SIZE, &entries[idx]);
        }

        memset(&footer, 0, sizeof(footer));
        footer.payload_size = (uint64_t)pak_len;
        footer.entry_count  = count;
        footer.toc_crc32    = bland_crc32(toc_ptr, toc_bytes);
        bland_serialize_footer(toc_ptr + toc_bytes, &footer);

        if (pak_out_path) {
            FILE *fp = fopen(pak_out_path, "wb");
            if (!fp || fwrite(pak, 1, pak_len, fp) != pak_len || fclose(fp) != 0) {
                fprintf(stderr, "pack: failed writing '%s'\n", pak_out_path);
                free(pak);
                return 1;
            }
        }

        if (c_out_path) {
            if (write_c_embed(c_out_path, pak, pak_len) != 0) {
                free(pak);
                return 1;
            }
        }

        if (out_path) {
            size_t stub_len = 0;
            uint8_t *stub = read_entire_file(stub_path, &stub_len);
            size_t clean_stub_len;
            FILE *fp;
            if (!stub) {
                free(pak);
                return 1;
            }
            clean_stub_len = strip_existing_trailer(stub, stub_len);
            fp = fopen(out_path, "wb");
            if (!fp ||
                (clean_stub_len > 0 && fwrite(stub, 1, clean_stub_len, fp) != clean_stub_len) ||
                fwrite(pak, 1, pak_len, fp) != pak_len ||
                fclose(fp) != 0) {
                fprintf(stderr, "pack: failed writing bundled binary '%s'\n", out_path);
                free(stub);
                free(pak);
                return 1;
            }
#if !defined(_WIN32)
            chmod(out_path, 0755);
#endif
            free(stub);
        }

        printf("Packed %u tool(s) into payload (%.2f MiB raw -> %.2f MiB compressed, saved %.1f%%):\n",
               count,
               (double)total_raw / (1024.0 * 1024.0),
               (double)total_comp / (1024.0 * 1024.0),
               total_raw > 0 ? (100.0 * (1.0 - (double)total_comp / (double)total_raw)) : 0.0);
        for (idx = 0; idx < count; ++idx) {
            double ratio = entries[idx].raw_size > 0
                ? (100.0 * (double)entries[idx].comp_size / (double)entries[idx].raw_size)
                : 0.0;
            printf("  %-10s %9llu B -> %9llu B (%5.1f%%, %-13s hash=%016llx)\n",
                   entries[idx].name,
                   (unsigned long long)entries[idx].raw_size,
                   (unsigned long long)entries[idx].comp_size,
                   ratio,
                   bland_codec_name(entries[idx].codec, entries[idx].filter),
                   (unsigned long long)entries[idx].content_hash);
        }

        free(pak);
    }

    return 0;
}
