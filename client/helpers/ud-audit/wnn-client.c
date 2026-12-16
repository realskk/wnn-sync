/* WnnSync modifications Copyright (C) 2026 realskk
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
/* 検索と登録で共有する接続・文字コード変換。 */
#include <iconv.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "wnn-client.h"

static volatile sig_atomic_t write_attempted;

/* 応答喪失後の変更を無条件で再送しないよう、成否不明を伝える。 */
static void timeout_handler(int signo)
{
    static const char read_message[] = "error: jserver communication timed out\n";
    static const char write_message[] =
        "error: timeout; a change may have succeeded; inspect the target before retrying\n";
    (void)signo;
    ssize_t written;
    if (write_attempted)
        written = write(STDERR_FILENO, write_message, sizeof(write_message) - 1);
    else
        written = write(STDERR_FILENO, read_message, sizeof(read_message) - 1);
    /* Best-effort diagnostic in a signal handler; always terminate below. */
    (void)written;
    _exit(2);
}

/* 変換不能な文字は置換せず、エラーにする。 */
static int convert_text(const char *from, const char *to, const char *input,
                        char *output, size_t capacity)
{
    iconv_t cd = iconv_open(to, from);
    char *in = (char *)input, *out = output;
    size_t left = strlen(input), available = capacity - 1;
    int result = 0;
    if (cd == (iconv_t)-1)
        return -1;
    if (iconv(cd, &in, &left, &out, &available) == (size_t)-1)
        result = -1;
    if (result == 0 && iconv(cd, NULL, NULL, &out, &available) == (size_t)-1)
        result = -1;
    *out = '\0';
    iconv_close(cd);
    return result;
}

/* EUC-JP を Wnn の16ビット内部コードへ変換する。 */
static int euc_to_wide(const unsigned char *input, w_char *output)
{
    size_t i = 0, n = 0, length = strlen((const char *)input);
    while (i < length) {
        unsigned int c = input[i++];
        if (n >= WNN_MAX_TEXT)
            return -1;
        if (c < 0x80) {
            output[n++] = (w_char)c;
        } else if (c == 0x8e) {
            if (i >= length || input[i] < 0xa1 || input[i] > 0xdf)
                return -1;
            output[n++] = input[i++];
        } else {
            unsigned int high = c;
            if (c == 0x8f) {
                if (i >= length)
                    return -1;
                high = input[i++];
            }
            if (high < 0xa1 || high > 0xfe || i >= length ||
                input[i] < 0xa1 || input[i] > 0xfe)
                return -1;
            output[n++] = (w_char)((high << 8) |
                                  (c == 0x8f ? input[i++] & 0x7f : input[i++]));
        }
    }
    output[n] = 0;
    return 0;
}

/* Wnn 内部文字列を表示用の UTF-8 に戻す。 */
int wnn_wide_to_utf8(w_char *input, char *output, size_t capacity)
{
    char euc[WNN_TEXT_SIZE];
    size_t i = 0, n = 0;
    while (input[i] != 0) {
        unsigned int c = input[i++], mask = c & 0x8080;
        if (n + 3 >= sizeof(euc))
            return -1;
        if (mask == 0) {
            if (c > 0x7f)
                return -1;
            euc[n++] = (char)c;
        } else if (mask == 0x0080) {
            euc[n++] = (char)0x8e;
            euc[n++] = (char)c;
        } else {
            if (mask == 0x8000)
                euc[n++] = (char)0x8f;
            euc[n++] = (char)((c >> 8) | 0x80);
            euc[n++] = (char)((c & 0xff) | 0x80);
        }
    }
    euc[n] = 0;
    return convert_text("EUC-JP", "UTF-8", euc, output, capacity);
}

/* 入力を検証し、往復変換でも同じ文字になることを確かめる。 */
int wnn_text_to_wide(const char *input, w_char *output, const char *label)
{
    char euc[WNN_TEXT_SIZE], roundtrip[WNN_TEXT_SIZE];
    const unsigned char *p = (const unsigned char *)input;
    if (!*input) {
        fprintf(stderr, "error: %s is empty\n", label);
        return -1;
    }
    for (; *p; p++) {
        if (*p < 0x20 || *p == 0x7f) {
            fprintf(stderr, "error: %s contains a control character\n", label);
            return -1;
        }
    }
    if (convert_text("UTF-8", "EUC-JP", input, euc, sizeof(euc)) < 0 ||
        euc_to_wide((unsigned char *)euc, output) < 0 ||
        wnn_wide_to_utf8(output, roundtrip, sizeof(roundtrip)) < 0 ||
        strcmp(roundtrip, input) != 0) {
        fprintf(stderr,
                "error: %s is not losslessly representable in Wnn encoding (max 255 characters)\n",
                label);
        return -1;
    }
    return 0;
}

