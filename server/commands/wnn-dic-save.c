/* WnnSync modifications Copyright (C) 2026 realskk
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
/* 指定辞書と付随する頻度ファイルを jserver に保存してもらう。 */
#include <stdio.h>
#include <unistd.h>
#include "wnn-client.h"

/* 保存対象と確認モードの使い方を表示する。 */
static void usage(FILE *stream)
{
    fprintf(stream,
        "usage: wnn-dic-save [-n] [-s server] [-e environment] [-d dictionary]\n"
        "-n: show the target only; do not send save requests\n"
        "defaults: -s " WNN_DEFAULT_SERVER " -e " WNN_DEFAULT_ENV "\n"
        "          -d " WNN_DEFAULT_DICT "\n"
        "exit: 0=saved/ready (-n), 2=error\n");
}

/* 成功応答は、保存を依頼したファイルIDと照合する。 */
static int save_file(struct wnn_client *client, int file_id, char *path)
{
    int result;
    wnn_write_started();
    result = js_file_write(client->env, file_id, path);
    if (result < 0) {
        wnn_report_error("save file");
        fprintf(stderr, "save result may need checking; no automatic retry\n");
        return -1;
    }
    if (result != file_id) {
        fprintf(stderr, "error: unexpected save response: %d (expected %d)\n",
                result, file_id);
        return -1;
    }
    fprintf(stderr, "save accepted: file_id=%d path=%s\n", file_id, path);
    return 0;
}

/* 全対象を事前確認し、指定した辞書だけの保存を依頼する。 */
int main(int argc, char **argv)
{
    char *server = WNN_DEFAULT_SERVER, *env = WNN_DEFAULT_ENV;
    char *dictionary = WNN_DEFAULT_DICT;
    struct wnn_client client = {0};
    WNN_DIC_INFO *info = &client.dictionary;
    int option, check_only = 0, status = 2;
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
    if (argc != optind) {
        usage(stderr);
        return 2;
    }
    if (wnn_client_open(&client, server, env, dictionary, 1) < 0)
        goto cleanup;
    if (info->body < 0 ||
        (info->hindo >= 0 && (info->hlocalf != 1 ||
         info->hindo_rw != WNN_DIC_RW || !info->hfname[0]))) {
        fprintf(stderr, "error: all save targets must be writable server files\n");
        goto cleanup;
    }
    if (check_only) {
        printf("ready: dictionary_file_id=%d frequency_file_id=%d; no save requested\n",
               info->body, info->hindo);
        status = 0;
        goto cleanup;
    }
    if (save_file(&client, info->body, info->fname) < 0)
        goto cleanup;
    if (info->hindo >= 0 && save_file(&client, info->hindo, info->hfname) < 0) {
        fprintf(stderr, "dictionary saved, but external frequency save failed\n");
        goto cleanup;
    }
    printf("saved: %s; dictionary_file_id=%d frequency_file_id=%d\n",
           info->fname, info->body, info->hindo);
    status = 0;
cleanup:
    if (wnn_client_close(&client) < 0)
        status = 2;
    return status;
}
