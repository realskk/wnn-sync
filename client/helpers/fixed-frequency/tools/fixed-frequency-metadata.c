/* WnnSync modifications Copyright (C) 2026 realskk
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
/* Read-only environment inventory. Never attach dictionaries or save.
 * Default: private high ports only. Local probe build: localhost skk/skkR only. */
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#ifdef WNN_METADATA_TRACE
#include <time.h>
#endif
#ifdef WNN_METADATA_NO_DELAY
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#endif
#ifdef __clang__
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-non-prototype"
#endif
#include <wnn/jslib.h>
/* Installed historical headers use declarations without argument types. */
extern WNN_JSERVER_ID *js_open_lang(char *, char *, int);
extern int js_env_exist(WNN_JSERVER_ID *, char *);
extern struct wnn_env *js_connect_lang(WNN_JSERVER_ID *, char *, char *);
extern int js_dic_list(struct wnn_env *, struct wnn_ret_buf *);
extern int js_disconnect(struct wnn_env *);
extern int js_close(WNN_JSERVER_ID *);
#ifdef __clang__
#pragma clang diagnostic pop
#endif
static void ck(int yes,const char *why){if(!yes){fprintf(stderr,"metadata: %s\n",why);exit(2);}}
static void string(const char *value,size_t bound){
 size_t n=strnlen(value,bound);ck(n<bound,"unterminated field");putchar('"');
 for(size_t i=0;i<n;i++){unsigned char c=(unsigned char)value[i];ck(c>=32&&c<127,"ASCII private path/name required");if(c=='"'||c=='\\')putchar('\\');putchar(c);}putchar('"');
}
#ifdef WNN_METADATA_TRACE
static void mark(const char *phase){
 static double last_wall,last_cpu;
 struct timespec wall,cpu;
 if(clock_gettime(CLOCK_MONOTONIC,&wall)||clock_gettime(CLOCK_PROCESS_CPUTIME_ID,&cpu))exit(2);
 double w=(double)wall.tv_sec+wall.tv_nsec/1e9,c=(double)cpu.tv_sec+cpu.tv_nsec/1e9;
 if(last_wall)fprintf(stderr,"%s %.9f %.9f\n",phase,w-last_wall,c-last_cpu);
 last_wall=w;last_cpu=c;
}
#else
#define mark(phase) ((void)0)
#endif
int main(int argc,char **argv){
 ck(argc==4,"endpoint normal reverse required");ck(!strncmp(argv[1],"127.0.0.1:",10),"loopback required");
 char *end;long offset=strtol(argv[1]+10,&end,10);
#ifdef WNN_METADATA_LOCAL_READ_ONLY
 ck(!*end&&offset==0,"local default port required");
 ck(!strcmp(argv[2],"skk")&&!strcmp(argv[3],"skkR"),"known local environments required");
#else
 ck(!*end&&offset>=26879&&offset<=43262,"private high port required");
#endif
 ck(strcmp(argv[2],argv[3])!=0,"distinct environments required");
 for(int i=2;i<4;i++)ck(strlen(argv[i])>0&&strlen(argv[i])<32,"environment length");
 mark("arguments");alarm(10);WNN_JSERVER_ID *server=js_open_lang(argv[1],"ja_JP",5);ck(server!=NULL,"connect failed");mark("open");
#ifdef WNN_METADATA_NO_DELAY
 int on=1;ck(setsockopt(server->sd,IPPROTO_TCP,TCP_NODELAY,&on,sizeof(on))==0,"TCP_NODELAY failed");
#endif
 mark("socket-option");
 /* Missing environments are rejected before JS_CONNECT, which could create one. */
 for(int i=2;i<4;i++){ck(js_env_exist(server,argv[i])==1,"existing environments required");mark("exist");}
 printf("{\"environments\":[");
 for(int i=2;i<4;i++){
  struct wnn_env *env=js_connect_lang(server,argv[i],"ja_JP");ck(env!=NULL,"attach existing environment failed");mark("attach");
  struct wnn_ret_buf result={0,NULL};int n=js_dic_list(env,&result);ck(n>0&&n<=64,"inventory bound");mark("list");
  WNN_DIC_INFO *rows=(WNN_DIC_INFO *)result.buf;
  if(i>2){putchar(',');}
  printf("{\"name\":");string(argv[i],32);printf(",\"id\":%d,\"rows\":[",env->env_id);
  for(int j=0;j<n;j++){
   WNN_DIC_INFO *r=&rows[j];if(j)putchar(',');
   printf("[%d,%d,%d,%d,%d,%d,%d,%d,\"\",",r->dic_no,r->body,r->hindo,r->rw,r->hindo_rw,r->enablef,r->nice,r->rev);
   string(r->fname,sizeof(r->fname));putchar(',');string(r->hfname,sizeof(r->hfname));
   printf(",\"\",\"\",%d,%d,%d,%d]",r->type,r->gosuu,r->localf,r->hlocalf);
  }
  printf("]}");free(result.buf);ck(js_disconnect(env)>=0,"disconnect failed");mark("detach");
 }
 printf("]}\n");ck(js_close(server)>=0,"close failed");mark("close");return 0;
}
