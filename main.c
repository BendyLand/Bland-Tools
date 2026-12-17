/*
 * main.c - blandtools orchestrator and on-demand compressed binary loader.
 *
 * Dispatches commands to embedded sub-binaries via full (`blcap`, `blconv`,
 * `bldiff`, `blfmt`, `blmake`, `blmath`) or short (`cap`, `conv`, `diff`,
 * `fmt`, `make`, `math`) names, supports persistent default-tool passthrough
 * (`blandtools use <tool>`), multi-call argv[0] symlink dispatch (including
 * `bl` -> `blandtools`), content-addressed lazy caching with automatic
 * stale-version pruning, and Linux zero-disk memfd execution.
 */

#define _GNU_SOURCE
#define _FILE_OFFSET_BITS 64

#include <ctype.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <direct.h>
#include <io.h>
#include <process.h>
#include <sys/stat.h>
#define BLAND_PATH_SEP '\\'
#define BLAND_EXE_EXT  ".exe"
#else
#include <dirent.h>
#include <fcntl.h>
#include <limits.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <mach-o/dyld.h>
#elif defined(__FreeBSD__)
#include <sys/sysctl.h>
#elif defined(__linux__)
#include <sys/syscall.h>
#ifndef MFD_CLOEXEC
#define MFD_CLOEXEC 0x0001U
#endif
#endif
#define BLAND_PATH_SEP '/'
#define BLAND_EXE_EXT  ""
extern char **environ;
#endif

#include "src/bland_pak.h"
#include "zlib.h"

#if defined(BLAND_USE_LZMA)
#include <lzma.h>
#endif

#if defined(BLAND_EMBEDDED_PAK)
extern const unsigned char bland_embedded_pak[];
extern const size_t bland_embedded_pak_len;
#endif

#ifndef BLANDTOOLS_VERSION
#define BLANDTOOLS_VERSION "0.3.1"
#endif

#define BLAND_PATH_MAX 4096

typedef struct BlandPakHandle {
    FILE          *fp;            /* Non-NULL when reading appended trailer */
    const uint8_t *mem;           /* Non-NULL when reading compiled-in section */
    size_t         mem_len;
    uint64_t       payload_start; /* Byte offset of payload start */
    BlandPakFooter footer;
    BlandPakEntry  entries[BLAND_MAX_TOOLS];
    int            loaded;
    char           self_path[BLAND_PATH_MAX];
} BlandPakHandle;

/* -------------------------------------------------------------------------
 * Portable 64-bit file positioning & filesystem helpers
 * ------------------------------------------------------------------------- */

static int bland_fseek64(FILE *fp, int64_t off, int whence)
{
#if defined(_WIN32)
    return _fseeki64(fp, off, whence);
#else
    return fseeko(fp, (off_t)off, whence);
#endif
}

static int64_t bland_ftell64(FILE *fp)
{
#if defined(_WIN32)
    return _ftelli64(fp);
#else
    return (int64_t)ftello(fp);
#endif
}

static int bland_isatty_stderr(void)
{
#if defined(_WIN32)
    return _isatty(_fileno(stderr));
#else
    return isatty(STDERR_FILENO);
#endif
}

static int bland_is_sep(char c)
{
    return c == '/' || c == '\\';
}

static int bland_mkdir_single(const char *path)
{
#if defined(_WIN32)
    if (_mkdir(path) == 0 || errno == EEXIST) return 0;
#else
    if (mkdir(path, 0755) == 0 || errno == EEXIST) return 0;
#endif
    return -1;
}

static int bland_mkdir_p(const char *dir)
{
    char tmp[BLAND_PATH_MAX];
    size_t len = strlen(dir);
    size_t i;

    if (len == 0 || len >= sizeof(tmp)) return -1;
    memcpy(tmp, dir, len + 1);

    while (len > 1 && bland_is_sep(tmp[len - 1])) {
        tmp[--len] = '\0';
    }

    for (i = 1; i < len; ++i) {
        if (bland_is_sep(tmp[i])) {
#if defined(_WIN32)
            if (i == 2 && tmp[1] == ':') continue;
#endif
            tmp[i] = '\0';
            if (bland_mkdir_single(tmp) != 0 && errno != EEXIST) {
                /* Continue; final mkdir checks actual target */
            }
            tmp[i] = BLAND_PATH_SEP;
        }
    }
    return bland_mkdir_single(tmp);
}

static int bland_resolve_self_exe(const char *argv0, char out[BLAND_PATH_MAX])
{
    out[0] = '\0';
#if defined(_WIN32)
    {
        DWORD n = GetModuleFileNameA(NULL, out, BLAND_PATH_MAX - 1);
        if (n > 0 && n < BLAND_PATH_MAX - 1) {
            out[n] = '\0';
            return 0;
        }
    }
#elif defined(__linux__)
    {
        ssize_t n = readlink("/proc/self/exe", out, BLAND_PATH_MAX - 1);
        if (n > 0) {
            out[n] = '\0';
            return 0;
        }
    }
#elif defined(__APPLE__)
    {
        uint32_t sz = BLAND_PATH_MAX;
        if (_NSGetExecutablePath(out, &sz) == 0) {
            return 0;
        }
    }
#elif defined(__FreeBSD__)
    {
        int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PATHNAME, -1 };
        size_t cb = BLAND_PATH_MAX;
        if (sysctl(mib, 4, out, &cb, NULL, 0) == 0 && cb > 0) {
            return 0;
        }
    }
#endif

    if (argv0 && argv0[0]) {
        if (strchr(argv0, '/') || strchr(argv0, '\\')) {
            snprintf(out, BLAND_PATH_MAX, "%s", argv0);
            return 0;
        }
        /* Search PATH as last resort */
        {
            const char *path_env = getenv("PATH");
            if (path_env) {
#if defined(_WIN32)
                const char sep = ';';
#else
                const char sep = ':';
#endif
                const char *p = path_env;
                while (*p) {
                    const char *end = strchr(p, sep);
                    size_t dlen = end ? (size_t)(end - p) : strlen(p);
                    if (dlen > 0 && dlen + strlen(argv0) + 8 < BLAND_PATH_MAX) {
                        char cand[BLAND_PATH_MAX];
                        memcpy(cand, p, dlen);
                        cand[dlen] = '\0';
                        snprintf(out, BLAND_PATH_MAX, "%s%c%s%s", cand, BLAND_PATH_SEP, argv0, BLAND_EXE_EXT);
#if defined(_WIN32)
                        if (_access(out, 0) == 0) return 0;
#else
                        if (access(out, X_OK) == 0) return 0;
#endif
                    }
                    if (!end) break;
                    p = end + 1;
                }
            }
        }
    }
    return -1;
}

