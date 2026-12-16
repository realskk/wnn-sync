/* WnnSync modifications Copyright (C) 2026 realskk
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
/* 読み・表記・品詞で指定した1語だけを jserver 経由で削除する。 */
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include "wnn-client.h"

/* 対象語と、変更しない確認モードの使い方を表示する。 */
static void usage(FILE *stream)
{
    fprintf(stream,
        "usage: wnn-dic-delete [-nU] [-s server] [-e environment] [-d dictionary]\n"
        "                      reading word part_of_speech\n"
        "-n: check only; do not send a deletion request\n"
        "-U: explicitly allow disabled (-1) entries among duplicates; still delete one\n"
        "defaults: -s " WNN_DEFAULT_SERVER " -e " WNN_DEFAULT_ENV "\n"
        "          -d " WNN_DEFAULT_DICT "\n"
        "exit: 0=deleted/ready (-n), 1=not found (unchanged), 2=error\n"
        "duplicates: delete the lowest frequency, then lowest entry_id\n"
        "deletion does not send an explicit save request\n");
}

/* 完全一致の中から低頻度の1件を選び、番号の消失と件数の減少を確認する。 */
int main(int argc, char **argv)
{
    char *server = WNN_DEFAULT_SERVER, *env = WNN_DEFAULT_ENV;
    char *dictionary = WNN_DEFAULT_DICT;
    w_char reading[WNN_MAX_TEXT + 1], surface[WNN_MAX_TEXT + 1];
    w_char part_of_speech[WNN_MAX_TEXT + 1];
    struct wnn_client client = {0};
    struct wnn_ret_buf words = {0, NULL};
    struct wnn_jdata *word, *target = NULL;
    int option, check_only = 0, count, hinshi, i, matches = 0;
    int serial, frequency, remaining = 0, special_frequency = 0;
    int result, status = 2, allow_disabled = 0, unknown_frequency = 0;
    while ((option = getopt(argc, argv, "nUs:e:d:h")) != -1) {
        switch (option) {
        case 'n': check_only = 1; break;
        case 'U': allow_disabled = 1; break;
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
    if (wnn_client_open(&client, server, env, dictionary, 1) < 0)
        goto cleanup;
    hinshi = js_hinsi_number(client.server, part_of_speech);
    if (hinshi < 0) {
        wnn_report_error("resolve part of speech");
        goto cleanup;
    }
    count = js_word_search(client.env, client.dictionary.dic_no, reading, &words);
    if (count < 0) {
        wnn_report_error("search before deletion");
        goto cleanup;
    }
    for (i = 0; i < count; i++) {
        word = &((struct wnn_jdata *)words.buf)[i];
        if (word->hinshi == hinshi && wnn_same_text(word->kanji, surface)) {
            if (!target || word->hindo < target->hindo ||
                (word->hindo == target->hindo && word->serial < target->serial))
                target = word;
            /* -1は低頻度ではなく使用禁止。外部頻度がある場合は内部値も調べる。 */
            if (word->hindo < 0 ||
                (client.dictionary.hindo != -1 && word->int_hindo < 0))
                special_frequency = 1;
            if (word->hindo < -1 ||
                (client.dictionary.hindo != -1 && word->int_hindo < -1))
                unknown_frequency = 1;
            matches++;
        }
    }
    if (matches == 0) {
        printf("not found (unchanged)\n");
        status = 1;
        goto cleanup;
    }
    if (matches > 1 && special_frequency && (!allow_disabled || unknown_frequency)) {
        fprintf(stderr,
                "error: duplicate entries include a special frequency (disabled or unknown); "
                "cannot rank them; nothing deleted\n");
        goto cleanup;
    }
    serial = target->serial;
    frequency = target->hindo;
    if (matches > 1 && special_frequency && allow_disabled)
        fprintf(stderr, "explicit -U: disabled entries may be selected; still deleting one\n");
    if (check_only) {
        printf("ready to delete: %s / %s / %s; entry_id=%d frequency=%d "
               "matching_entries=%d; no changes requested\n",
               argv[optind], argv[optind + 1], argv[optind + 2],
               serial, frequency, matches);
        status = 0;
        goto cleanup;
    }
    wnn_write_started();
    result = js_word_delete(client.env, client.dictionary.dic_no, serial);
    if (result < 0) {
        wnn_report_error("delete");
        fprintf(stderr, "check the dictionary before retrying; no automatic retry\n");
        goto cleanup;
    }
    if (result != 0) {
        fprintf(stderr, "error: unexpected deletion response: %d\n", result);
        goto cleanup;
    }
    fprintf(stderr, "deletion accepted: entry_id=%d; no explicit save requested\n", serial);
    count = js_word_search(client.env, client.dictionary.dic_no, reading, &words);
    if (count < 0) {
        wnn_report_error("verify deletion");
        fprintf(stderr, "deletion was accepted, but verification failed\n");
        goto cleanup;
    }
    for (i = 0; i < count; i++) {
        word = &((struct wnn_jdata *)words.buf)[i];
        if (word->dic_no == client.dictionary.dic_no && word->serial == serial) {
            fprintf(stderr, "error: deletion accepted, but selected entry is still present; "
                    "inspect the dictionary before retrying\n");
            goto cleanup;
        }
        if (word->hinshi == hinshi && wnn_same_text(word->kanji, surface))
            remaining++;
    }
    if (remaining != matches - 1) {
        fprintf(stderr,
                "error: deletion accepted, but matching count changed unexpectedly "
                "(before=%d after=%d); inspect the dictionary before retrying\n",
                matches, remaining);
        goto cleanup;
    }
    printf("deleted: %s / %s / %s; entry_id=%d frequency=%d remaining=%d; "
           "no explicit save requested\n",
           argv[optind], argv[optind + 1], argv[optind + 2],
           serial, frequency, remaining);
    status = 0;
cleanup:
    free(words.buf);
    if (wnn_client_close(&client) < 0)
        status = 2;
    return status;
}
