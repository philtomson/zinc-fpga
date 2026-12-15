/* bare metal: no directories (fpga/ae350/rt/mem_shim.c) */
#ifndef _SHIM_DIRENT_H
#define _SHIM_DIRENT_H
struct dirent { char d_name[256]; };
typedef struct _shim_dir DIR;
DIR *opendir(const char *);
struct dirent *readdir(DIR *);
int closedir(DIR *);
#endif