static void bland_get_config_dir(char out[BLAND_PATH_MAX])
{
    const char *env = getenv("BLANDTOOLS_CONFIG_DIR");
    if (env && env[0]) {
        snprintf(out, BLAND_PATH_MAX, "%s", env);
        return;
    }
#if defined(_WIN32)
    env = getenv("APPDATA");
    if (env && env[0]) {
        snprintf(out, BLAND_PATH_MAX, "%s\\blandtools", env);
        return;
    }
    env = getenv("USERPROFILE");
    if (env && env[0]) {
        snprintf(out, BLAND_PATH_MAX, "%s\\.config\\blandtools", env);
        return;
    }
    snprintf(out, BLAND_PATH_MAX, ".\\blandtools-config");
#else
    env = getenv("XDG_CONFIG_HOME");
    if (env && env[0]) {
        snprintf(out, BLAND_PATH_MAX, "%s/blandtools", env);
        return;
    }
    env = getenv("HOME");
    if (env && env[0]) {
        snprintf(out, BLAND_PATH_MAX, "%s/.config/blandtools", env);
        return;
    }
    snprintf(out, BLAND_PATH_MAX, "/tmp/blandtools-config-%u", (unsigned)getuid());
#endif
}

static void bland_get_cache_dir(char out[BLAND_PATH_MAX])
{
    const char *env = getenv("BLANDTOOLS_CACHE_DIR");
    if (env && env[0]) {
        snprintf(out, BLAND_PATH_MAX, "%s", env);
        return;
    }
#if defined(_WIN32)
    env = getenv("LOCALAPPDATA");
    if (env && env[0]) {
        snprintf(out, BLAND_PATH_MAX, "%s\\blandtools\\cache", env);
        return;
    }
    env = getenv("TEMP");
    if (env && env[0]) {
        snprintf(out, BLAND_PATH_MAX, "%s\\blandtools-cache", env);
        return;
    }
    snprintf(out, BLAND_PATH_MAX, ".\\blandtools-cache");
#elif defined(__APPLE__)
    env = getenv("XDG_CACHE_HOME");
    if (env && env[0]) {
        snprintf(out, BLAND_PATH_MAX, "%s/blandtools", env);
        return;
    }
    env = getenv("HOME");
    if (env && env[0]) {
        snprintf(out, BLAND_PATH_MAX, "%s/Library/Caches/blandtools", env);
        return;
    }
    snprintf(out, BLAND_PATH_MAX, "/tmp/blandtools-cache-%u", (unsigned)getuid());
#else
    env = getenv("XDG_CACHE_HOME");
    if (env && env[0]) {
        snprintf(out, BLAND_PATH_MAX, "%s/blandtools", env);
        return;
    }
    env = getenv("HOME");
    if (env && env[0]) {
        snprintf(out, BLAND_PATH_MAX, "%s/.cache/blandtools", env);
        return;
    }
    snprintf(out, BLAND_PATH_MAX, "/tmp/blandtools-cache-%u", (unsigned)getuid());
#endif
}

/* Normalize tool names (strip path/.exe, lowercase) */
static void bland_normalize_tool_name(const char *raw, char out[BLAND_TOOL_NAME_MAX])
{
    const char *base = raw;
    const char *p;
    size_t len;
    size_t i;

    for (p = raw; *p; ++p) {
        if (bland_is_sep(*p)) base = p + 1;
    }

    len = strlen(base);
    if (len > 4) {
        const char *ext = base + len - 4;
        if (ext[0] == '.' &&
            tolower((unsigned char)ext[1]) == 'e' &&
            tolower((unsigned char)ext[2]) == 'x' &&
            tolower((unsigned char)ext[3]) == 'e') {
            len -= 4;
        }
    }

    if (len >= BLAND_TOOL_NAME_MAX) {
        out[0] = '\0';
        return;
    }

    for (i = 0; i < len; ++i) {
        out[i] = (char)tolower((unsigned char)base[i]);
    }
    out[len] = '\0';
}

static int bland_is_self_name(const char *norm_name)
{
    return (norm_name[0] == '\0' ||
            strcmp(norm_name, "bl") == 0 ||
            strcmp(norm_name, "bland") == 0 ||
            strcmp(norm_name, "blandtools") == 0 ||
            strcmp(norm_name, "bland-tools") == 0 ||
            strncmp(norm_name, "blandtools-", 11) == 0);
}

/* -------------------------------------------------------------------------
 * Indexed Payload TOC Loader & On-Demand Single-Entry Decompressor
 * ------------------------------------------------------------------------- */

static void pak_close(BlandPakHandle *h)
{
    if (h->fp) {
        fclose(h->fp);
        h->fp = NULL;
    }
    h->loaded = 0;
}

static int pak_parse_toc_bytes(BlandPakHandle *h, const uint8_t *toc_buf, size_t toc_bytes)
{
    uint32_t i;
    if (bland_crc32(toc_buf, toc_bytes) != h->footer.toc_crc32) {
        fprintf(stderr, "blandtools: embedded payload TOC checksum mismatch\n");
        return -1;
    }
    for (i = 0; i < h->footer.entry_count; ++i) {
        BlandPakEntry *e = &h->entries[i];
        bland_deserialize_entry(e, toc_buf + (size_t)i * BLAND_ENTRY_WIRE_SIZE);
        if (e->offset + e->comp_size > h->footer.payload_size - toc_bytes - BLAND_FOOTER_WIRE_SIZE) {
            fprintf(stderr, "blandtools: corrupt entry bounds for '%s'\n", e->name);
            return -1;
        }
    }
    h->loaded = 1;
    return 0;
}

