/* WnnSync modifications Copyright (C) 2026 realskk
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
/* Isolated prototype: read a private jserver frequency, or compare saved .h.
 * No word/frequency update RPC. No default endpoint or installation behavior.
 * Inputs/output directory must be controlled by the caller holding its locks.
 */
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <sys/stat.h>
#include <wnn/jllib.h>
#include "../wnn-client.h"
extern int js_file_receive(struct wnn_env *, int, char *);
#define LIMIT 10000000U
#define CHANGES 4096U
static const unsigned char magic[16]={0xa3,0xd7,0xa3,0xee,0xa3,0xee,0xa4,0xce,0xa5,0xd5,0xa5,0xa1,0xa5,0xa4,0xa5,0xeb};
static void check(int yes,const char *message){if(!yes){fprintf(stderr,"%s (wnn=%d)\n",message,wnn_errorno);exit(2);}}
static uint32_t be(const unsigned char *p){return ((uint32_t)p[0]<<24)|((uint32_t)p[1]<<16)|((uint32_t)p[2]<<8)|p[3];}
static FILE *regular(const char *name){int fd=open(name,O_RDONLY|O_NOFOLLOW);struct stat s;check(fd>=0,"open input");check(fstat(fd,&s)==0&&S_ISREG(s.st_mode),"regular input required");FILE*f=fdopen(fd,"rb");check(f!=NULL,"fdopen");return f;}
static void header(FILE*f,unsigned char*h,int type){check(fread(h,1,192,f)==192,"truncated header");check(!memcmp(h,magic,16)&&be(h+16)==(uint32_t)type,"Wnn magic/type mismatch");}
static unsigned char *frequency(const char *body,const char *freq,size_t *count){
 unsigned char b[192],h[192];FILE*f=regular(body);header(f,b,1);check(fclose(f)==0,"close body");
 f=regular(freq);header(f,h,2);uint32_t comments=be(h+156),n=be(h+160);
 check(n>0&&n<=LIMIT&&comments<=100000,"frequency bounds");
 check(be(b+140)==n&&!memcmp(b+48,h+128,28),"body/frequency binding mismatch");
 unsigned char*p=malloc(n);check(p!=NULL,"allocation");
 check(fseek(f,(long)comments*2,SEEK_CUR)==0&&fread(p,1,n,f)==n&&fgetc(f)==EOF&&!ferror(f),"frequency length mismatch");
 check(fclose(f)==0,"close frequency");*count=n;return p;
}
static int expanded(unsigned v){if(v<=4)return (int)v;unsigned c=v>>2;return (int)((v-(c<<1))*(c+1)+(c>>1));}
static void scan(char **a,int changed_only){
 size_t n;unsigned char*p=frequency(a[0],a[1],&n),*old=NULL;
 if(strcmp(a[2],"-")){FILE*f=regular(a[2]);old=malloc(n);check(old!=NULL,"baseline allocation");check(fread(old,1,n,f)==n&&fgetc(f)==EOF&&!ferror(f),"baseline length mismatch");check(fclose(f)==0,"baseline close");}
 struct change {size_t serial;unsigned before,after;int delta;} rows[CHANGES];size_t used=0;
 for(size_t i=0;i<n;i++){
  p[i]&=127;
  if(!old)continue;
  check(old[i]<=127,"baseline not normalized");if(p[i]==old[i])continue;
  check(p[i]!=127&&old[i]!=127&&p[i]>old[i],"decrease or disable transition requires review");
  check(used<CHANGES,"change batch limit exceeded");rows[used++]=(struct change){i,old[i],p[i],expanded(p[i])-expanded(old[i])};
 }
 /* No output is created until the entire comparison has passed validation. */
 int created=!changed_only||!old||used>0;
 if(created){
 int fd=open(a[3],O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600);check(fd>=0,"exclusive snapshot output");
 size_t done=0;while(done<n){ssize_t w=write(fd,p+done,n-done);check(w>0,"write snapshot");done+=(size_t)w;}
 check(fsync(fd)==0&&close(fd)==0,"save snapshot");
 }
 printf("{\"count\":%zu,\"output_created\":%s,\"rows\":[",n,created?"true":"false");
 for(size_t i=0;i<used;i++)printf("%s[%zu,%u,%u,%d]",i?",":"",rows[i].serial,rows[i].before,rows[i].after,rows[i].delta);
 puts("]}");free(old);free(p);
}
/* One-time initialization candidate: normalized arrays, never a sum. */
static void merge_initial(int argc,char **argv){
 check(argc>=5&&argc<=20,"merge-initial output seed snapshots required");
 FILE*f=regular(argv[3]);struct stat st;check(fstat(fileno(f),&st)==0&&st.st_size>0&&st.st_size<=LIMIT,"initial size");
 size_t n=(size_t)st.st_size;unsigned char*p=malloc(n);check(p!=NULL,"initial allocation");
 check(fread(p,1,n,f)==n&&fgetc(f)==EOF&&!ferror(f),"initial read");check(fclose(f)==0,"initial close");
 for(size_t i=0;i<n;i++)check(p[i]<127,"initial disabled or not normalized");
 for(int j=4;j<argc;j++){
  f=regular(argv[j]);unsigned char block[65536];size_t position=0,used;
  while((used=fread(block,1,sizeof(block),f))>0){
   check(used<=n-position,"initial lengths differ");
   for(size_t i=0;i<used;i++){check(block[i]<127,"snapshot disabled or not normalized");if(block[i]>p[position+i])p[position+i]=block[i];}
   position+=used;
  }
  check(!ferror(f)&&position==n,"initial lengths differ");check(fclose(f)==0,"snapshot close");
 }
 int fd=open(argv[2],O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600);check(fd>=0,"exclusive initial output");
 size_t done=0;while(done<n){ssize_t w=write(fd,p+done,n-done);check(w>0,"write initial");done+=(size_t)w;}
 check(fsync(fd)==0&&close(fd)==0,"save initial");free(p);
 printf("{\"count\":%zu,\"inputs\":%d,\"output_created\":true}\n",n,argc-3);
}
static void receive(char **a,int cached_experiment,const char *server_body){
 /* libwnn's :suffix is a port OFFSET, not the TCP port itself. */
 char *end;check(!strncmp(a[0],"127.0.0.1:",10),"explicit loopback endpoint required");long offset=strtol(a[0]+10,&end,10);
 check(*end==0&&offset>=49152-22273&&offset<=65535-22273,"private high TCP port required");
 struct stat st;int exists=lstat(a[3],&st)==0;
 check((!exists&&errno==ENOENT)||(cached_experiment&&S_ISREG(st.st_mode)),"receive output must not exist or be experiment cache");
 if(exists){size_t previous_count;unsigned char*p=frequency(a[2],a[3],&previous_count);free(p);}
 struct wnn_buf*b=jl_open_lang(a[1],a[0],"ja_JP",NULL,NULL,NULL,5);check(b!=NULL,"open private environment");
 WNN_DIC_INFO*list=NULL;int n=jl_dic_list_e(jl_env(b),&list),found=0,fid=-1;
 for(int i=0;i<n;i++)if(!strcmp(list[i].fname,server_body?server_body:a[2])){found++;fid=list[i].hindo;check(list[i].rw==WNN_DIC_RDONLY,"fixed body required");}
 check(found==1&&fid>=0,"unique external-frequency dictionary required");
 check(js_file_receive(jl_env(b),fid,a[3])>=0,"receive snapshot");jl_close(b);
 size_t count;unsigned char*p=frequency(a[2],a[3],&count);free(p);
 printf("{\"received\":true,\"count\":%zu}\n",count);
}
/* Sparse initial enrollment targets, not a scheduled full-array operation. */
static void initial_targets(int argc,char **argv){
 check(argc==5,"initial-targets output capture candidate required");
 FILE *f=regular(argv[3]);struct stat st;
 check(fstat(fileno(f),&st)==0&&st.st_size>0&&st.st_size<=LIMIT,"capture size");
 size_t n=(size_t)st.st_size;unsigned char *a=malloc(n),*b=malloc(n);
 check(a&&b,"target allocation");
 check(fread(a,1,n,f)==n&&fgetc(f)==EOF&&!ferror(f),"capture length");
 check(fclose(f)==0,"capture close");f=regular(argv[4]);
 check(fread(b,1,n,f)==n&&fgetc(f)==EOF&&!ferror(f),"candidate length");
 check(fclose(f)==0,"candidate close");size_t targets=0;
 for(size_t i=0;i<n;i++){
  check(a[i]<127&&b[i]<127&&b[i]>=a[i],"initial decrease/disable requires review");
  targets+=(b[i]>a[i]);
 }
 int fd=open(argv[2],O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600);
 check(fd>=0,"exclusive targets output");
 for(size_t i=0;i<n;i++)if(b[i]>a[i]){
  unsigned char serial[4]={(unsigned char)(i>>24),(unsigned char)(i>>16),(unsigned char)(i>>8),(unsigned char)i};
  size_t done=0;
  while(done<4){ssize_t w=write(fd,serial+done,4-done);check(w>0,"write initial target");done+=(size_t)w;}
 }
 check(fsync(fd)==0&&close(fd)==0,"save initial targets");free(a);free(b);
 printf("{\"count\":%zu,\"targets\":%zu}\n",n,targets);
}
int main(int argc,char **argv){
 alarm(30);if(argc>1&&!strcmp(argv[1],"initial-targets")){initial_targets(argc,argv);return 0;}
 if(argc>1&&!strcmp(argv[1],"merge-initial")){merge_initial(argc,argv);return 0;}
 check(argc==6||argc==7,"scan body .h baseline|- output OR receive endpoint env body output required");
 if(!strcmp(argv[1],"scan")||!strcmp(argv[1],"scan-changed")){check(argc==6,"scan arguments");scan(argv+2,!strcmp(argv[1],"scan-changed"));}
 else if(!strcmp(argv[1],"receive"))receive(argv+2,0,argc==7?argv[6]:NULL);
 else if(!strcmp(argv[1],"receive-cached-experiment"))receive(argv+2,1,argc==7?argv[6]:NULL);
 else {
  check(0,"unknown command");
 }
 return 0;
}
