#import <Foundation/Foundation.h>
#import <mach-o/loader.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^LCParseMachOCallback)(const char *path, struct mach_header_64 *header, int fd, void *filePtr, uint64_t size);
NSString * _Nullable LCParseMachO(const char *path, bool readOnly, NS_NOESCAPE LCParseMachOCallback callback);

NS_ASSUME_NONNULL_END