/* Wnn のエラー番号を処理名とともに報告する。 */
void wnn_report_error(const char *operation)
{
    fprintf(stderr, "error: %s failed (wnn_errorno=%d)\n",
            operation, wnn_errorno);
}

/* 既存の環境とサーバー側辞書へ接続し、自動作成はしない。 */
int wnn_client_open(struct wnn_client *client, char *server_name,
                    char *env_name, char *dict_path, int writable)
{
    struct wnn_ret_buf environments = {0, NULL}, dictionaries = {0, NULL};
    int count, i, env_id = -1, matches = 0, result = -1;
    memset(client, 0, sizeof(*client));
    if (!*server_name || strlen(server_name) >= 64 ||
        !*env_name || strlen(env_name) >= WNN_ENVNAME_LEN ||
        dict_path[0] != '/' || strlen(dict_path) >= WNN_F_NAMELEN) {
        fprintf(stderr, "error: invalid server, environment, or dictionary path\n");
        return -1;
    }
    write_attempted = 0;
    signal(SIGALRM, timeout_handler);
    alarm(10);
    client->server = js_open_lang(server_name, "ja_JP", 3);
    if (!client->server) {
        wnn_report_error("connect");
        goto cleanup;
    }
    count = js_env_list(client->server, &environments);
    if (count < 0) {
        wnn_report_error("list environments");
        goto cleanup;
    }
    for (i = 0; i < count; i++) {
        WNN_ENV_INFO *info = &((WNN_ENV_INFO *)environments.buf)[i];
        if (strcmp(info->env_name, env_name) == 0 && info->ref_count > 0)
            env_id = info->env_id;
    }
    if (env_id < 0) {
        fprintf(stderr, "error: active environment not found: %s (nothing created)\n",
                env_name);
        goto cleanup;
    }
    client->env = js_connect_lang(client->server, env_name, "ja_JP");
    if (!client->env) {
        wnn_report_error("attach environment");
        goto cleanup;
    }
    if (client->env->env_id != env_id) {
        fprintf(stderr, "error: environment changed during connection\n");
        goto cleanup;
    }
    count = js_dic_list(client->env, &dictionaries);
    if (count < 0) {
        wnn_report_error("list dictionaries");
        goto cleanup;
    }
    for (i = 0; i < count; i++) {
        WNN_DIC_INFO *info = &((WNN_DIC_INFO *)dictionaries.buf)[i];
        if (strcmp(info->fname, dict_path) == 0 && info->localf == 1) {
            client->dictionary = *info;
            matches++;
        }
    }
    if (matches != 1) {
        fprintf(stderr, "error: expected one server dictionary, found %d: %s\n",
                matches, dict_path);
        goto cleanup;
    }
    if (writable && (client->dictionary.rw != WNN_DIC_RW ||
        (client->dictionary.type != WNN_UD_DICT &&
         client->dictionary.type != WNN_REV_DICT))) {
        fprintf(stderr, "error: dictionary is not updatable\n");
        goto cleanup;
    }
    fprintf(stderr, "server=%s environment=%s dictionary=%s dictionary_id=%d\n",
            server_name, env_name, dict_path, client->dictionary.dic_no);
    result = 0;
cleanup:
    free(environments.buf);
    free(dictionaries.buf);
    return result;
}

/* 保存はせず、このコマンドが開いた接続だけを閉じる。 */
int wnn_client_close(struct wnn_client *client)
{
    int result = 0;
    if (client->env) {
        if (!client->server->js_dead && js_disconnect(client->env) < 0) {
            wnn_report_error("disconnect");
            result = -1;
        }
        free(client->env);
        client->env = NULL;
    }
    if (client->server) {
        if (js_close(client->server) < 0) {
            wnn_report_error("close");
            result = -1;
        }
        client->server = NULL;
    }
    alarm(0);
    return result;
}

/* 変更要求以降のタイムアウトは、成否不明として扱う。 */
void wnn_write_started(void)
{
    write_attempted = 1;
}

/* Wnn 内部文字列を、完全一致で比較する。 */
int wnn_same_text(w_char *left, w_char *right)
{
    while (*left && *left == *right) {
        left++;
        right++;
    }
    return *left == *right;
}

/* 同じ読みで検索した結果に、表記・品詞も同じ語があるか調べる。 */
struct wnn_jdata *wnn_find_word(struct wnn_ret_buf *words, int count,
                                  w_char *surface, int part_of_speech)
{
    int i;
    for (i = 0; i < count; i++) {
        struct wnn_jdata *word = &((struct wnn_jdata *)words->buf)[i];
        if (word->hinshi == part_of_speech && wnn_same_text(word->kanji, surface))
            return word;
    }
    return NULL;
}
