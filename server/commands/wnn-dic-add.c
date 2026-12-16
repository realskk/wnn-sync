/* WnnSync modifications Copyright (C) 2026 realskk
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
/* jserver に1語の登録を依頼する。保存は別コマンドで行う。 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "wnn-client.h"

/* 登録コマンドと、変更しない確認モードの使い方を表示する。 */
static void usage(FILE *stream)
{
    fprintf(stream,
        "usage: wnn-dic-add [-n] [-s server] [-e environment] [-d dictionary]\n"
        "                   reading word part_of_speech\n"
        "-n: check only; do not send a registration request\n"
        "defaults: -s " WNN_DEFAULT_SERVER " -e " WNN_DEFAULT_ENV "\n"
        "          -d " WNN_DEFAULT_DICT "\n"
        "input/output: UTF-8; initial frequency=0; no explicit save\n"
        "exit: 0=registered/ready (-n), 1=already exists (unchanged), 2=error\n");
}

/* 検証・重複確認を済ませてから1語だけ登録する。 */
int main(int argc, char **argv)
{
    char *server = WNN_DEFAULT_SERVER, *env = WNN_DEFAULT_ENV;
    char *dictionary = WNN_DEFAULT_DICT;
    w_char reading[WNN_MAX_TEXT + 1], surface[WNN_MAX_TEXT + 1];
    w_char part_of_speech[WNN_MAX_TEXT + 1], comment[] = {0};
    struct wnn_client client = {0};
    struct wnn_ret_buf words = {0, NULL};
    struct wnn_jdata *word;
    int option, check_only = 0, count, hinshi, result, status = 2;
    size_t length = 0, i;
    while ((option = getopt(argc, argv, "ns:e:d:h")) != -1) {
        switch (option) {
        case 'n': check_only = 1; break;
        case 's': server = optarg; break;
        case 'e': env = optarg; break;
        case 'd': dictionary = optarg; break;
        case 'h': usage(stdout); return 0;
        default: usage(stderr); return 2;
        }
    }
    if (argc - optind != 3) {
        usage(stderr);
        return 2;
    }
    if (wnn_text_to_wide(argv[optind], reading, "reading") < 0 ||
        wnn_text_to_wide(argv[optind + 1], surface, "word") < 0 ||
        wnn_text_to_wide(argv[optind + 2], part_of_speech, "part of speech") < 0)
        return 2;
    /* jserver は読みと表記とコメントの合計を256文字未満に制限する。 */
    for (i = 0; reading[i]; i++)
        length++;
    for (i = 0; surface[i]; i++)
        length++;
    if (length > WNN_MAX_TEXT) {
        fprintf(stderr, "error: reading and word together exceed 255 characters\n");
        return 2;
    }
    if (wnn_client_open(&client, server, env, dictionary, 1) < 0)
        goto cleanup;
    hinshi = js_hinsi_number(client.server, part_of_speech);
    if (hinshi < 0) {
        wnn_report_error("resolve part of speech");
        goto cleanup;
    }
    count = js_word_search(client.env, client.dictionary.dic_no, reading, &words);
    if (count < 0) {
        wnn_report_error("search before registration");
        goto cleanup;
    }
    word = wnn_find_word(&words, count, surface, hinshi);
    if (word) {
        printf("already exists: entry_id=%d frequency=%d (unchanged)\n",
               word->serial, word->hindo);
        status = 1;
        goto cleanup;
    }
    if (check_only) {
        printf("ready: %s / %s / %s; initial_frequency=0; no changes requested\n",
               argv[optind], argv[optind + 1], argv[optind + 2]);
        status = 0;
        goto cleanup;
    }
    wnn_write_started();
    result = js_word_add(client.env, client.dictionary.dic_no, reading,
                         surface, comment, hinshi, 0);
    if (result < 0) {
        wnn_report_error("register");
        fprintf(stderr, "check the dictionary before retrying; no automatic retry\n");
        goto cleanup;
    }
    /* 成功応答は単語番号ではなく0。番号は再検索から取得する。 */
    if (result != 0) {
        fprintf(stderr, "error: unexpected registration response: %d; search before retrying\n",
                result);
        goto cleanup;
    }
    fprintf(stderr, "registration accepted; no explicit save requested\n");
    count = js_word_search(client.env, client.dictionary.dic_no, reading, &words);
    if (count < 0) {
        wnn_report_error("verify registration");
        fprintf(stderr, "registration was accepted, but verification failed\n");
        goto cleanup;
    }
    word = wnn_find_word(&words, count, surface, hinshi);
    if (!word) {
        fprintf(stderr, "error: registration was accepted, but result did not match\n");
        goto cleanup;
    }
    printf("registered: %s / %s / %s; entry_id=%d frequency=%d; no explicit save requested\n",
           argv[optind], argv[optind + 1], argv[optind + 2], word->serial, word->hindo);
    status = 0;
cleanup:
    free(words.buf);
    if (wnn_client_close(&client) < 0)
        status = 2;
    return status;
}
