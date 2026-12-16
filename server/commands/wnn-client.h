/* WnnSync modifications Copyright (C) 2026 realskk
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef WNN_CLIENT_H
#define WNN_CLIENT_H

#include <stddef.h>

/* 古い libwnn ヘッダーに、使用する関数の引数型を補う。 */
#ifdef __clang__
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-non-prototype"
#endif
#include <wnn/jslib.h>
extern WNN_JSERVER_ID *js_open_lang(char *, char *, int);
extern int js_close(WNN_JSERVER_ID *);
extern int js_env_list(WNN_JSERVER_ID *, struct wnn_ret_buf *);
extern struct wnn_env *js_connect_lang(WNN_JSERVER_ID *, char *, char *);
extern int js_disconnect(struct wnn_env *);
extern int js_dic_list(struct wnn_env *, struct wnn_ret_buf *);
extern int js_word_search(struct wnn_env *, int, w_char *, struct wnn_ret_buf *);
extern int js_hinsi_name(WNN_JSERVER_ID *, int, struct wnn_ret_buf *);
extern int js_hinsi_number(WNN_JSERVER_ID *, w_char *);
extern int js_word_delete(struct wnn_env *, int, int);
extern int js_file_write(struct wnn_env *, int, char *);
extern int js_word_add(struct wnn_env *, int, w_char *, w_char *, w_char *, int, int);
#ifdef __clang__
#pragma clang diagnostic pop
#endif

#define WNN_TEXT_SIZE 8192
#define WNN_MAX_TEXT 255
#define WNN_DEFAULT_SERVER "localhost"
#define WNN_DEFAULT_ENV "skk"
#define WNN_DEFAULT_DICT "/usr/local/lib/wnn/ja_JP/dic/usr/skk/ud"

struct wnn_client {
    WNN_JSERVER_ID *server;
    struct wnn_env *env;
    WNN_DIC_INFO dictionary;
};

int wnn_text_to_wide(const char *, w_char *, const char *);
int wnn_wide_to_utf8(w_char *, char *, size_t);
void wnn_report_error(const char *);
int wnn_client_open(struct wnn_client *, char *, char *, char *, int);
int wnn_client_close(struct wnn_client *);
void wnn_write_started(void);
int wnn_same_text(w_char *, w_char *);
struct wnn_jdata *wnn_find_word(struct wnn_ret_buf *, int, w_char *, int);

#endif
