#define _GNU_SOURCE
#include "common/channel.h"
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
static int safe(const char *s){if(!*s||strlen(s)>63||s[0]=='-'||s[strlen(s)-1]=='-')return 0;for(;*s;s++)if(!islower((unsigned char)*s)&&!isdigit((unsigned char)*s)&&*s!='-')return 0;return 1;}
static int prepare(int dir,const char *label,size_t bytes){
 int fd=openat(dir,label,O_RDWR|O_CREAT|O_NOFOLLOW|O_CLOEXEC,0666);if(fd<0)return -1;if(flock(fd,LOCK_EX)){close(fd);return -1;}struct stat st;int result=-1;size_t extent=offsetof(rtss_channel,data)+2*bytes;
 if(fstat(fd,&st)||!S_ISREG(st.st_mode))goto done;
 if(st.st_size==0){if(ftruncate(fd,(off_t)extent))goto done;rtss_channel *c=mmap(NULL,extent,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);if(c==MAP_FAILED)goto done;memset(c,0,extent);atomic_init(&c->current_idx,0);c->sample_size=bytes;c->abi=RTSS_CHANNEL_ABI;munmap(c,extent);}
 else{if(st.st_size!=(off_t)extent){fprintf(stderr,"SHM extent mismatch: %s\n",label);goto done;}rtss_channel *c=mmap(NULL,extent,PROT_READ,MAP_SHARED,fd,0);if(c==MAP_FAILED)goto done;int index=atomic_load_explicit(&c->current_idx,memory_order_acquire);int valid=c->abi==RTSS_CHANNEL_ABI&&c->sample_size==bytes&&index>=0&&index<=1;munmap(c,extent);if(!valid){fprintf(stderr,"SHM ABI mismatch: %s\n",label);goto done;}}
 result=0;
done:flock(fd,LOCK_UN);close(fd);return result;
}
int main(int argc,char **argv){
 int cleanup=argc==3&&!strcmp(argv[1],"--cleanup");const char *scope=argc>1?argv[cleanup?2:1]:"";if(!safe(scope)||(!cleanup&&argc<3)){fprintf(stderr,"usage: shm-init UID label:bytes ... | --cleanup UID\n");return 2;}
 const char *base=getenv("RTSS_CHANNEL_ROOT");if(!base)base="/channels";int root=open(base,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);if(root<0){perror("channel root");return 3;}
 if(!cleanup&&mkdirat(root,scope,0777)&&errno!=EEXIST){perror("scope mkdir");return 3;}int dir=openat(root,scope,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);if(dir<0){if(cleanup&&errno==ENOENT)return 0;perror("scope open");return 3;}
 if(cleanup){DIR *d=fdopendir(dup(dir));if(!d)return 4;struct dirent *e;while((e=readdir(d))){if(!strcmp(e->d_name,".")||!strcmp(e->d_name,".."))continue;struct stat st;if(fstatat(dir,e->d_name,&st,AT_SYMLINK_NOFOLLOW)||!S_ISREG(st.st_mode)||unlinkat(dir,e->d_name,0)){perror("scope cleanup");closedir(d);return 4;}}closedir(d);close(dir);if(unlinkat(root,scope,AT_REMOVEDIR)){perror("scope remove");return 4;}close(root);return 0;}
 for(int i=2;i<argc;i++){char *colon=strchr(argv[i],':');if(!colon)return 2;*colon='\0';char *end;unsigned long bytes=strtoul(colon+1,&end,10);if(!safe(argv[i])||!* (colon+1)||*end||!bytes||bytes>1048576)return 2;if(prepare(dir,argv[i],bytes)){perror("prepare channel");return 4;}}
 close(dir);close(root);return 0;
}
