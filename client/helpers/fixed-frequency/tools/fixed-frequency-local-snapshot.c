/* WnnSync modifications Copyright (C) 2026 realskk
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
/* Existing-environment SAVE then RECEIVE. No dictionary attachment or HINDO_SET.
 * Default build only accepts the local standard server and skk/skkR.
 * The private-test build cannot connect to the production port.
 */
#define _POSIX_C_SOURCE 200809L
#define _XOPEN_SOURCE 700
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <unistd.h>
#include <errno.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include "../wnn-client.h"
extern int js_env_exist(WNN_JSERVER_ID *, char *);
extern int js_file_receive(struct wnn_env *, int, char *);
static void ck(int yes,const char *why){if(!yes){fprintf(stderr,"local-snapshot: %s (wnn=%d)\n",why,wnn_errorno);exit(2);}}
static int samepath(const char *a,const char *b){
 if(!strcmp(a,b))return 1;
 char *real_a=realpath(a,NULL),*real_b=realpath(b,NULL);
 int same=real_a&&real_b&&!strcmp(real_a,real_b);free(real_a);free(real_b);return same;
}
static int number(char *text){char *end;long n=strtol(text,&end,10);ck(*text&&!*end&&n>=0&&n<=10000000,"bounded integer required");return (int)n;}
int main(int argc,char **argv){
 ck(argc==12||argc==13,"endpoint env env-id dic-id body-id hindo-id count catalog-size body frequency inspect|snapshot [output]");
 ck(!strncmp(argv[1],"127.0.0.1:",10),"loopback required");int offset=number(argv[1]+10);
#ifdef WNN_LOCAL_SNAPSHOT_PRIVATE_TEST
 ck(offset>=26879&&offset<=43262&&!strcmp(argv[2],"standard-a"),"private test endpoint/environment required");
 ck(strstr(argv[9],"/tmp/codex/")&&strstr(argv[10],"/tmp/codex/"),"private test paths required");
#else
 ck(offset==0&&(!strcmp(argv[2],"skk")||!strcmp(argv[2],"skkR")),"existing local default environment required");
#endif
 int env_id=number(argv[3]),dic_id=number(argv[4]),body_id=number(argv[5]),hindo_id=number(argv[6]);
 int count=number(argv[7]),size=number(argv[8]);ck(count>0&&size>0&&size<=64,"catalog bounds");
 ck(argv[9][0]=='/'&&argv[10][0]=='/'&&strlen(argv[9])<4096&&strlen(argv[10])<4096,"absolute bounded paths required");
 int snapshot=!strcmp(argv[11],"snapshot");ck((snapshot&&argc==13)||(!strcmp(argv[11],"inspect")&&argc==12),"known operation required");
 if(snapshot){
  struct stat parent,output;char path[4096];ck(strlen(argv[12])<sizeof(path)&&argv[12][0]=='/',"bounded output required");
  strcpy(path,argv[12]);char *slash=strrchr(path,'/');ck(slash!=NULL&&slash!=path,"private output parent required");*slash='\0';
  ck(lstat(path,&parent)==0&&S_ISDIR(parent.st_mode)&&parent.st_uid==geteuid()&&(parent.st_mode&0777)==0700,"owned private output directory required");
  ck(lstat(argv[12],&output)<0&&errno==ENOENT,"new snapshot output required");
 }
 alarm(30);signal(SIGPIPE,SIG_IGN);
 WNN_JSERVER_ID *server=js_open_lang(argv[1],"ja_JP",5);ck(server!=NULL,"connect");
 int on=1;ck(setsockopt(server->sd,IPPROTO_TCP,TCP_NODELAY,&on,sizeof(on))==0,"TCP_NODELAY");
 ck(js_env_exist(server,argv[2])==1,"existing environment required");
 struct wnn_env *env=js_connect_lang(server,argv[2],"ja_JP");ck(env!=NULL&&env->env_id==env_id,"environment ID differs");
 struct wnn_ret_buf result={0,NULL};int n=js_dic_list(env,&result);ck(n==size,"catalog size differs");
 WNN_DIC_INFO *rows=(WNN_DIC_INFO *)result.buf;int found=0;
 for(int i=0;i<n;i++)if(rows[i].dic_no==dic_id){
  WNN_DIC_INFO *r=&rows[i];found++;
  ck(r->body==body_id&&r->hindo==hindo_id&&r->gosuu==count&&r->rw==WNN_DIC_RDONLY&&r->hindo_rw==WNN_DIC_RW&&r->enablef==1&&r->type==WNN_REV_DICT&&r->rev==(!strcmp(argv[2],"skkR")?1:0),"loaded file binding differs");
  ck(r->localf==1&&r->hlocalf==1&&samepath(r->fname,argv[9])&&samepath(r->hfname,argv[10]),"server-local files differ");
 }
 ck(found==1,"unique dictionary required");free(result.buf);
 if(snapshot){
  /* RECEIVE clears the dirty flag: never receive before an acknowledged SAVE. */
  ck(js_file_write(env,hindo_id,argv[10])>=0,"explicit frequency SAVE");
  ck(js_file_receive(env,hindo_id,argv[12])>=0,"saved frequency RECEIVE");
 }
 ck(js_disconnect(env)>=0,"disconnect");ck(js_close(server)>=0,"close");
 printf("{\"inspected\":true,\"saved\":%s,\"received\":%s}\n",snapshot?"true":"false",snapshot?"true":"false");return 0;
}