static int pak_open(BlandPakHandle *h, const char *argv0)
{
    memset(h, 0, sizeof(*h));
    bland_resolve_self_exe(argv0, h->self_path);

#if defined(BLAND_EMBEDDED_PAK)
    if (bland_embedded_pak_len >= BLAND_FOOTER_WIRE_SIZE) {
        const uint8_t *f_ptr = bland_embedded_pak + bland_embedded_pak_len - BLAND_FOOTER_WIRE_SIZE;
        if (bland_deserialize_footer(&h->footer, f_ptr) == 0 &&
            h->footer.entry_count <= BLAND_MAX_TOOLS &&
            h->footer.payload_size <= (uint64_t)bland_embedded_pak_len) {
            size_t toc_bytes = (size_t)h->footer.entry_count * BLAND_ENTRY_WIRE_SIZE;
            if (toc_bytes + BLAND_FOOTER_WIRE_SIZE <= (size_t)h->footer.payload_size) {
                h->mem = bland_embedded_pak;
                h->mem_len = bland_embedded_pak_len;
                h->payload_start = (uint64_t)bland_embedded_pak_len - h->footer.payload_size;
                return pak_parse_toc_bytes(h, f_ptr - toc_bytes, toc_bytes);
            }
        }
    }
#endif

    if (!h->self_path[0]) {
        return -1;
    }

    h->fp = fopen(h->self_path, "rb");
    if (!h->fp) {
        return -1;
    }

    if (bland_fseek64(h->fp, 0, SEEK_END) != 0) {
        pak_close(h);
        return -1;
    }
    {
        int64_t file_sz = bland_ftell64(h->fp);
        uint8_t fbuf[BLAND_FOOTER_WIRE_SIZE];
        size_t toc_bytes;
        uint8_t *toc_buf;
        int rc;

        if (file_sz < (int64_t)BLAND_FOOTER_WIRE_SIZE) {
            pak_close(h);
            return -1;
        }
        if (bland_fseek64(h->fp, file_sz - (int64_t)BLAND_FOOTER_WIRE_SIZE, SEEK_SET) != 0 ||
            fread(fbuf, 1, BLAND_FOOTER_WIRE_SIZE, h->fp) != BLAND_FOOTER_WIRE_SIZE) {
            pak_close(h);
            return -1;
        }
        if (bland_deserialize_footer(&h->footer, fbuf) != 0) {
            /* Stub binary without appended payload yet */
            pak_close(h);
            return -1;
        }
        if (h->footer.entry_count == 0 ||
            h->footer.entry_count > BLAND_MAX_TOOLS ||
            h->footer.payload_size > (uint64_t)file_sz) {
            fprintf(stderr, "blandtools: invalid payload footer metadata\n");
            pak_close(h);
            return -1;
        }

        toc_bytes = (size_t)h->footer.entry_count * BLAND_ENTRY_WIRE_SIZE;
        if ((uint64_t)(toc_bytes + BLAND_FOOTER_WIRE_SIZE) > h->footer.payload_size) {
            pak_close(h);
            return -1;
        }

        h->payload_start = (uint64_t)file_sz - h->footer.payload_size;
        toc_buf = (uint8_t *)malloc(toc_bytes);
        if (!toc_buf) {
            pak_close(h);
            return -1;
        }

        if (bland_fseek64(h->fp, file_sz - (int64_t)BLAND_FOOTER_WIRE_SIZE - (int64_t)toc_bytes, SEEK_SET) != 0 ||
            fread(toc_buf, 1, toc_bytes, h->fp) != toc_bytes) {
            free(toc_buf);
            pak_close(h);
            return -1;
        }

        rc = pak_parse_toc_bytes(h, toc_buf, toc_bytes);
        free(toc_buf);
        if (rc != 0) {
            pak_close(h);
            return -1;
        }
    }
    return 0;
}

static const BlandPakEntry *pak_find_tool_mode(const BlandPakHandle *h,
                                               const char *raw_name,
                                               int allow_short_alias)
{
    char norm[BLAND_TOOL_NAME_MAX];
    char prefixed[BLAND_TOOL_NAME_MAX];
    uint32_t i;
    if (!h->loaded || !raw_name || !raw_name[0]) return NULL;
    bland_normalize_tool_name(raw_name, norm);
    if (!norm[0]) return NULL;

    /* 1. Exact match (e.g. "blfmt", "blmath") */
    for (i = 0; i < h->footer.entry_count; ++i) {
        if (strcmp(h->entries[i].name, norm) == 0) {
            return &h->entries[i];
        }
    }

    /* 2. Prefixless short-name match (e.g. "fmt" -> "blfmt", "math" -> "blmath") */
    if (allow_short_alias && strncmp(norm, "bl", 2) != 0 &&
        strlen(norm) + 2 < BLAND_TOOL_NAME_MAX) {
        snprintf(prefixed, sizeof(prefixed), "bl%s", norm);
        for (i = 0; i < h->footer.entry_count; ++i) {
            if (strcmp(h->entries[i].name, prefixed) == 0) {
                return &h->entries[i];
            }
        }
    }

    return NULL;
}

static const BlandPakEntry *pak_find_tool(const BlandPakHandle *h, const char *raw_name)
{
    return pak_find_tool_mode(h, raw_name, 1);
}

/* Decompress ONLY the requested tool's stream and verify CRC-32 & FNV-1a */
static int pak_decompress_entry(BlandPakHandle *h, const BlandPakEntry *e,
                                uint8_t **out_raw, size_t *out_len)
{
    size_t comp_len = (size_t)e->comp_size;
    size_t raw_len  = (size_t)e->raw_size;
    uint8_t *comp_buf = NULL;
    const uint8_t *comp_src = NULL;
    uint8_t *raw_buf = NULL;

    if (h->mem) {
        comp_src = h->mem + (size_t)(h->payload_start + e->offset);
    } else if (h->fp) {
        comp_buf = (uint8_t *)malloc(comp_len > 0 ? comp_len : 1);
        if (!comp_buf) {
            fprintf(stderr, "blandtools: out of memory allocating compressed buffer\n");
            return -1;
        }
        if (bland_fseek64(h->fp, (int64_t)(h->payload_start + e->offset), SEEK_SET) != 0 ||
            (comp_len > 0 && fread(comp_buf, 1, comp_len, h->fp) != comp_len)) {
            fprintf(stderr, "blandtools: failed reading compressed stream for '%s'\n", e->name);
            free(comp_buf);
            return -1;
        }
        comp_src = comp_buf;
    } else {
        return -1;
    }

    raw_buf = (uint8_t *)malloc(raw_len > 0 ? raw_len : 1);
    if (!raw_buf) {
        fprintf(stderr, "blandtools: out of memory allocating tool image (%zu bytes)\n", raw_len);
        free(comp_buf);
        return -1;
    }

    if (e->codec == BLAND_CODEC_RAW) {
        if (comp_len != raw_len) {
            free(raw_buf);
            free(comp_buf);
            return -1;
        }
        if (raw_len > 0) memcpy(raw_buf, comp_src, raw_len);
    } else if (e->codec == BLAND_CODEC_DEFLATE) {
        uLongf dest_len = (uLongf)raw_len;
        if (uncompress(raw_buf, &dest_len, comp_src, (uLong)comp_len) != Z_OK ||
            (size_t)dest_len != raw_len) {
            fprintf(stderr, "blandtools: DEFLATE decompression failed for '%s'\n", e->name);
            free(raw_buf);
            free(comp_buf);
            return -1;
        }
        bland_apply_filter(raw_buf, raw_len, e->filter, 0);
    } else if (e->codec == BLAND_CODEC_XZ) {
#if defined(BLAND_USE_LZMA)
        uint64_t memlimit = UINT64_MAX;
        size_t in_pos = 0;
        size_t out_pos = 0;
        lzma_ret ret = lzma_stream_buffer_decode(&memlimit, 0, NULL,
                                                 comp_src, &in_pos, comp_len,
                                                 raw_buf, &out_pos, raw_len);
        if (ret != LZMA_OK || out_pos != raw_len) {
            fprintf(stderr, "blandtools: LZMA2 decompression failed for '%s' (code %d)\n",
                    e->name, (int)ret);
            free(raw_buf);
            free(comp_buf);
            return -1;
        }
#else
        fprintf(stderr, "blandtools: '%s' requires LZMA2 decoder (rebuild with BLAND_USE_LZMA=1)\n",
                e->name);
        free(raw_buf);
        free(comp_buf);
        return -1;
#endif
    } else {
        fprintf(stderr, "blandtools: unsupported compression codec %u for '%s'\n",
                (unsigned)e->codec, e->name);
        free(raw_buf);
        free(comp_buf);
        return -1;
    }

    free(comp_buf);

    /* Verify integrity hashes before execution */
    if (bland_crc32(raw_buf, raw_len) != e->raw_crc32 ||
        bland_fnv1a64(raw_buf, raw_len) != e->content_hash) {
        fprintf(stderr, "blandtools: integrity verification failed for '%s'\n", e->name);
        free(raw_buf);
        return -1;
    }

    *out_raw = raw_buf;
    *out_len = raw_len;
    return 0;
}

