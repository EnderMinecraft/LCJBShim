#import "LCMachOHelper.h"
#import <fcntl.h>
#import <sys/mman.h>
#import <sys/stat.h>
#import <unistd.h>
#import <mach-o/fat.h>
#import <libkern/OSByteOrder.h>
#import <errno.h>
#import <string.h>

NSString *LCParseMachO(const char *path, bool readOnly, LCParseMachOCallback callback) {
    int fd = open(path, readOnly ? O_RDONLY : O_RDWR, readOnly ? 0400 : 0600);
    if (fd < 0) {
        return [NSString stringWithFormat:@"Failed to open %s: %s", path, strerror(errno)];
    }
    struct stat s = {0};
    fstat(fd, &s);
    if (s.st_size < (off_t)sizeof(uint32_t)) {
        close(fd);
        return @"File too small";
    }

    void *map = mmap(NULL, s.st_size, readOnly ? PROT_READ : (PROT_READ | PROT_WRITE), readOnly ? MAP_PRIVATE : MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        return [NSString stringWithFormat:@"Failed to map %s: %s", path, strerror(errno)];
    }

    uint32_t magic = *(uint32_t *)map;
    if (magic == FAT_CIGAM) {
        struct fat_header *header = (struct fat_header *)map;
        struct fat_arch *arch = (struct fat_arch *)(map + sizeof(struct fat_header));
        uint32_t nfat = OSSwapInt32(header->nfat_arch);
        for (uint32_t i = 0; i < nfat; i++) {
            int cputype = OSSwapInt32(arch->cputype);
            if (cputype == CPU_TYPE_ARM64 || cputype == CPU_TYPE_ARM) {
                callback(path, (struct mach_header_64 *)(map + OSSwapInt32(arch->offset)), fd, map, OSSwapInt32(arch->size));
            }
            arch = (struct fat_arch *)((uint8_t *)arch + sizeof(struct fat_arch));
        }
    } else if (magic == MH_MAGIC_64 || magic == MH_MAGIC) {
        callback(path, (struct mach_header_64 *)map, fd, map, (uint64_t)s.st_size);
    } else {
        munmap(map, s.st_size);
        close(fd);
        return @"Not a Mach-O file";
    }

    if (!readOnly) {
        msync(map, s.st_size, MS_SYNC);
    }
    munmap(map, s.st_size);
    close(fd);
    return nil;
}

static struct linkedit_data_command *findSignatureCmd(struct mach_header_64 *header) {
    struct load_command *cmd = (struct load_command *)((uint8_t *)header + sizeof(struct mach_header_64));
    for (uint32_t i = 0; i < header->ncmds; i++) {
        if (cmd->cmd == LC_CODE_SIGNATURE) {
            return (struct linkedit_data_command *)cmd;
        }
        cmd = (struct load_command *)((uint8_t *)cmd + cmd->cmdsize);
    }
    return NULL;
}

bool LCCheckCodeSignature(const char *path) {
    __block bool checked = false;
    __block bool valid = false;
    LCParseMachO(path, true, ^(const char *p, struct mach_header_64 *header, int fd, void *filePtr, uint64_t size) {
        if (checked || header->cputype != CPU_TYPE_ARM64) return;
        checked = true;
        struct linkedit_data_command *csCmd = findSignatureCmd(header);
        if (!csCmd) return;

        off_t sliceOffset = (uint8_t *)header - (uint8_t *)filePtr;
        fsignatures_t siginfo;
        siginfo.fs_file_start = sliceOffset;
        siginfo.fs_blob_start = (void *)(uintptr_t)csCmd->dataoff;
        siginfo.fs_blob_size = csCmd->datasize;
        if (fcntl(fd, F_ADDFILESIGS_RETURN, &siginfo) != -1) {
            valid = true;
        }
    });
    return valid;
}

void LCPatchMachOFixupARM64eSlice(const char *path) {
    int fd = open(path, O_RDWR, 0600);
    if (fd < 0) return;
    struct stat s = {0};
    fstat(fd, &s);
    if (s.st_size < (off_t)sizeof(struct fat_header)) {
        close(fd);
        return;
    }
    void *map = mmap(NULL, s.st_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        return;
    }
    if (*(uint32_t *)map == FAT_CIGAM) {
        struct fat_header *header = (struct fat_header *)map;
        struct fat_arch *arch = (struct fat_arch *)((uint8_t *)map + sizeof(struct fat_header));
        uint32_t nfat = OSSwapInt32(header->nfat_arch);
        for (uint32_t i = 0; i < nfat; i++) {
            if (OSSwapInt32(arch->cputype) == CPU_TYPE_ARM64 && OSSwapInt32(arch->cpusubtype) == CPU_SUBTYPE_ARM64E) {
                struct mach_header_64 *mh = (struct mach_header_64 *)((uint8_t *)map + OSSwapInt32(arch->offset));
                mh->cpusubtype |= CPU_SUBTYPE_LIB64;
                arch->cpusubtype = htonl(mh->cpusubtype);
                break;
            }
            arch = (struct fat_arch *)((uint8_t *)arch + sizeof(struct fat_arch));
        }
    }
    msync(map, s.st_size, MS_SYNC);
    munmap(map, s.st_size);
    close(fd);
}
