/* WnnSync modifications Copyright (C) 2026 realskk
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
/* jserver の既存辞書を読み取り専用で検索する。 */
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include "wnn-client.h"

/* 検索コマンドの使い方を表示する。 */
static void usage(FILE *stream)
{
    fprintf(stream,
        "usage: wnn-dic-search [-s server] [-e environment] [-d dictionary] [-f] reading\n"
        "defaults: -s " WNN_DEFAULT_SERVER " -e " WNN_DEFAULT_ENV "\n"
        "          -d " WNN_DEFAULT_DICT "\n"
        "reading/output: UTF-8; exact reading match in the selected dictionary\n"
        "-f: append frequency storage, now-bit, internal values and disabled state\n"
        "    frequency columns are reconstructed word-search values, not use counts\n"
        "exit: 0=found, 1=no matches, 2=error\n");
}

/* 接続・検索・表示を行い、辞書を変更する要求は送らない。 */
int main(int argc, char **argv)
{
    char *server = WNN_DEFAULT_SERVER, *env = WNN_DEFAULT_ENV;
    char *dictionary = WNN_DEFAULT_DICT;
    w_char reading[WNN_MAX_TEXT + 1];
    char reading_utf8[WNN_TEXT_SIZE];
    struct wnn_client client = {0};
    struct wnn_ret_buf words = {0, NULL}, pos = {0, NULL};
    int option, count, i, status = 2, show_frequency = 0;
    while ((option = getopt(argc, argv, "s:e:d:fh")) != -1) {
        switch (option) {
        case 's': server = optarg; break;
        case 'e': env = optarg; break;
        case 'd': dictionary = optarg; break;
        case 'f': show_frequency = 1; break;
        case 'h': usage(stdout); return 0;
        default: usage(stderr); return 2;
        }
    }
    if (argc - optind != 1) {
        usage(stderr);
        return 2;
    }
    if (wnn_text_to_wide(argv[optind], reading, "reading") < 0 ||
        wnn_wide_to_utf8(reading, reading_utf8, sizeof(reading_utf8)) < 0)
        return 2;
    if (wnn_client_open(&client, server, env, dictionary, 0) < 0)
        goto cleanup;
    count = js_word_search(client.env, client.dictionary.dic_no, reading, &words);
    if (count < 0) {
        wnn_report_error("search");
        goto cleanup;
    }
    if (count == 0) {
        fprintf(stderr, "no matches\n");
        status = 1;
        goto cleanup;
    }
    if (show_frequency)
        puts("reading\tword\tpart_of_speech\tfrequency\tentry_id\tstorage\tnow\tinternal_frequency\tinternal_now\tdisabled");
    else
        puts("reading\tword\tpart_of_speech\tfrequency\tentry_id");
    for (i = 0; i < count; i++) {
        struct wnn_jdata *word = &((struct wnn_jdata *)words.buf)[i];
        char surface[WNN_TEXT_SIZE], part_of_speech[WNN_TEXT_SIZE];
        if (js_hinsi_name(client.server, word->hinshi, &pos) < 0) {
            wnn_report_error("get part of speech");
            goto cleanup;
        }
        if (wnn_wide_to_utf8(word->kanji, surface, sizeof(surface)) < 0 ||
            wnn_wide_to_utf8((w_char *)pos.buf, part_of_speech,
                             sizeof(part_of_speech)) < 0) {
            fprintf(stderr, "error: result cannot be converted to UTF-8\n");
            goto cleanup;
        }
        printf("%s\t%s\t%s\t%d\t%d", reading_utf8, surface,
               part_of_speech, word->hindo, word->serial);
        if (show_frequency) {
            int external = client.dictionary.hindo >= 0;
            /* 外部なしのint_hindo=-1は欠損印。使用禁止と混同しない。 */
            int internal_frequency = external ? word->int_hindo : word->hindo;
            int internal_now = external ? word->int_ima : word->ima;
            int disabled = word->hindo == -1 || (external && word->int_hindo == -1);
            printf("\t%s\t%d\t%d\t%d\t%s", external ? "external" : "internal",
                   word->ima, internal_frequency, internal_now, disabled ? "yes" : "no");
        }
        putchar('\n');
    }
    status = 0;
cleanup:
    free(words.buf);
    free(pos.buf);
    if (wnn_client_close(&client) < 0)
        status = 2;
    return status;
}