/* -------------------------------------------------------------------------
 * Content-Addressed Cache Management & Execution Engines
 * ------------------------------------------------------------------------- */

static void bland_cache_entry_path(const char *cache_dir, const BlandPakEntry *e,
                                   char out[BLAND_PATH_MAX])
{
    snprintf(out, BLAND_PATH_MAX, "%s%c%s-%016llx%s",
             cache_dir, BLAND_PATH_SEP, e->name,
             (unsigned long long)e->content_hash, BLAND_EXE_EXT);
}

static int bland_is_cached_valid(const char *path, uint64_t expected_size)
{
#if defined(_WIN32)
    struct _stat64 st;
    if (_stat64(path, &st) != 0) return 0;
    return ((uint64_t)st.st_size == expected_size);
#else
    struct stat st;
    if (stat(path, &st) != 0) return 0;
    if (!S_ISREG(st.st_mode)) return 0;
    if ((uint64_t)st.st_size != expected_size) return 0;
    return (access(path, X_OK) == 0);
#endif
}

/* Remove older <tool>-<oldhash> binaries in cache_dir so updates never bloat disk */
static void bland_prune_stale_cache(const char *cache_dir, const BlandPakEntry *e,
                                    const char *keep_filename)
{
    char prefix[64];
    size_t plen;
    snprintf(prefix, sizeof(prefix), "%s-", e->name);
    plen = strlen(prefix);

#if defined(_WIN32)
    {
        char pattern[BLAND_PATH_MAX];
        WIN32_FIND_DATAA fd;
        HANDLE hFind;
        snprintf(pattern, sizeof(pattern), "%s\\%s*", cache_dir, prefix);
        hFind = FindFirstFileA(pattern, &fd);
        if (hFind != INVALID_HANDLE_VALUE) {
            do {
                if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) &&
                    strncmp(fd.cFileName, prefix, plen) == 0 &&
                    strcmp(fd.cFileName, keep_filename) != 0) {
                    char full[BLAND_PATH_MAX];
                    snprintf(full, sizeof(full), "%s\\%s", cache_dir, fd.cFileName);
                    _unlink(full);
                }
            } while (FindNextFileA(hFind, &fd));
            FindClose(hFind);
        }
    }
#else
    {
        DIR *d = opendir(cache_dir);
        struct dirent *de;
        if (!d) return;
        while ((de = readdir(d)) != NULL) {
            if (strncmp(de->d_name, prefix, plen) == 0 &&
                strcmp(de->d_name, keep_filename) != 0) {
                /* Ensure suffix looks like our 16-hex content hash */
                size_t k;
                int is_hex = 1;
                for (k = 0; k < 16; ++k) {
                    if (!isxdigit((unsigned char)de->d_name[plen + k])) {
                        is_hex = 0;
                        break;
                    }
                }
                if (is_hex && de->d_name[plen + 16] == '\0') {
                    char full[BLAND_PATH_MAX];
                    snprintf(full, sizeof(full), "%s/%s", cache_dir, de->d_name);
                    unlink(full);
                }
            }
        }
        closedir(d);
    }
#endif
}

static int bland_materialize_cached_tool(BlandPakHandle *h, const BlandPakEntry *e,
                                         char out_path[BLAND_PATH_MAX])
{
    char cache_dir[BLAND_PATH_MAX];
    char tmp_path[BLAND_PATH_MAX];
    char keep_name[128];
    uint8_t *raw = NULL;
    size_t raw_len = 0;

    bland_get_cache_dir(cache_dir);
    bland_cache_entry_path(cache_dir, e, out_path);

    /* Fast path: O(1) stat check with zero decompression */
    if (bland_is_cached_valid(out_path, e->raw_size)) {
        return 0;
    }

    if (bland_mkdir_p(cache_dir) != 0 && errno != EEXIST) {
        return -1;
    }

    if (pak_decompress_entry(h, e, &raw, &raw_len) != 0) {
        return -1;
    }

#if defined(_WIN32)
    snprintf(tmp_path, sizeof(tmp_path), "%s\\.tmp-%s-%lu-%016llx.exe",
             cache_dir, e->name, (unsigned long)GetCurrentProcessId(),
             (unsigned long long)e->content_hash);
    {
        FILE *fp = fopen(tmp_path, "wb");
        if (!fp || (raw_len > 0 && fwrite(raw, 1, raw_len, fp) != raw_len) || fclose(fp) != 0) {
            if (fp) fclose(fp);
            _unlink(tmp_path);
            free(raw);
            return -1;
        }
        free(raw);
        if (!MoveFileExA(tmp_path, out_path, MOVEFILE_REPLACE_EXISTING)) {
            _unlink(tmp_path);
            if (!bland_is_cached_valid(out_path, e->raw_size)) {
                return -1;
            }
        }
    }
#else
    snprintf(tmp_path, sizeof(tmp_path), "%s/.tmp-%s-%lu-%016llx",
             cache_dir, e->name, (unsigned long)getpid(),
             (unsigned long long)e->content_hash);
    {
        int fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC, 0755);
        size_t written = 0;
        if (fd < 0) {
            free(raw);
            return -1;
        }
        while (written < raw_len) {
            ssize_t n = write(fd, raw + written, raw_len - written);
            if (n < 0) {
                if (errno == EINTR) continue;
                close(fd);
                unlink(tmp_path);
                free(raw);
                return -1;
            }
            written += (size_t)n;
        }
        (void)fchmod(fd, 0755);
        if (close(fd) != 0) {
            unlink(tmp_path);
            free(raw);
            return -1;
        }
        free(raw);

        if (rename(tmp_path, out_path) != 0) {
            unlink(tmp_path);
            if (!bland_is_cached_valid(out_path, e->raw_size)) {
                return -1;
            }
        }
    }
