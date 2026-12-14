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
