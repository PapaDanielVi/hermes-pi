/* tinyasr_cli.c — Minimal native CLI over dkaraush/tinyasr (libtinyasr.a).
 *
 * Subcommands:
 *   tinyasr-cli --version
 *   tinyasr-cli detect <tinylid.bin> <silero_vad.onnx> [candidates] [threads]
 *   tinyasr-cli transcribe <model.tzf> <silero_vad.onnx> <lang> [tinypar.tpar] [threads]
 *
 * Both detect and transcribe read raw 16 kHz mono float32 little-endian PCM
 * from stdin (produced by ffmpeg).
 */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "tinyasr.h"
#include "tinylid.h"

#define SAMPLE_RATE 16000u
#define CHUNK_SAMPLES 16000u
#define MAX_DETECT_SAMPLES (SAMPLE_RATE * 60u) /* 60s cap for language ID */

static uint8_t *read_entire_file(const char *path, size_t *out_len) {
    FILE *fp = fopen(path, "rb");
    if (!fp) {
        fprintf(stderr, "tinyasr-cli: cannot open file: %s\n", path);
        return NULL;
    }
    if (fseek(fp, 0, SEEK_END) != 0) {
        fclose(fp);
        return NULL;
    }
    long sz = ftell(fp);
    if (sz < 0) {
        fclose(fp);
        return NULL;
    }
    if (fseek(fp, 0, SEEK_SET) != 0) {
        fclose(fp);
        return NULL;
    }
    uint8_t *buf = (uint8_t *)malloc((size_t)sz + 1);
    if (!buf) {
        fclose(fp);
        return NULL;
    }
    size_t nread = fread(buf, 1, (size_t)sz, fp);
    fclose(fp);
    if (nread != (size_t)sz) {
        free(buf);
        return NULL;
    }
    *out_len = (size_t)sz;
    return buf;
}

static uint32_t parse_threads(const char *arg) {
    if (!arg || !arg[0]) {
        return 2u;
    }
    long v = strtol(arg, NULL, 10);
    if (v < 1) {
        return 1u;
    }
    if (v > 16) {
        return 16u;
    }
    return (uint32_t)v;
}

static int cmd_detect(int argc, char **argv) {
    if (argc < 4) {
        fprintf(stderr, "Usage: %s detect <tinylid.bin> <silero_vad.onnx> [candidates] [threads]\n", argv[0]);
        return 2;
    }
    const char *lid_path = argv[2];
    const char *vad_path = argv[3];
    const char *candidates = (argc >= 5 && argv[4][0] != '\0') ? argv[4] : NULL;
    uint32_t threads = (argc >= 6) ? parse_threads(argv[5]) : 2u;

    size_t lid_len = 0, vad_len = 0;
    uint8_t *lid_buf = read_entire_file(lid_path, &lid_len);
    if (!lid_buf) {
        return 1;
    }
    uint8_t *vad_buf = read_entire_file(vad_path, &vad_len);
    if (!vad_buf) {
        free(lid_buf);
        return 1;
    }

    TinylidModel *lid = tinylid_load(lid_buf, lid_len);
    free(lid_buf);
    if (!lid) {
        free(vad_buf);
        fprintf(stderr, "tinyasr-cli: failed to load tinylid model: %s\n", lid_path);
        return 1;
    }
    if (tinylid_set_vad(lid, vad_buf, vad_len) != 0) {
        free(vad_buf);
        tinylid_free(lid);
        fprintf(stderr, "tinyasr-cli: failed to load silero VAD for tinylid: %s\n", vad_path);
        return 1;
    }
    free(vad_buf);
    tinylid_set_threads(lid, threads);

    float *pcm = (float *)malloc(MAX_DETECT_SAMPLES * sizeof(float));
    if (!pcm) {
        tinylid_free(lid);
        return 1;
    }
    size_t total = 0;
    while (total < MAX_DETECT_SAMPLES) {
        size_t got = fread(pcm + total, sizeof(float), MAX_DETECT_SAMPLES - total, stdin);
        if (got == 0) {
            break;
        }
        total += got;
    }

    char lang[32] = {0};
    float prob = 0.0f;
    int32_t rc = tinylid_detect(lid, pcm, total, candidates, lang, sizeof(lang), &prob);
    free(pcm);
    tinylid_free(lid);

    if (rc == 1 && lang[0] != '\0') {
        printf("%s\n", lang);
        return 0;
    }
    /* Return 0 with empty stdout when clip is silent so caller can fall back cleanly. */
    return (rc == 0) ? 0 : 1;
}

static int cmd_transcribe(int argc, char **argv) {
    if (argc < 5) {
        fprintf(stderr, "Usage: %s transcribe <model.tzf> <silero_vad.onnx> <lang> [tinypar.tpar] [threads]\n", argv[0]);
        return 2;
    }
    const char *model_path = argv[2];
    const char *vad_path = argv[3];
    const char *lang = argv[4];
    const char *para_path = (argc >= 6 && argv[5][0] != '\0' && strcmp(argv[5], "-") != 0) ? argv[5] : NULL;
    uint32_t threads = (argc >= 7) ? parse_threads(argv[6]) : 2u;

    char err[512] = {0};
    tinyasr_models *models = tinyasr_load_file(model_path, vad_path, err, sizeof(err));
    if (!models) {
        fprintf(stderr, "tinyasr-cli: tinyasr_load_file failed: %s\n", err[0] ? err : "unknown error");
        return 1;
    }
    if (para_path) {
        if (!tinyasr_set_para_file(models, para_path, err, sizeof(err))) {
            fprintf(stderr, "tinyasr-cli: warning: failed to load paragraph model (%s): %s\n", para_path, err);
        }
    }
    tinyasr_set_threads(models, threads);

    tinyasr_file *file = tinyasr_file_new(models, lang, 0u, err, sizeof(err));
    if (!file) {
        fprintf(stderr, "tinyasr-cli: tinyasr_file_new failed for lang '%s': %s\n", lang, err[0] ? err : "unknown error");
        tinyasr_free(models);
        return 1;
    }

    float chunk[CHUNK_SAMPLES];
    for (;;) {
        size_t got = fread(chunk, sizeof(float), CHUNK_SAMPLES, stdin);
        if (got == 0) {
            break;
        }
        tinyasr_file_push(file, chunk, got);
        const char *piece = NULL;
        while ((piece = tinyasr_file_next(file)) != NULL) {
            if (piece[0] != '\0') {
                printf("%s\n", piece);
            }
        }
    }

    tinyasr_file_finish(file);
    const char *piece = NULL;
    while ((piece = tinyasr_file_next(file)) != NULL) {
        if (piece[0] != '\0') {
            printf("%s\n", piece);
        }
    }

    tinyasr_file_free(file);
    tinyasr_free(models);
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "Usage: %s <--version|detect|transcribe> ...\n", argv[0]);
        return 2;
    }
    if (strcmp(argv[1], "--version") == 0 || strcmp(argv[1], "-v") == 0) {
        printf("tinyasr-cli (libtinyasr v%u)\n", tinyasr_version());
        return 0;
    }
    if (strcmp(argv[1], "detect") == 0) {
        return cmd_detect(argc, argv);
    }
    if (strcmp(argv[1], "transcribe") == 0) {
        return cmd_transcribe(argc, argv);
    }
    fprintf(stderr, "tinyasr-cli: unknown command: %s\n", argv[1]);
    return 2;
}