#endif

    snprintf(keep_name, sizeof(keep_name), "%s-%016llx%s",
             e->name, (unsigned long long)e->content_hash, BLAND_EXE_EXT);
    bland_prune_stale_cache(cache_dir, e, keep_name);
    return 0;
}

#if defined(__linux__) && defined(SYS_memfd_create)
static int bland_exec_memfd(BlandPakHandle *h, const BlandPakEntry *e,
                            int child_argc, char **child_args)
{
    uint8_t *raw = NULL;
    size_t raw_len = 0;
    int mfd;
    size_t written = 0;
    char **exec_argv;
    int i;

    if (pak_decompress_entry(h, e, &raw, &raw_len) != 0) {
        return -1;
    }
    pak_close(h);

    mfd = (int)syscall(SYS_memfd_create, e->name, MFD_CLOEXEC);
    if (mfd < 0) {
        free(raw);
        return -1;
    }

    while (written < raw_len) {
        ssize_t n = write(mfd, raw + written, raw_len - written);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(mfd);
            free(raw);
            return -1;
        }
        written += (size_t)n;
    }
    free(raw);

    exec_argv = (char **)malloc(((size_t)child_argc + 2) * sizeof(char *));
    if (!exec_argv) {
        close(mfd);
        return -1;
    }
    exec_argv[0] = (char *)e->name;
    for (i = 0; i < child_argc; ++i) {
        exec_argv[i + 1] = child_args[i];
    }
    exec_argv[child_argc + 1] = NULL;

    (void)fexecve(mfd, exec_argv, environ);
    {
        char proc_fd_path[64];
        snprintf(proc_fd_path, sizeof(proc_fd_path), "/proc/self/fd/%d", mfd);
        (void)execv(proc_fd_path, exec_argv);
    }

    free(exec_argv);
    close(mfd);
    return -1;
}
#endif

#if defined(_WIN32)
/* Proper Win32 CommandLineToArgvW argument quoting */
static void win32_append_quoted(char **buf, size_t *len, size_t *cap, const char *arg)
{
    int need_quote = (arg[0] == '\0' || strpbrk(arg, " \t\n\v\"") != NULL);
    size_t extra = strlen(arg) * 2 + 8;
    if (*len + extra >= *cap) {
        *cap = (*cap + extra) * 2;
        *buf = (char *)realloc(*buf, *cap);
    }
    if (*len > 0) (*buf)[(*len)++] = ' ';
    if (!need_quote) {
        size_t alen = strlen(arg);
        memcpy(*buf + *len, arg, alen);
        *len += alen;
        (*buf)[*len] = '\0';
        return;
    }

    (*buf)[(*len)++] = '"';
    {
        const char *p = arg;
        while (*p) {
            size_t bs = 0;
            while (*p == '\\') {
                bs++;
                p++;
            }
            if (*p == '\0') {
                size_t k;
                for (k = 0; k < bs * 2; ++k) (*buf)[(*len)++] = '\\';
                break;
            } else if (*p == '"') {
                size_t k;
                for (k = 0; k < bs * 2 + 1; ++k) (*buf)[(*len)++] = '\\';
                (*buf)[(*len)++] = '"';
                p++;
            } else {
                size_t k;
                for (k = 0; k < bs; ++k) (*buf)[(*len)++] = '\\';
                (*buf)[(*len)++] = *p++;
            }
        }
    }
    (*buf)[(*len)++] = '"';
    (*buf)[*len] = '\0';
}
#endif

static int bland_dispatch_entry(BlandPakHandle *h, const BlandPakEntry *e,
                                int child_argc, char **child_args, int force_memfd)
{
    char bin_path[BLAND_PATH_MAX];
    const char *exec_mode = getenv("BLANDTOOLS_EXEC");
    int want_memfd = force_memfd || (exec_mode && strcmp(exec_mode, "memfd") == 0);

#if defined(__linux__) && defined(SYS_memfd_create)
    if (want_memfd) {
        if (bland_exec_memfd(h, e, child_argc, child_args) == 0) {
            return 0;
        }
    }
#else
    (void)want_memfd;
#endif

    if (bland_materialize_cached_tool(h, e, bin_path) != 0) {
#if defined(__linux__) && defined(SYS_memfd_create)
        /* Automatic zero-disk fallback if cache filesystem is read-only */
        if (bland_exec_memfd(h, e, child_argc, child_args) == 0) {
            return 0;
        }
#endif
        fprintf(stderr, "blandtools: failed to load subtool '%s'\n", e->name);
        pak_close(h);
        return 127;
    }

    /* Release open handle to blandtools binary before replacing/spawning */
    pak_close(h);

#if defined(_WIN32)
    {
        size_t cap = 512, len = 0;
        char *cmdline = (char *)malloc(cap);
        STARTUPINFOA si;
        PROCESS_INFORMATION pi;
        DWORD exit_code = 1;
        int i;

        if (!cmdline) return 127;
        cmdline[0] = '\0';
        win32_append_quoted(&cmdline, &len, &cap, e->name);
        for (i = 0; i < child_argc; ++i) {
            win32_append_quoted(&cmdline, &len, &cap, child_args[i]);
        }

        memset(&si, 0, sizeof(si));
        si.cb = sizeof(si);
        memset(&pi, 0, sizeof(pi));

        if (!CreateProcessA(bin_path, cmdline, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi)) {
            fprintf(stderr, "blandtools: CreateProcess failed for '%s' (err=%lu)\n",
                    bin_path, (unsigned long)GetLastError());
            free(cmdline);
            return 127;
        }
        free(cmdline);
        SetConsoleCtrlHandler(NULL, TRUE);
        WaitForSingleObject(pi.hProcess, INFINITE);
        GetExitCodeProcess(pi.hProcess, &exit_code);
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
        return (int)exit_code;
    }
#else
    {
        char **exec_argv = (char **)malloc(((size_t)child_argc + 2) * sizeof(char *));
        int i;
        if (!exec_argv) return 127;
        exec_argv[0] = (char *)e->name;
        for (i = 0; i < child_argc; ++i) {
            exec_argv[i + 1] = child_args[i];
        }
        exec_argv[child_argc + 1] = NULL;

        execv(bin_path, exec_argv);
        fprintf(stderr, "blandtools: execv('%s') failed: %s\n", bin_path, strerror(errno));
        free(exec_argv);
        return 127;
    }
#endif
}

