/* WnnSync modifications Copyright (C) 2026 realskk
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
/* Read-only live ud enumeration. Never SAVE/RECEIVE/add/delete/HINDO_SET.
 * Build with wnn-client.c and libwnn. Run in a supervised child process.
 * Counts are not serial bounds: deleted entries leave holes.
 */
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <unistd.h>
#include "../wnn-client.h"
extern int js_word_info(struct wnn_env *, int, int, struct wnn_ret_buf *);

#define MAX_WORDS 10000
#define MAX_SERIALS 100000
struct row {
    int serial, pos, frequency, ima;
    char reading[1024], surface[1024], part[1024];
};
static void fail(const char *why) { fprintf(stderr,"ud-audit: %s\n",why); exit(2); }
static void deadline(int sig) { (void)sig; _exit(124); }
static void string(const char *s) {
    putchar('"');
    for(const unsigned char *p=(const unsigned char *)s;*p;p++) {
        if(*p=='"'||*p=='\\') {putchar('\\');putchar(*p);}
        else if(*p<32) printf("\\u%04x",*p);
        else putchar(*p);
    }
    putchar('"');
}
static int binding(struct wnn_client *c, int count) {
    struct wnn_ret_buf result={0,NULL};int n=js_dic_list(c->env,&result),found=0;
    if(n<0)fail("dictionary list failed");
    for(int i=0;i<n;i++) {
        WNN_DIC_INFO *d=&((WNN_DIC_INFO *)result.buf)[i],*a=&c->dictionary;
        if(d->dic_no==a->dic_no) {
            if(d->body!=a->body||d->hindo!=a->hindo||d->gosuu!=count||
               d->type!=a->type||d->rev!=a->rev||d->localf!=a->localf||
               d->rw!=a->rw||d->hindo_rw!=a->hindo_rw||d->hlocalf!=a->hlocalf||
               d->enablef!=a->enablef||strcmp(d->fname,a->fname)||strcmp(d->hfname,a->hfname))
                fail("dictionary binding changed");
            found++;
        }
    }
    free(result.buf);return found==1;
}
static int same_wide(w_char *a,w_char *b) {
    while(*a&&*a==*b){a++;b++;}return *a==*b;
}
static int reading_matches(struct wnn_client *c,struct wnn_jdata *word,w_char *reading) {
    struct wnn_ret_buf result={0,NULL};
    int n=js_word_search(c->env,c->dictionary.dic_no,reading,&result),matches=0;
    if(n<0)fail("reading verification failed");
    for(int i=0;i<n;i++) {
        struct wnn_jdata *w=&((struct wnn_jdata *)result.buf)[i];
        if(w->serial==word->serial&&w->hinshi==word->hinshi&&same_wide(w->kanji,word->kanji))matches++;
    }
    free(result.buf);return matches==1;
}
static void reading(struct wnn_client *c,struct wnn_jdata *word,char *out,size_t size) {
    /* Some Japanese builds return the reversed internal yomi via WORD_INFO.
     * Never guess: search both forms and require this exact entry to match. */
    w_char reversed[WNN_MAX_TEXT+1];size_t n=0;
    while(word->yomi[n]&&n<WNN_MAX_TEXT)n++;
    if(n==0||word->yomi[n])fail("bounded nonempty reading required");
    for(size_t i=0;i<n;i++)reversed[i]=word->yomi[n-i-1];
    reversed[n]=0;
    int direct=reading_matches(c,word,word->yomi);
    int backward=same_wide(reversed,word->yomi)?direct:reading_matches(c,word,reversed);
    if((!direct&&!backward)||(direct&&backward&&!same_wide(reversed,word->yomi)))fail("ambiguous or changed reading");
    if(wnn_wide_to_utf8(direct?word->yomi:reversed,out,size)<0)fail("reading encoding failed");
}
static void scan(struct wnn_client *c,struct row *rows,int count) {
    struct wnn_ret_buf result={0,NULL},pos={0,NULL};int seen=0;
    for(int serial=0;seen<count&&serial<MAX_SERIALS;serial++) {
        if(js_word_info(c->env,c->dictionary.dic_no,serial,&result)<0) {
            /* inspect_ud/inspect_rd may leave ANY previous server error on
             * a tombstone. A failed read is not proof of a tombstone. Only
             * collecting the entire advertised active count, bounded scans,
             * binding checks and two matching vocabulary passes permit output.
             * A real unreadable active word therefore makes the scan incomplete.
             */
            if(c->server->js_dead)fail("server connection closed");
            continue;
        }
        struct wnn_jdata *w=(struct wnn_jdata *)result.buf;
        if(!w||w->serial!=serial||w->dic_no!=c->dictionary.dic_no)fail("invalid word identity");
        struct row *r=&rows[seen++];r->serial=serial;r->pos=w->hinshi;
        r->frequency=w->hindo;r->ima=w->ima;
        reading(c,w,r->reading,sizeof(r->reading));
        if(wnn_wide_to_utf8(w->kanji,r->surface,sizeof(r->surface))<0)
            fail("word encoding failed");
        if(js_hinsi_name(c->server,w->hinshi,&pos)<0||
           wnn_wide_to_utf8((w_char *)pos.buf,r->part,sizeof(r->part))<0)
            fail("part of speech lookup failed");
    }
    free(result.buf);free(pos.buf);
    if(seen!=count)fail("serial inspection bound exceeded");
}
int main(int argc,char **argv) {
    if(argc!=4)fail("arguments: server environment absolute-ud-path");
    struct wnn_client c={0};
    if(wnn_client_open(&c,argv[1],argv[2],argv[3],0)<0) {
        wnn_client_close(&c);return 2;
    }
    signal(SIGALRM,deadline);alarm(15);
    WNN_DIC_INFO *d=&c.dictionary;int count=d->gosuu;
    if((d->type!=WNN_UD_DICT&&d->type!=WNN_REV_DICT)||d->rw!=WNN_DIC_RW||
       d->rev!=0||d->enablef!=1||count<0||count>MAX_WORDS)fail("active forward user dictionary required within word bound");
    struct row *a=calloc((size_t)count+1,sizeof(*a)),*b=calloc((size_t)count+1,sizeof(*b));
    if(!a||!b)fail("allocation failed");
    scan(&c,a,count);if(!binding(&c,count))fail("binding disappeared");
    scan(&c,b,count);if(!binding(&c,count))fail("binding disappeared");
    /* Normal learning may change frequency/ima; compare vocabulary only. */
    for(int i=0;i<count;i++)
        if(a[i].serial!=b[i].serial||a[i].pos!=b[i].pos||strcmp(a[i].reading,b[i].reading)||
           strcmp(a[i].surface,b[i].surface)||strcmp(a[i].part,b[i].part))fail("vocabulary changed during observation");
    int env_id=c.env->env_id,dic_id=d->dic_no,body=d->body,hindo=d->hindo;
    if(wnn_client_close(&c)<0)fail("disconnect failed");
    printf("{\"version\":1,\"complete\":true,\"environment_id\":%d,\"dictionary_id\":%d,\"body_id\":%d,\"frequency_id\":%d,\"dictionary_path\":",env_id,dic_id,body,hindo);
    string(argv[3]);printf(",\"stability\":\"two-pass-vocabulary-observation\",\"rows\":[");
    for(int i=0;i<count;i++) {
        struct row *r=&b[i];if(i)putchar(',');
        printf("{\"serial\":%d,\"frequency\":%d,\"ima\":%d,\"word\":{\"dictionary\":\"ud\",\"reading\":",r->serial,r->frequency,r->ima);
        string(r->reading);printf(",\"surface\":");string(r->surface);
        printf(",\"part_of_speech\":");string(r->part);printf("}}");
    }
    puts("]}");free(a);free(b);return 0;
}