/* -------------------------------------------------------------------------
 * Persistent Default Tool Configuration (`blandtools use ...`)
 * ------------------------------------------------------------------------- */

static void bland_default_tool_file(char out[BLAND_PATH_MAX])
{
    char dir[BLAND_PATH_MAX];
    bland_get_config_dir(dir);
    snprintf(out, BLAND_PATH_MAX, "%s%cdefault_tool", dir, BLAND_PATH_SEP);
}

static int bland_read_default_tool(char out[BLAND_TOOL_NAME_MAX])
{
    const char *env_def = getenv("BLANDTOOLS_DEFAULT");
    char cfg_path[BLAND_PATH_MAX];
    char buf[128];
    FILE *fp;
    size_t i = 0;

    out[0] = '\0';
    if (env_def && env_def[0]) {
        bland_normalize_tool_name(env_def, out);
        return out[0] ? 0 : -1;
    }

    bland_default_tool_file(cfg_path);
    fp = fopen(cfg_path, "rb");
    if (!fp) return -1;
    if (!fgets(buf, sizeof(buf), fp)) {
        fclose(fp);
        return -1;
    }
    fclose(fp);

    while (buf[i] && !isspace((unsigned char)buf[i])) i++;
    buf[i] = '\0';
    bland_normalize_tool_name(buf, out);
    return out[0] ? 0 : -1;
}

static int bland_write_default_tool(const char *tool_name)
{
    char dir[BLAND_PATH_MAX];
    char cfg_path[BLAND_PATH_MAX];
    FILE *fp;

    bland_get_config_dir(dir);
    if (bland_mkdir_p(dir) != 0 && errno != EEXIST) {
        fprintf(stderr, "blandtools: failed creating config dir '%s': %s\n", dir, strerror(errno));
        return -1;
    }
    snprintf(cfg_path, sizeof(cfg_path), "%s%cdefault_tool", dir, BLAND_PATH_SEP);

    if (!tool_name || !tool_name[0]) {
#if defined(_WIN32)
        _unlink(cfg_path);
#else
        unlink(cfg_path);
#endif
        return 0;
    }

    fp = fopen(cfg_path, "wb");
    if (!fp) {
        fprintf(stderr, "blandtools: cannot write '%s': %s\n", cfg_path, strerror(errno));
        return -1;
    }
    fprintf(fp, "%s\n", tool_name);
    if (fclose(fp) != 0) return -1;
    return 0;
}

/* -------------------------------------------------------------------------
 * Orchestrator CLI Commands (use, list, cache, links, help)
 * ------------------------------------------------------------------------- */

static void bland_format_tool_label(const BlandPakEntry *e, char out[64])
{
    if (strncmp(e->name, "bl", 2) == 0 && e->name[2] != '\0') {
        snprintf(out, 64, "%s (%s)", e->name, e->name + 2);
    } else {
        snprintf(out, 64, "%s", e->name);
    }
}

static void bland_print_tools_table(const BlandPakHandle *h)
{
    char cache_dir[BLAND_PATH_MAX];
    uint32_t i;
    uint64_t total_raw = 0;
    uint64_t total_comp = 0;

    if (!h->loaded || h->footer.entry_count == 0) {
        printf("  (no embedded tool payload attached — build with 'make' or './scripts/build.sh')\n");
        return;
    }

    bland_get_cache_dir(cache_dir);
    printf("  %-16s %10s %10s %7s  %-13s %-10s\n",
           "TOOL (ALIAS)", "RAW", "PACKED", "SAVED", "CODEC", "STATE");
    printf("  %-16s %10s %10s %7s  %-13s %-10s\n",
           "------------", "---", "------", "-----", "-----", "-----");

    for (i = 0; i < h->footer.entry_count; ++i) {
        const BlandPakEntry *e = &h->entries[i];
        char label[64];
        char cpath[BLAND_PATH_MAX];
        int cached;
        double saved = e->raw_size > 0
            ? (100.0 * (1.0 - (double)e->comp_size / (double)e->raw_size))
            : 0.0;
        bland_format_tool_label(e, label);
        bland_cache_entry_path(cache_dir, e, cpath);
        cached = bland_is_cached_valid(cpath, e->raw_size);

        printf("  %-16s %7.2f MB %7.2f MB %6.1f%%  %-13s %-10s\n",
               label,
               (double)e->raw_size / (1024.0 * 1024.0),
               (double)e->comp_size / (1024.0 * 1024.0),
               saved,
               bland_codec_name(e->codec, e->filter),
               cached ? "cached" : "on-demand");

        total_raw  += e->raw_size;
        total_comp += e->comp_size;
    }

    if (total_raw > 0) {
        printf("\n  Bundle total: %.2f MB raw -> %.2f MB packed (%.1f%% space saved)\n",
               (double)total_raw / (1024.0 * 1024.0),
               (double)total_comp / (1024.0 * 1024.0),
               100.0 * (1.0 - (double)total_comp / (double)total_raw));
    }
}

static void bland_print_help(const BlandPakHandle *h, const char *default_tool)
{
    printf("blandtools v%s - Unified multi-tool orchestrator\n\n", BLANDTOOLS_VERSION);
    printf("Usage:\n");
    printf("  blandtools <tool> [args...]        Run an embedded subtool (e.g. 'blfmt' or 'fmt')\n");
    printf("  bl <tool> [args...]                Short alias form (e.g. 'bl fmt', 'bl math')\n");
    printf("  blandtools use <tool>              Set persistent default tool (accepts full or short name)\n");
    printf("  blandtools use --clear             Clear default tool (aliases: none, reset, -c)\n");
    printf("  blandtools use                     Show current default tool\n");
    printf("  blandtools [args...]               Pass through to default tool (when configured)\n");
    printf("  blandtools -- [args...]            Force passthrough to default tool\n\n");
    printf("Orchestrator Management:\n");
    printf("  blandtools --bland-list            Show embedded tools, compression, & cache state\n");
    printf("  blandtools --bland-cache [cmd]     Manage on-demand cache: status|warm|clean|path\n");
    printf("  blandtools --bland-links <dir>     Create 'bl' + 'bl*' tool symlinks in <dir>\n");
    printf("  blandtools --bland-help            Show this orchestrator help menu\n");
    printf("  blandtools --bland-version         Print orchestrator version\n\n");
    printf("Active default tool: %s\n\n", (default_tool && default_tool[0]) ? default_tool : "(none)");
    printf("Embedded tools:\n");
    bland_print_tools_table(h);
}

static int cmd_use(const BlandPakHandle *h, int argc, char **argv)
{
    char current[BLAND_TOOL_NAME_MAX];
    char target[BLAND_TOOL_NAME_MAX];
    const BlandPakEntry *matched = NULL;

    if (argc == 0) {
        if (bland_read_default_tool(current) == 0) {
            matched = pak_find_tool(h, current);
            printf("Active default tool: %s\n", matched ? matched->name : current);
        } else {
            printf("Active default tool: (none)\n");
        }
        if (h->loaded && h->footer.entry_count > 0) {
            uint32_t i;
            printf("Available tools:");
            for (i = 0; i < h->footer.entry_count; ++i) {
                const char *nm = h->entries[i].name;
                if (strncmp(nm, "bl", 2) == 0 && nm[2] != '\0') {
                    printf(" %s/%s", nm, nm + 2);
                } else {
                    printf(" %s", nm);
                }
            }
            printf("\n");
        }
        return 0;
    }

    if (strcmp(argv[0], "--clear") == 0 || strcmp(argv[0], "-c") == 0 ||
        strcmp(argv[0], "clear") == 0 || strcmp(argv[0], "none") == 0 ||
        strcmp(argv[0], "reset") == 0 || strcmp(argv[0], "off") == 0) {
        if (bland_write_default_tool(NULL) != 0) return 1;
        printf("Cleared default tool.\n");
        return 0;
    }

    bland_normalize_tool_name(argv[0], target);
    if (!target[0]) {
        fprintf(stderr, "blandtools: invalid tool name '%s'\n", argv[0]);
        return 1;
    }

    if (h->loaded) {
        matched = pak_find_tool(h, target);
        if (!matched) {
            uint32_t i;
            fprintf(stderr, "blandtools: unknown tool '%s' (available:", argv[0]);
            for (i = 0; i < h->footer.entry_count; ++i) {
                const char *nm = h->entries[i].name;
                if (strncmp(nm, "bl", 2) == 0 && nm[2] != '\0') {
                    fprintf(stderr, " %s/%s", nm, nm + 2);
                } else {
                    fprintf(stderr, " %s", nm);
                }
            }
            fprintf(stderr, ")\n");
            return 1;
        }
        snprintf(target, sizeof(target), "%s", matched->name);
    }

    if (bland_write_default_tool(target) != 0) return 1;
    printf("Default tool set to '%s'.\n", target);
    return 0;
}

static int cmd_cache(BlandPakHandle *h, const char *subcmd)
{
    char cache_dir[BLAND_PATH_MAX];
    bland_get_cache_dir(cache_dir);

    if (!subcmd || strcmp(subcmd, "status") == 0) {
        printf("Cache directory: %s\n\n", cache_dir);
        bland_print_tools_table(h);
        return 0;
    }
    if (strcmp(subcmd, "path") == 0) {
        printf("%s\n", cache_dir);
        return 0;
    }
    if (strcmp(subcmd, "warm") == 0) {
        uint32_t i;
        if (!h->loaded) {
            fprintf(stderr, "blandtools: no embedded payload attached\n");
            return 1;
        }
        for (i = 0; i < h->footer.entry_count; ++i) {
            char out[BLAND_PATH_MAX];
            if (bland_materialize_cached_tool(h, &h->entries[i], out) != 0) {
                fprintf(stderr, "blandtools: failed warming '%s'\n", h->entries[i].name);
                return 1;
            }
            printf("  cached %-10s -> %s\n", h->entries[i].name, out);
        }
        return 0;
    }
    if (strcmp(subcmd, "clean") == 0) {
        int removed = 0;
#if defined(_WIN32)
        char pattern[BLAND_PATH_MAX];
        WIN32_FIND_DATAA fd;
        HANDLE hFind;
        snprintf(pattern, sizeof(pattern), "%s\\*", cache_dir);
        hFind = FindFirstFileA(pattern, &fd);
        if (hFind != INVALID_HANDLE_VALUE) {
            do {
                if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) {
                    char full[BLAND_PATH_MAX];
                    snprintf(full, sizeof(full), "%s\\%s", cache_dir, fd.cFileName);
                    if (_unlink(full) == 0) removed++;
                }
            } while (FindNextFileA(hFind, &fd));
            FindClose(hFind);
        }
#else
        DIR *d = opendir(cache_dir);
        if (d) {
            struct dirent *de;
            while ((de = readdir(d)) != NULL) {
                if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
                {
                    char full[BLAND_PATH_MAX];
                    snprintf(full, sizeof(full), "%s/%s", cache_dir, de->d_name);
                    if (unlink(full) == 0) removed++;
                }
            }
            closedir(d);
        }
#endif
        printf("Cleaned %d cached binary file(s) from %s.\n", removed, cache_dir);
        return 0;
    }

    fprintf(stderr, "blandtools: unknown cache command '%s' (expected status|warm|clean|path)\n", subcmd);
    return 1;
}

static int bland_create_single_link(const char *self_path, const char *target_dir, const char *link_name)
{
    char link_path[BLAND_PATH_MAX];
    snprintf(link_path, sizeof(link_path), "%s%c%s%s",
             target_dir, BLAND_PATH_SEP, link_name, BLAND_EXE_EXT);
#if defined(_WIN32)
    if (!CopyFileA(self_path, link_path, FALSE)) {
        fprintf(stderr, "blandtools: failed creating '%s'\n", link_path);
        return -1;
    }
#else
    unlink(link_path);
    if (symlink(self_path, link_path) != 0) {
        fprintf(stderr, "blandtools: symlink '%s' -> '%s' failed: %s\n",
                link_path, self_path, strerror(errno));
        return -1;
    }
#endif
    printf("  linked %s -> %s\n", link_path, self_path);
    return 0;
}

static int cmd_links(const BlandPakHandle *h, const char *target_dir)
{
    uint32_t i;
    if (!target_dir || !target_dir[0]) {
        fprintf(stderr, "blandtools: usage: blandtools --bland-links <directory>\n");
        return 1;
    }
    if (!h->loaded || !h->self_path[0]) {
        fprintf(stderr, "blandtools: cannot install links without an embedded payload\n");
        return 1;
    }
    if (bland_mkdir_p(target_dir) != 0 && errno != EEXIST) {
        fprintf(stderr, "blandtools: cannot create directory '%s': %s\n", target_dir, strerror(errno));
        return 1;
    }

    /* Install short orchestrator link `bl -> blandtools` */
    if (bland_create_single_link(h->self_path, target_dir, "bl") != 0) {
        return 1;
    }

    /* Install prefixed per-tool links (`blfmt`, `bldiff`, ...) without shadowing system `make`/`diff`/`fmt` */
    for (i = 0; i < h->footer.entry_count; ++i) {
        if (bland_create_single_link(h->self_path, target_dir, h->entries[i].name) != 0) {
            return 1;
        }
    }
    return 0;
}

/* -------------------------------------------------------------------------
 * Entry Point
 * ------------------------------------------------------------------------- */

int main(int argc, char **argv)
{
    BlandPakHandle pak;
    char invoked_name[BLAND_TOOL_NAME_MAX];
    char default_tool[BLAND_TOOL_NAME_MAX];
    const BlandPakEntry *entry;
    int force_memfd = 0;
    int arg_off = 1;
    int rc;

    (void)pak_open(&pak, argc > 0 ? argv[0] : NULL);

    /* 1. Multi-call argv[0] dispatch (e.g. symlinked `blfmt -> blandtools`, exact match only) */
    if (argc > 0 && argv[0]) {
        bland_normalize_tool_name(argv[0], invoked_name);
        if (!bland_is_self_name(invoked_name)) {
            entry = pak_find_tool_mode(&pak, invoked_name, 0);
            if (entry) {
                return bland_dispatch_entry(&pak, entry, argc - 1, argv + 1, 0);
            }
        }
    }

    /* Optional --bland-memfd prefix modifier */
    if (arg_off < argc && strcmp(argv[arg_off], "--bland-memfd") == 0) {
        force_memfd = 1;
        arg_off++;
    }

    default_tool[0] = '\0';
    (void)bland_read_default_tool(default_tool);

    /* 2. Always-available orchestrator flags (--bland-*) */
    if (arg_off < argc) {
        const char *cmd = argv[arg_off];
        if (strcmp(cmd, "--bland-help") == 0) {
            bland_print_help(&pak, default_tool);
            pak_close(&pak);
            return 0;
        }
        if (strcmp(cmd, "--bland-version") == 0) {
            printf("blandtools %s\n", BLANDTOOLS_VERSION);
            pak_close(&pak);
            return 0;
        }
        if (strcmp(cmd, "--bland-list") == 0) {
            bland_print_tools_table(&pak);
            pak_close(&pak);
            return 0;
        }
        if (strcmp(cmd, "--bland-cache") == 0) {
            rc = cmd_cache(&pak, (arg_off + 1 < argc) ? argv[arg_off + 1] : "status");
            pak_close(&pak);
            return rc;
        }
        if (strcmp(cmd, "--bland-links") == 0) {
            rc = cmd_links(&pak, (arg_off + 1 < argc) ? argv[arg_off + 1] : NULL);
            pak_close(&pak);
            return rc;
        }
    }

    /* 3. Default tool selector: `blandtools use [tool|--clear]` / `unuse` */
    if (arg_off < argc && strcmp(argv[arg_off], "use") == 0) {
        rc = cmd_use(&pak, argc - (arg_off + 1), argv + arg_off + 1);
        pak_close(&pak);
        return rc;
    }
    if (arg_off < argc && strcmp(argv[arg_off], "unuse") == 0) {
        const char *clr = "--clear";
        rc = cmd_use(&pak, 1, (char **)&clr);
        pak_close(&pak);
        return rc;
    }

    /* 4. Explicit tool invocation: `blandtools <tool> [args...]` */
    if (arg_off < argc && argv[arg_off][0] != '-') {
        entry = pak_find_tool(&pak, argv[arg_off]);
        if (entry) {
            return bland_dispatch_entry(&pak, entry,
                                        argc - (arg_off + 1), argv + arg_off + 1,
                                        force_memfd);
        }
    }

    /* 5. Explicit passthrough separator: `blandtools -- [args...]` */
    if (arg_off < argc && strcmp(argv[arg_off], "--") == 0) {
        if (!default_tool[0]) {
            fprintf(stderr, "blandtools: '--' passthrough requires a default tool (set with 'blandtools use <tool>')\n");
            pak_close(&pak);
            return 1;
        }
        entry = pak_find_tool(&pak, default_tool);
        if (!entry) {
            fprintf(stderr, "blandtools: configured default tool '%s' is not embedded in this build\n", default_tool);
            pak_close(&pak);
            return 1;
        }
        return bland_dispatch_entry(&pak, entry,
                                    argc - (arg_off + 1), argv + arg_off + 1,
                                    force_memfd);
    }

    /* 6. Active default tool passthrough: `blandtools [args...]` */
    if (default_tool[0]) {
        entry = pak_find_tool(&pak, default_tool);
        if (entry) {
            if (argc - arg_off == 1 &&
                (strcmp(argv[arg_off], "--help") == 0 || strcmp(argv[arg_off], "-h") == 0) &&
                bland_isatty_stderr()) {
                fprintf(stderr,
                        "[blandtools: default tool '%s' active — run 'blandtools --bland-help' or 'blandtools use --clear' for orchestrator options]\n",
                        entry->name);
            }
            return bland_dispatch_entry(&pak, entry,
                                        argc - arg_off, argv + arg_off,
                                        force_memfd);
        }
        fprintf(stderr, "blandtools: configured default tool '%s' is not available in this binary\n",
                default_tool);
        pak_close(&pak);
        return 1;
    }

    /* 7. Shorthand management commands when no default tool is set */
    if (arg_off >= argc) {
        bland_print_help(&pak, default_tool);
        pak_close(&pak);
        return 0;
    }

    {
        const char *cmd = argv[arg_off];
        if (strcmp(cmd, "-h") == 0 || strcmp(cmd, "--help") == 0 || strcmp(cmd, "help") == 0) {
            bland_print_help(&pak, default_tool);
            pak_close(&pak);
            return 0;
        }
        if (strcmp(cmd, "-V") == 0 || strcmp(cmd, "--version") == 0 || strcmp(cmd, "version") == 0) {
            printf("blandtools %s\n", BLANDTOOLS_VERSION);
            pak_close(&pak);
            return 0;
        }
        if (strcmp(cmd, "list") == 0) {
            bland_print_tools_table(&pak);
            pak_close(&pak);
            return 0;
        }
        if (strcmp(cmd, "cache") == 0) {
            rc = cmd_cache(&pak, (arg_off + 1 < argc) ? argv[arg_off + 1] : "status");
            pak_close(&pak);
            return rc;
        }
        if (strcmp(cmd, "links") == 0 || strcmp(cmd, "install-links") == 0) {
            rc = cmd_links(&pak, (arg_off + 1 < argc) ? argv[arg_off + 1] : NULL);
            pak_close(&pak);
            return rc;
        }

        fprintf(stderr,
                "blandtools: '%s' is not an embedded tool and no default tool is set.\n"
                "Run 'blandtools use <tool>' to set a default, or 'blandtools --bland-help' for usage.\n",
                cmd);
    }

    pak_close(&pak);
    return 1;
}
