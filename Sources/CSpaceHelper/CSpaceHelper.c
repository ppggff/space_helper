#include "include/CSpaceHelper.h"

#include <sys/attr.h>
#include <dirent.h>
#include <dispatch/dispatch.h>
#include <limits.h>
#include <sys/unistd.h>
#include <sys/acl.h>
#include <sys/mount.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int SHReadU32(uint8_t **cursor, uint8_t *end, uint32_t *value) {
    if ((size_t)(end - *cursor) < sizeof(*value)) return -1;
    memcpy(value, *cursor, sizeof(*value));
    *cursor += sizeof(*value);
    return 0;
}

static int SHReadI32(uint8_t **cursor, uint8_t *end, int32_t *value) {
    return SHReadU32(cursor, end, (uint32_t *)value);
}

static int SHReadU64(uint8_t **cursor, uint8_t *end, uint64_t *value) {
    if ((size_t)(end - *cursor) < sizeof(*value)) return -1;
    memcpy(value, *cursor, sizeof(*value));
    *cursor += sizeof(*value);
    return 0;
}

static int SHReadI64(uint8_t **cursor, uint8_t *end, int64_t *value) {
    return SHReadU64(cursor, end, (uint64_t *)value);
}

static struct attrlist SHAttributes(int includeName) {
    struct attrlist attributes;
    memset(&attributes, 0, sizeof(attributes));
    attributes.bitmapcount = ATTR_BIT_MAP_COUNT;
    attributes.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR |
        ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME |
        ATTR_CMN_FLAGS | ATTR_CMN_FILEID;
    if (includeName) attributes.commonattr |= ATTR_CMN_NAME;
    attributes.fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_TOTALSIZE |
        ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATAALLOCSIZE;
    attributes.forkattr = ATTR_CMNEXT_REALDEVID | ATTR_CMNEXT_CLONEID |
        ATTR_CMNEXT_EXT_FLAGS | ATTR_CMNEXT_CLONE_REFCNT;
    return attributes;
}

static int SHParseRecord(uint8_t *record, size_t length, int requireName,
                         SHEntry *entry, int *ordinaryDirectory) {
    uint8_t *end = record + length;
    uint8_t *cursor = record;
    uint32_t recordLength = 0;
    attribute_set_t returned;
    memset(&returned, 0, sizeof(returned));
    if (SHReadU32(&cursor, end, &recordLength) != 0 || recordLength != length) return -1;
    if ((size_t)(end - cursor) < sizeof(returned)) return -1;
    memcpy(&returned, cursor, sizeof(returned));
    cursor += sizeof(returned);

    if (returned.commonattr & ATTR_CMN_ERROR) {
        if (SHReadU32(&cursor, end, &entry->error) != 0) return -1;
    }
    if (returned.commonattr & ATTR_CMN_NAME) {
        uint8_t *reference = cursor;
        int32_t offset = 0;
        uint32_t nameLength = 0;
        if (SHReadI32(&cursor, end, &offset) != 0 ||
            SHReadU32(&cursor, end, &nameLength) != 0 || offset < 0) return -1;
        uint8_t *name = reference + offset;
        if (name < record || name > end || (size_t)(end - name) < nameLength) return -1;
        entry->name = (const char *)name;
        entry->nameLength = nameLength > 0 && name[nameLength - 1] == 0 ? nameLength - 1 : nameLength;
    } else if (requireName) {
        return -1;
    }
    if (returned.commonattr & ATTR_CMN_DEVID) {
        if (SHReadI32(&cursor, end, &entry->deviceID) != 0) return -1;
    }
    if (returned.commonattr & ATTR_CMN_OBJTYPE) {
        if (SHReadU32(&cursor, end, &entry->objectType) != 0) return -1;
    }
    if (returned.commonattr & ATTR_CMN_MODTIME) {
        if (SHReadI64(&cursor, end, &entry->modificationSeconds) != 0 ||
            SHReadI64(&cursor, end, &entry->modificationNanoseconds) != 0) return -1;
    }
    if (returned.commonattr & ATTR_CMN_FLAGS) {
        if (SHReadU32(&cursor, end, &entry->flags) != 0) return -1;
    }
    if (returned.commonattr & ATTR_CMN_FILEID) {
        if (SHReadU64(&cursor, end, &entry->fileID) != 0) return -1;
    }

    uint32_t mountStatus = 0;
    if (returned.dirattr & ATTR_DIR_MOUNTSTATUS) {
        if (SHReadU32(&cursor, end, &mountStatus) != 0) return -1;
    }
    if (ordinaryDirectory) {
        uint32_t identity = ATTR_CMN_DEVID | ATTR_CMN_FILEID | ATTR_CMN_FLAGS;
        *ordinaryDirectory = (returned.dirattr & ATTR_DIR_MOUNTSTATUS) != 0 &&
            (returned.commonattr & identity) == identity && entry->fileID != 0 &&
            mountStatus == 0 && !(entry->flags & SF_FIRMLINK);
    }

    if (returned.fileattr != 0) {
        entry->returnedFileAttributes = returned.fileattr;
        uint32_t linkCount = 0;
        int64_t logicalSize = 0, allocatedSize = 0, dataAllocatedSize = 0;
        uint32_t fields = ordinaryDirectory ? returned.fileattr :
            ATTR_FILE_LINKCOUNT | ATTR_FILE_TOTALSIZE | ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATAALLOCSIZE;
        if (((fields & ATTR_FILE_LINKCOUNT) && SHReadU32(&cursor, end, &linkCount) != 0) ||
            ((fields & ATTR_FILE_TOTALSIZE) && SHReadI64(&cursor, end, &logicalSize) != 0) ||
            ((fields & ATTR_FILE_ALLOCSIZE) && SHReadI64(&cursor, end, &allocatedSize) != 0) ||
            ((fields & ATTR_FILE_DATAALLOCSIZE) && SHReadI64(&cursor, end, &dataAllocatedSize) != 0)) return -1;
        if (returned.fileattr & ATTR_FILE_LINKCOUNT) entry->linkCount = linkCount;
        if (returned.fileattr & ATTR_FILE_TOTALSIZE) entry->logicalSize = logicalSize > 0 ? (uint64_t)logicalSize : 0;
        if (returned.fileattr & ATTR_FILE_ALLOCSIZE) entry->allocatedSize = allocatedSize > 0 ? (uint64_t)allocatedSize : 0;
        if (returned.fileattr & ATTR_FILE_DATAALLOCSIZE) entry->dataAllocatedSize = dataAllocatedSize > 0 ? (uint64_t)dataAllocatedSize : 0;
    }
    if (returned.forkattr != 0) {
        int32_t physicalDeviceID = 0;
        uint32_t cloneReferenceCount = 0;
        uint32_t fields = ordinaryDirectory ? returned.forkattr :
            ATTR_CMNEXT_REALDEVID | ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS | ATTR_CMNEXT_CLONE_REFCNT;
        if (((fields & ATTR_CMNEXT_REALDEVID) && SHReadI32(&cursor, end, &physicalDeviceID) != 0) ||
            ((fields & ATTR_CMNEXT_CLONEID) && SHReadU64(&cursor, end, &entry->cloneID) != 0) ||
            ((fields & ATTR_CMNEXT_EXT_FLAGS) && SHReadU64(&cursor, end, &entry->extendedFlags) != 0) ||
            ((fields & ATTR_CMNEXT_CLONE_REFCNT) && SHReadU32(&cursor, end, &cloneReferenceCount) != 0)) return -1;
        if (returned.forkattr & ATTR_CMNEXT_REALDEVID) entry->physicalDeviceID = (uint64_t)(uint32_t)physicalDeviceID;
        if (!(returned.forkattr & ATTR_CMNEXT_CLONEID)) entry->cloneID = 0;
        if (!(returned.forkattr & ATTR_CMNEXT_EXT_FLAGS)) entry->extendedFlags = 0;
        if (returned.forkattr & ATTR_CMNEXT_CLONE_REFCNT) entry->cloneReferenceCount = cloneReferenceCount;
    }
    return 0;
}

static void SHFillFromStat(SHEntry *entry, const struct stat *status) {
    entry->fileID = (uint64_t)status->st_ino;
    entry->deviceID = (int32_t)status->st_dev;
    entry->physicalDeviceID = (uint64_t)(uint32_t)status->st_dev;
    entry->objectType = status->st_mode & S_IFMT;
    // Bulk enumeration only provides ATTR_FILE_LINKCOUNT for files.
    // Directory st_nlink includes children and is not a hard-link count.
    entry->linkCount = S_ISDIR(status->st_mode) ? 1 : (uint32_t)status->st_nlink;
    entry->flags = status->st_flags;
    entry->logicalSize = status->st_size > 0 ? (uint64_t)status->st_size : 0;
    entry->allocatedSize = status->st_blocks > 0 ? (uint64_t)status->st_blocks * 512 : 0;
    entry->dataAllocatedSize = entry->allocatedSize;
    entry->modificationSeconds = (int64_t)status->st_mtimespec.tv_sec;
    entry->modificationNanoseconds = (int64_t)status->st_mtimespec.tv_nsec;
}

int SHReadDirectory(const char *path, SHEntryCallback callback, void *context) {
    return SHReadDirectoryWithOptions(path, callback, context, NULL);
}

enum { SHDirectoryBufferSize = 256 * 1024 };

// Process-wide and irreversible. Enabled by the privileged daemon before it
// starts any threads, so no path-based read can run with its permissions.
static int pathReadsDisabled;
void SHDisablePathReads(void) {
    pathReadsDisabled = 1;
}

// A mode check alone misses additional write grants in extended ACLs.
// A protected directory with an unfamiliar ACL is deliberately skipped.
int SHHasNoExtendedACL(int fd) {
    acl_t acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED);
    if (!acl) return errno == ENOENT;
    acl_free(acl);
    return 0;
}

static int SHReadDirectoryUsingBuffer(const char *path, SHEntryCallback callback, void *context,
                                      const SHDirectoryReadOptions *options, uint8_t *buffer, int useMountStatus) {
    if (pathReadsDisabled) return EACCES;
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return errno;
    size_t remaining = options ? options->limit : SIZE_MAX;
    if (options) {
        struct stat directory;
        int error = fstat(fd, &directory) != 0 ? errno : 0;
        if (!error && (directory.st_dev != options->deviceID || directory.st_ino != options->fileID)) error = ESTALE;
        if (error) { close(fd); return error; }
    }
    const size_t capacity = SHDirectoryBufferSize;
    struct attrlist attributes = SHAttributes(1);
    if (useMountStatus) attributes.dirattr = ATTR_DIR_MOUNTSTATUS;
    int result = 0;
    int readAny = 0;
    for (;;) {
        if (options && options->isCancelled && options->isCancelled(context)) {
            result = ECANCELED;
            break;
        }
        // The optional APFS request uses unpacked attributes so a missing
        // mount-status or file attribute can be decoded according to its bitmap.
        uint64_t flags = FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED;
        if (!useMountStatus) flags |= FSOPT_PACK_INVAL_ATTRS;
        int count = getattrlistbulk(fd, &attributes, buffer, capacity, flags);
        if (count < 0 && useMountStatus && !readAny && (errno == ENOTSUP || errno == EINVAL)) {
            useMountStatus = 0;
            attributes.dirattr = 0;
            continue;
        }
        if (count < 0) {
            result = errno;
            break;
        }
        if (count == 0) break;
        readAny = 1;
        uint8_t *cursor = buffer;
        uint8_t *end = buffer + capacity;
        for (int index = 0; index < count; index++) {
            if ((size_t)(end - cursor) < 4) {
                result = EIO;
                break;
            }
            uint32_t length = 0;
            memcpy(&length, cursor, sizeof(length));
            if (length < 28 || (size_t)(end - cursor) < length) {
                result = EIO;
                break;
            }
            SHEntry entry;
            memset(&entry, 0, sizeof(entry));
            entry.linkCount = 1;
            int ordinaryDirectory = 0;
            if (SHParseRecord(cursor, length, 1, &entry, useMountStatus ? &ordinaryDirectory : NULL) != 0) {
                result = EIO;
                break;
            }
            if (entry.nameLength == 0 ||
                (entry.nameLength == 1 && entry.name[0] == '.') ||
                (entry.nameLength == 2 && entry.name[0] == '.' && entry.name[1] == '.')) {
                cursor += length;
                continue;
            }
            if (remaining == 0) { result = EOVERFLOW; break; }
            remaining--;
            if (entry.objectType == VDIR) {
                // Bulk attributes describe the entry on the parent filesystem. At
                // a firmlink or mount point, path-based updates see the target.
                struct stat target;
                if (!ordinaryDirectory && fstatat(fd, entry.name, &target, AT_SYMLINK_NOFOLLOW) == 0 &&
                    S_ISDIR(target.st_mode)) {
                    entry.deviceID = (int32_t)target.st_dev;
                    entry.fileID = (uint64_t)target.st_ino;
                    entry.flags = target.st_flags;
                }
            } else {
                uint32_t required = ATTR_FILE_LINKCOUNT | ATTR_FILE_TOTALSIZE | ATTR_FILE_ALLOCSIZE;
                if ((entry.returnedFileAttributes & required) != required) {
                    struct stat status;
                    if (fstatat(fd, entry.name, &status, AT_SYMLINK_NOFOLLOW) == 0) {
                        if (entry.fileID == 0) entry.fileID = (uint64_t)status.st_ino;
                        if (entry.deviceID == 0) entry.deviceID = (int32_t)status.st_dev;
                        if (entry.physicalDeviceID == 0) entry.physicalDeviceID = (uint64_t)(uint32_t)status.st_dev;
                        if (entry.linkCount == 0) entry.linkCount = (uint32_t)status.st_nlink;
                        if (entry.logicalSize == 0) entry.logicalSize = status.st_size > 0 ? (uint64_t)status.st_size : 0;
                        if (entry.allocatedSize == 0) entry.allocatedSize = status.st_blocks > 0 ? (uint64_t)status.st_blocks * 512 : 0;
                        if (entry.dataAllocatedSize == 0) entry.dataAllocatedSize = entry.allocatedSize;
                    }
                }
            }
            callback(&entry, context);
            cursor += length;
        }
        if (result != 0) break;
    }
    close(fd);
    return result;
}

int SHReadDirectoryWithOptions(const char *path, SHEntryCallback callback, void *context,
                               const SHDirectoryReadOptions *options) {
    uint8_t *buffer = malloc(SHDirectoryBufferSize);
    if (!buffer) return ENOMEM;
    int result = SHReadDirectoryUsingBuffer(path, callback, context, options, buffer, 0);
    free(buffer);
    return result;
}

// Read a single coherent metadata record. Never follow the selected entry to a replacement.
int SHReadPrivateAllocation(const char *path, int32_t expectedDevice, uint64_t expectedInode,
                            uint64_t *allocated, uint64_t *privateBytes, uint32_t *links) {
    if (pathReadsDisabled) return EACCES;
    struct attrlist request = { .bitmapcount = ATTR_BIT_MAP_COUNT,
        .commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_FILEID,
        .fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE, .forkattr = ATTR_CMNEXT_PRIVATESIZE };
    struct __attribute__((packed, aligned(4))) {
        uint32_t length;
        attribute_set_t returned;
        int32_t device;
        uint32_t type;
        uint64_t inode;
        uint32_t links;
        uint64_t allocated, privateBytes;
    } info = {0};
    if (getattrlist(path, &request, &info, sizeof(info), FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED) < 0)
        return errno;
    if (info.length != sizeof(info) || (info.returned.commonattr & request.commonattr) != request.commonattr ||
        (info.returned.fileattr & request.fileattr) != request.fileattr ||
        !(info.returned.forkattr & ATTR_CMNEXT_PRIVATESIZE)) return ENOTSUP;
    if (info.type != VREG || info.inode != expectedInode || info.device != expectedDevice) return ESTALE;
    if (info.privateBytes > info.allocated || info.links == 0) return EIO;
    *links = info.links;
    *allocated = info.allocated;
    *privateBytes = info.privateBytes;
    return 0;
}

int SHReadVolumeUUID(const char *path, uint8_t *uuid) {
    struct attrlist request = {
        .bitmapcount = ATTR_BIT_MAP_COUNT,
        .volattr = ATTR_VOL_INFO | ATTR_VOL_UUID,
    };
    struct __attribute__((packed, aligned(4))) {
        uint32_t length;
        uint8_t uuid[16];
    } reply;
    if (getattrlist(path, &request, &reply, sizeof(reply), FSOPT_NOFOLLOW)) return errno;
    if (reply.length < sizeof(reply)) return ENOTSUP;
    memcpy(uuid, reply.uuid, sizeof(reply.uuid));
    return 0;
}

int SHInspectFile(int directory, const char *name, SHEntry *entry) {
    if (pathReadsDisabled) return EACCES;
    if (!*name || strchr(name, '/') || !strcmp(name, ".") || !strcmp(name, "..")) return EINVAL;
    struct attrlist attributes = SHAttributes(0);
    uint8_t buffer[512];
    if (getattrlistat(directory, name, &attributes, buffer, sizeof(buffer),
                      FSOPT_NOFOLLOW | FSOPT_PACK_INVAL_ATTRS | FSOPT_ATTR_CMN_EXTENDED) < 0) return errno;
    uint32_t length;
    memcpy(&length, buffer, sizeof(length));
    if (length < 4 + sizeof(attribute_set_t) || length > sizeof(buffer)) return EIO;
    attribute_set_t returned;
    memcpy(&returned, buffer + 4, sizeof(returned));
    uint32_t fields = attributes.commonattr & ~(ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR);
    if ((returned.commonattr & fields) != fields || returned.fileattr != attributes.fileattr ||
        returned.forkattr != attributes.forkattr) return ENOTSUP;
    memset(entry, 0, sizeof(*entry));
    if (SHParseRecord(buffer, length, 0, entry, NULL) != 0) return EIO;
    if (entry->error) return (int)entry->error;
    return entry->objectType == VREG ? 0 : ESTALE;
}

int SHReadMetadata(const char *path, SHEntry *entry) {
    memset(entry, 0, sizeof(*entry));
    entry->linkCount = 1;
    struct stat status;
    if (pathReadsDisabled) return EACCES;
    if (lstat(path, &status) != 0) return errno;
    SHFillFromStat(entry, &status);

    struct attrlist attributes = SHAttributes(0);
    uint8_t buffer[512];
    unsigned int flags = FSOPT_NOFOLLOW | FSOPT_PACK_INVAL_ATTRS | FSOPT_ATTR_CMN_EXTENDED;
    int result = getattrlist(path, &attributes, buffer, sizeof(buffer), flags);
    if (result != 0) return 0;
    uint32_t length = 0;
    memcpy(&length, buffer, sizeof(length));
    if (length < 28 || length > sizeof(buffer)) return 0;
    SHEntry extended;
    memset(&extended, 0, sizeof(extended));
    extended.linkCount = 1;
    if (SHParseRecord(buffer, length, 0, &extended, NULL) != 0) return 0;
    entry->cloneID = extended.cloneID;
    entry->cloneReferenceCount = extended.cloneReferenceCount;
    entry->extendedFlags = extended.extendedFlags;
    if (extended.physicalDeviceID != 0) entry->physicalDeviceID = extended.physicalDeviceID;
    if (extended.dataAllocatedSize != 0) entry->dataAllocatedSize = extended.dataAllocatedSize;
    if (extended.allocatedSize != 0) entry->allocatedSize = extended.allocatedSize;
    if (extended.logicalSize != 0) entry->logicalSize = extended.logicalSize;
    return 0;
}

typedef struct {
    SHRecordBatch batch;
    SHDirectoryStreamCallback deliver;
    int delivered;
    int (*cancelled)(void *);
    const SHScanCancellation *cancellation;
    void *context;
    size_t recordsCapacity;
    size_t namesCapacity;
    int error;
} SHBatchBuilder;

int SHIsScanCancelled(const SHScanCancellation *state) {
    return __atomic_load_n(&state->cancelled, __ATOMIC_ACQUIRE) != 0;
}

void SHCancelScan(SHScanCancellation *state) {
    __atomic_store_n(&state->cancelled, 1, __ATOMIC_RELEASE);
}

static void SHBatchAppendEntry(const SHEntry *entry, void *context) {
    SHBatchBuilder *builder = context;
    if (builder->error != 0) return;
    if (builder->batch.count == builder->recordsCapacity) {
        size_t capacity = builder->recordsCapacity == 0 ? 256 : builder->recordsCapacity * 2;
        SHRecord *records = realloc(builder->batch.records, capacity * sizeof(SHRecord));
        if (!records) {
            builder->error = ENOMEM;
            return;
        }
        builder->batch.records = records;
        builder->recordsCapacity = capacity;
    }
    size_t namesRequired = builder->batch.namesCount + entry->nameLength;
    if (namesRequired > builder->namesCapacity) {
        size_t capacity = builder->namesCapacity == 0 ? 4096 : builder->namesCapacity;
        while (capacity < namesRequired) capacity *= 2;
        uint8_t *names = realloc(builder->batch.names, capacity);
        if (!names) {
            builder->error = ENOMEM;
            return;
        }
        builder->batch.names = names;
        builder->namesCapacity = capacity;
    }
    SHRecord *record = &builder->batch.records[builder->batch.count];
    record->nameOffset = (uint32_t)builder->batch.namesCount;
    record->nameLength = entry->nameLength;
    record->fileID = entry->fileID;
    record->logicalSize = entry->logicalSize;
    record->allocatedSize = entry->allocatedSize;
    record->dataAllocatedSize = entry->dataAllocatedSize;
    record->cloneID = entry->cloneID;
    record->physicalDeviceID = entry->physicalDeviceID;
    record->extendedFlags = entry->extendedFlags;
    record->modificationSeconds = entry->modificationSeconds;
    record->modificationNanoseconds = entry->modificationNanoseconds;
    record->deviceID = entry->deviceID;
    record->objectType = entry->objectType;
    record->linkCount = entry->linkCount;
    record->flags = entry->flags;
    record->cloneReferenceCount = entry->cloneReferenceCount;
    record->error = entry->error;
    if (entry->nameLength > 0) {
        memcpy(builder->batch.names + builder->batch.namesCount, entry->name, entry->nameLength);
    }
    builder->batch.namesCount = namesRequired;
    builder->batch.count += 1;
}

enum { SHStreamBatchLimit = 1024 };

static void SHResetStreamBatch(SHRecordBatch *batch) {
    batch->count = 0;
    batch->namesCount = 0;
    batch->directoryCount = 0;
}

static void SHStreamEntry(const SHEntry *entry, void *context) {
    SHBatchBuilder *builder = context;
    // A record error invalidates the batch built since its last delivery.
    if (builder->error) return;
    if (entry->error) {
        builder->error = (int)entry->error;
        return;
    }
    SHBatchAppendEntry(entry, builder);
    if (builder->error) return;
    if (entry->objectType == VDIR) {
        builder->batch.directoryRows[builder->batch.directoryCount++] = (uint16_t)(builder->batch.count - 1);
    }
    if (builder->batch.count >= SHStreamBatchLimit || builder->batch.namesCount >= 256 * 1024) {
        builder->deliver(&builder->batch, 0, builder->context);
        builder->delivered = 1;
        SHResetStreamBatch(&builder->batch);
    }
}

static int SHStreamCancelled(void *context) {
    SHBatchBuilder *builder = context;
    return builder->error || (builder->cancellation && SHIsScanCancelled(builder->cancellation)) ||
        (builder->cancelled && builder->cancelled(builder->context));
}

// Read only the current calibration segment. Directory order and attribute
// lookup order are independent. Nothing is delivered until every lookup has
// succeeded, so an unsupported entry can always use the normal bulk reader.
enum { SHMaxParents = 12, SHMaxRows = 100000, SHMaxNames = 8 * 1024 * 1024 };

typedef struct {
    int fd;
    struct stat stamp;
    size_t first, end;
    int relisted;
    int consumed;
} SHParent;

typedef struct {
    uint64_t inode;
    uint32_t row;
    uint16_t parent;
    uint8_t directory;
} SHLookup;

struct SHCalibrationGroup {
    const SHScanCancellation *cancel;
    size_t count, used, parents, workers;
    int failed, started;
    SHParent parent[SHMaxParents];
    SHLookup order[SHMaxRows];
    SHEntry entries[SHMaxRows];
    char names[SHMaxNames];
};

SHCalibrationGroup *SHCalibrationGroupCreate(const SHScanCancellation *cancel) {
    if (pathReadsDisabled || !cancel) return NULL;
    // A short-lived, demand-paged mapping keeps the large scratch area out
    // of the allocator cache when the private index starts its comparison.
    SHCalibrationGroup *g = mmap(NULL, sizeof(*g), PROT_READ | PROT_WRITE,
                                 MAP_PRIVATE | MAP_ANON, -1, 0);
    if (g == MAP_FAILED) return NULL;
    g->cancel = cancel;
    return g;
}

void SHCalibrationGroupDestroy(SHCalibrationGroup *g) {
    if (!g) return;
    for (size_t i = 0; i < g->parents; ++i) close(g->parent[i].fd);
    munmap(g, sizeof(*g));
}

// Only discard pages wholly inside the consumed range. Adjacent workers
// may still be reading the boundary pages. This is an optional VM hint.
static void SHDiscardPages(const void *first, const void *end) {
    uintptr_t mask = (uintptr_t)getpagesize() - 1;
    uintptr_t lower = ((uintptr_t)first + mask) & ~mask;
    uintptr_t upper = (uintptr_t)end & ~mask;
    if (upper > lower) madvise((void *)lower, upper - lower, MADV_FREE_REUSABLE);
}

int SHCalibrationGroupAdd(SHCalibrationGroup *g, const char *path, int32_t device, uint64_t inode) {
    if (pathReadsDisabled || g->started || g->parents >= SHMaxParents || SHIsScanCancelled(g->cancel)) return 0;
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
    if (fd < 0) return 0;
    size_t parent = g->parents++;
    SHParent *p = &g->parent[parent];
    p->fd = fd;
    struct statfs fs;
    if (fstat(fd, &p->stamp) || p->stamp.st_dev != device || p->stamp.st_ino != inode ||
        (p->stamp.st_flags & (SF_DATALESS | SF_FIRMLINK)) ||
        fstatfs(fd, &fs) || !(fs.f_flags & MNT_LOCAL) || strcmp(fs.f_fstypename, "apfs")) return 0;
    int copy = fcntl(fd, F_DUPFD_CLOEXEC, 0);
    if (copy < 0) return 0;
    DIR *dir = fdopendir(copy);
    if (!dir) { close(copy); return 0; }
    p->first = g->count;
    int complete = 0;
    while (!SHIsScanCancelled(g->cancel)) {
        errno = 0;
        struct dirent *e = readdir(dir);
        if (!e) { complete = errno == 0; break; }
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        size_t n = e->d_namlen;
        if (!e->d_ino || !n || n != strlen(e->d_name) || strchr(e->d_name, '/') ||
            (e->d_type != DT_REG && e->d_type != DT_DIR) ||
            g->count == SHMaxRows || n + 1 > SHMaxNames - g->used) break;
        char *name = g->names + g->used;
        memcpy(name, e->d_name, n + 1);
        g->used += n + 1;
        g->entries[g->count].name = name;
        g->order[g->count] = (SHLookup){ e->d_ino, (uint32_t)g->count, (uint16_t)parent, e->d_type == DT_DIR };
        g->count++;
    }
    closedir(dir);
    p->end = g->count;
    return complete && p->end - p->first >= 1024;
}

static int SHCompareInode(const void *a, const void *b) {
    uint64_t x = ((const SHLookup *)a)->inode, y = ((const SHLookup *)b)->inode;
    return (x > y) - (x < y);
}

static int SHInspectChildDirectory(int fd, const char *name, SHEntry *entry) {
    // Match the unpacked APFS stream. Leave mount points and firmlinks to
    // the bulk reader, which knows how to resolve their target identities.
    struct attrlist attributes = SHAttributes(0);
    attributes.dirattr = ATTR_DIR_MOUNTSTATUS;
    uint8_t buffer[512];
    if (getattrlistat(fd, name, &attributes, buffer, sizeof(buffer),
                      FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED)) return errno;
    uint32_t length;
    memcpy(&length, buffer, sizeof(length));
    int ordinary = 0;
    memset(entry, 0, sizeof(*entry));
    entry->linkCount = 1;
    if (length < 4 + sizeof(attribute_set_t) || length > sizeof(buffer) ||
        SHParseRecord(buffer, length, 0, entry, &ordinary) || !ordinary || entry->error ||
        entry->objectType != VDIR) return ESTALE;
    return 0;
}

static void SHLookupSlice(void *context, size_t worker) {
    SHCalibrationGroup *g = context;
    size_t end = g->count * (worker + 1) / g->workers;
    for (size_t i = g->count * worker / g->workers; i < end; ++i) {
        if (SHIsScanCancelled(g->cancel) || __atomic_load_n(&g->failed, __ATOMIC_RELAXED)) return;
        SHLookup lookup = g->order[i];
        SHParent *p = &g->parent[lookup.parent];
        SHEntry *entry = &g->entries[lookup.row];
        const char *name = entry->name;
        int error = lookup.directory ? SHInspectChildDirectory(p->fd, name, entry) :
                                        SHInspectFile(p->fd, name, entry);
        if (error || entry->fileID != lookup.inode || entry->deviceID != p->stamp.st_dev) {
            __atomic_store_n(&g->failed, 1, __ATOMIC_RELAXED);
            return;
        }
        entry->name = name;
        entry->nameLength = (uint32_t)strlen(name);
    }
}

int SHCalibrationGroupRead(SHCalibrationGroup *g, size_t workers) {
    if (pathReadsDisabled || g->parents < 4 || !workers || SHIsScanCancelled(g->cancel)) return 0;
    if (g->started) return 0;
    g->started = 1;
    qsort(g->order, g->count, sizeof(SHLookup), SHCompareInode);
    // Contiguous files in one directory already have good locality in bulk.
    size_t nearby = 0;
    for (size_t i = 1; i < g->count; ++i) {
        SHLookup a = g->order[i - 1], b = g->order[i];
        if (b.parent != a.parent && b.inode - a.inode <= 16) ++nearby;
    }
    if (nearby * 5 < g->count) return 0;
    g->workers = workers;
    dispatch_apply_f(workers, DISPATCH_APPLY_AUTO, g, SHLookupSlice);
    SHDiscardPages(g->order, g->order + g->count);
    return !g->failed && !SHIsScanCancelled(g->cancel);
}

int SHCalibrationGroupRelisted(const SHCalibrationGroup *g, size_t index) {
    return index < g->parents && g->parent[index].relisted;
}

static const SHParent *SHPreparedParent(SHCalibrationGroup *g, const char *path, int32_t device, uint64_t inode) {
    if (!g || pathReadsDisabled) return NULL;
    for (size_t i = 0; i < g->parents; ++i) {
        SHParent *p = &g->parent[i];
        const struct stat *a = &p->stamp;
        if (a->st_dev != device || a->st_ino != inode) continue;
        if (p->consumed) return NULL;
        p->consumed = 1;
        struct stat b;
        if (lstat(path, &b) || b.st_dev != device || b.st_ino != inode || !S_ISDIR(b.st_mode) ||
            b.st_mtimespec.tv_sec != a->st_mtimespec.tv_sec || b.st_mtimespec.tv_nsec != a->st_mtimespec.tv_nsec ||
            b.st_ctimespec.tv_sec != a->st_ctimespec.tv_sec || b.st_ctimespec.tv_nsec != a->st_ctimespec.tv_nsec) {
            // Each admitted inode has exactly one consumer. The owner checks
            // this flag only after all workers have returned.
            p->relisted = 1;
            return NULL;
        }
        return p;
    }
    return NULL;
}

struct SHDirectoryReader {
    SHCalibrationGroup *group;
    SHBatchBuilder builder;
    int useMountStatus;
    uint16_t directoryRows[SHStreamBatchLimit];
    uint8_t buffer[SHDirectoryBufferSize];
};

SHDirectoryReader *SHDirectoryReaderCreate(const char *root) {
    SHDirectoryReader *reader = calloc(1, sizeof(SHDirectoryReader));
    if (!reader) return NULL;
    struct statfs fs;
    if (!pathReadsDisabled && statfs(root, &fs) == 0)
        reader->useMountStatus = strcmp(fs.f_fstypename, "apfs") == 0;
    reader->builder.batch.directoryRows = reader->directoryRows;
    return reader;
}

void SHDirectoryReaderSetCancellation(SHDirectoryReader *reader, const SHScanCancellation *state) {
    reader->builder.cancellation = state;
}

void SHDirectoryReaderSetGroup(SHDirectoryReader *reader, SHCalibrationGroup *group) {
    reader->group = group;
}

void SHDirectoryReaderDestroy(SHDirectoryReader *reader) {
    if (!reader) return;
    SHRecordBatchDestroy(&reader->builder.batch);
    free(reader);
}

int SHStreamDirectory(SHDirectoryReader *reader, const char *path, int32_t device, uint64_t inode,
                      SHDirectoryStreamCallback callback, int (*cancelled)(void *), void *context) {
    SHBatchBuilder *builder = &reader->builder;
    SHResetStreamBatch(&builder->batch);
    builder->error = 0;
    builder->delivered = 0;
    builder->deliver = callback;
    builder->cancelled = cancelled;
    builder->context = context;
    SHDirectoryReadOptions options = { .limit = SIZE_MAX, .deviceID = device, .fileID = inode,
                                       .isCancelled = SHStreamCancelled };
    int result = 0;
    const SHParent *parent = SHPreparedParent(reader->group, path, device, inode);
    if (parent) {
        for (size_t i = parent->first; i < parent->end; i++) {
            if (SHStreamCancelled(builder)) { result = ECANCELED; break; }
            SHStreamEntry(&reader->group->entries[i], builder);
        }
        // SHStreamEntry copies the names as well as the attributes. Only
        // this worker can consume this parent's rows.
        const SHEntry *entries = reader->group->entries;
        const SHEntry *last = &entries[parent->end - 1];
        SHDiscardPages(entries[parent->first].name, last->name + last->nameLength + 1);
        SHDiscardPages(entries + parent->first, entries + parent->end);
    } else {
        result = SHReadDirectoryUsingBuffer(path, SHStreamEntry, builder, &options, reader->buffer, reader->useMountStatus);
    }
    if (builder->error) result = builder->error;
    if (!result) {
        const SHRecordBatch *finalBatch = builder->batch.count || !builder->delivered ? &builder->batch : NULL;
        callback(finalBatch, 1, context);
    }
    return result;
}

int SHReadDirectoryBatch(const char *path, SHRecordBatchCallback callback, void *context) {
    SHBatchBuilder builder;
    memset(&builder, 0, sizeof(builder));
    int result = SHReadDirectory(path, SHBatchAppendEntry, &builder);
    if (builder.error != 0) result = builder.error;
    if (result == 0) callback(&builder.batch, context);
    SHRecordBatchDestroy(&builder.batch);
    return result;
}

void SHRecordBatchDestroy(SHRecordBatch *batch) {
    if (!batch) return;
    free(batch->records);
    free(batch->names);
    batch->records = NULL;
    batch->names = NULL;
    batch->count = 0;
    batch->namesCount = 0;
    batch->directoryRows = NULL;
    batch->directoryCount = 0;
}

#if defined(__arm64__)
#include <arm_neon.h>
#endif

static uint32_t SHNameOffset(SHPackedNameOffsets offsets, uint32_t row) {
    const uint8_t *bytes = offsets.bytes;
    if (!offsets.groups) {
        uint32_t offset;
        memcpy(&offset, bytes + (size_t)row * sizeof(offset), sizeof(offset));
        return offset;
    }
    const SHCompactIntegerGroup *group = offsets.groups + row / SHCompactIntegerGroupSize;
    if (group->width == 0) return (uint32_t)group->minimum;
    const uint8_t *value = bytes + group->offset + (row % SHCompactIntegerGroupSize) * group->width;
    switch (group->width) {
    case 1: return (uint32_t)(group->minimum + *value);
    case 2: {
        uint16_t relative;
        memcpy(&relative, value, sizeof(relative));
        return (uint32_t)(group->minimum + relative);
    }
    case 4: {
        uint32_t relative;
        memcpy(&relative, value, sizeof(relative));
        return (uint32_t)(group->minimum + relative);
    }
    default: {
        uint64_t absolute;
        memcpy(&absolute, value, sizeof(absolute));
        return (uint32_t)absolute;
    }
    }
}

static uint8_t SHASCIILower(uint8_t byte) {
    return byte >= 'A' && byte <= 'Z' ? byte + ('a' - 'A') : byte;
}

// The query has already been folded. OR-ing bit 5 admits exactly the two
// ASCII cases for a letter. Punctuation and digits require an exact match.
static uint8_t SHCaseMask(uint8_t lower) {
    return lower >= 'a' && lower <= 'z' ? 32 : 0;
}

size_t SHMatchPackedNames(const uint8_t *names, SHPackedNameOffsets offsets, size_t endByte,
                          uint32_t firstRow, uint32_t endRow, const uint8_t *lowerQuery,
                          size_t queryLength, uint32_t *output) {
    if (!queryLength || firstRow >= endRow) return 0;
    size_t position = SHNameOffset(offsets, firstRow);
    if (position > endByte || queryLength > endByte - position) return 0;
    const size_t last = endByte - queryLength;
    const uint8_t head = lowerQuery[0], tail = lowerQuery[queryLength - 1];
    const uint8_t headMask = SHCaseMask(head), tailMask = SHCaseMask(tail);
    uint32_t row = firstRow;
    size_t matches = 0;
    while (position <= last) {
#if defined(__arm64__)
        if (last - position >= 15) {
            uint8x16_t heads = vorrq_u8(vld1q_u8(names + position), vdupq_n_u8(headMask));
            uint8x16_t tails = vorrq_u8(vld1q_u8(names + position + queryLength - 1), vdupq_n_u8(tailMask));
            uint8x16_t possible = vandq_u8(vceqq_u8(heads, vdupq_n_u8(head)), vceqq_u8(tails, vdupq_n_u8(tail)));
            if (vmaxvq_u8(possible) == 0) {
                position += 16;
                continue;
            }
        }
#endif
        if ((names[position] | headMask) != head || (names[position + queryLength - 1] | tailMask) != tail) {
            position++;
            continue;
        }
        size_t length = 1;
        while (length < queryLength && SHASCIILower(names[position + length]) == lowerQuery[length]) length++;
        if (length != queryLength) {
            position++;
            continue;
        }
        // Search the bytes first. Resolve a row only on a complete byte
        // match, rejecting substrings that straddle two names.
        while (row + 1 < endRow && SHNameOffset(offsets, row + 1) <= position) row++;
        size_t rowEnd = row + 1 < endRow ? SHNameOffset(offsets, row + 1) : endByte;
        if (queryLength <= rowEnd - position) {
            output[matches++] = row++;
            position = rowEnd;
        } else {
            position++;
        }
    }
    return matches;
}

static size_t SHMatchNameSubsequences(const uint8_t *names, SHPackedNameOffsets offsets, size_t endByte,
                                      uint32_t firstRow, uint32_t endRow, const uint8_t *lowerQuery,
                                      size_t queryLength, uint32_t *output) {
    size_t start = SHNameOffset(offsets, firstRow);
    size_t matches = 0;
    for (uint32_t row = firstRow; row < endRow; row++) {
        const size_t end = row + 1 < endRow ? SHNameOffset(offsets, row + 1) : endByte;
        size_t queryIndex = 0;
        for (size_t cursor = start; cursor < end; cursor++) {
            if (queryLength - queryIndex > end - cursor) break;
            if (SHASCIILower(names[cursor]) != lowerQuery[queryIndex]) continue;
            if (++queryIndex == queryLength) {
                output[matches++] = row;
                break;
            }
        }
        start = end;
    }
    return matches;
}

size_t SHMatchPackedNameSubsequences(const uint8_t *names, SHPackedNameOffsets offsets, size_t endByte,
                                    uint32_t firstRow, uint32_t endRow, const uint8_t *lowerQuery,
                                    size_t queryLength, uint32_t *output) {
    if (!queryLength || firstRow >= endRow) return 0;
    if (!offsets.groups) {
        return SHMatchNameSubsequences(names, offsets, endByte, firstRow, endRow, lowerQuery, queryLength, output);
    }

    // Fuzzy matching visits every name. Expand a single offset group on
    // the stack to keep its inner loop on contiguous offsets.
    uint32_t expanded[SHCompactIntegerGroupSize];
    const SHPackedNameOffsets flat = { .bytes = expanded, .groups = NULL };
    size_t matches = 0;
    for (uint32_t row = firstRow; row < endRow;) {
        const uint32_t withinGroup = row % SHCompactIntegerGroupSize;
        const uint32_t inGroup = SHCompactIntegerGroupSize - withinGroup;
        const uint32_t count = endRow - row < inGroup ? endRow - row : inGroup;
        const SHCompactIntegerGroup *group = offsets.groups + row / SHCompactIntegerGroupSize;
        if (group->width == sizeof(uint16_t)) {
            const uint8_t *source = (const uint8_t *)offsets.bytes + group->offset + withinGroup * sizeof(uint16_t);
            for (uint32_t i = 0; i < count; i++) {
                uint16_t relative;
                memcpy(&relative, source + i * sizeof(relative), sizeof(relative));
                expanded[i] = (uint32_t)group->minimum + relative;
            }
        } else {
            for (uint32_t i = 0; i < count; i++) expanded[i] = SHNameOffset(offsets, row + i);
        }
        const uint32_t next = row + count;
        const size_t end = next < endRow ? SHNameOffset(offsets, next) : endByte;
        size_t found = SHMatchNameSubsequences(names, flat, end, 0, count, lowerQuery, queryLength, output + matches);
        for (size_t i = 0; i < found; i++) output[matches + i] += row;
        matches += found;
        row = next;
    }
    return matches;
}

// Return owners of non-ASCII bytes once each. The caller still uses
// Foundation to verify Unicode matches, including canonical equivalents.
size_t SHNonASCIIPackedNames(const uint8_t *names, SHPackedNameOffsets offsets, size_t endByte,
                             uint32_t firstRow, uint32_t endRow, uint32_t *output) {
    if (firstRow >= endRow) return 0;
    size_t position = SHNameOffset(offsets, firstRow);
    uint32_t row = firstRow;
    size_t matches = 0;
    while (position < endByte) {
#if defined(__arm64__)
        if (endByte - position >= 16 && vmaxvq_u8(vld1q_u8(names + position)) < 128) {
            position += 16;
            continue;
        }
#endif
        if (names[position] < 128) {
            position++;
            continue;
        }
        while (row + 1 < endRow && SHNameOffset(offsets, row + 1) <= position) row++;
        output[matches++] = row++;
        position = row < endRow ? SHNameOffset(offsets, row) : endByte;
    }
    return matches;
}

// Daily service: resolve only on the startup filesystem. No caller-supplied
// pathname, filenames or file contents cross the privileged interface.
#include <sys/fsgetpath.h>
#include <dirent.h>
#include <time.h>

int SHStartupDirectory(uint64_t inode, char *path, size_t capacity) {
    struct statfs fs;
    struct stat root, st;
    if (inode <= 2 || !path || capacity < PATH_MAX) return EINVAL;
    if (stat("/", &root) || statfs("/", &fs)) return errno;
    if (fsgetpath(path, capacity, &fs.f_fsid, inode) < 0) return errno;
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
    if (fd < 0) return errno;
    int error = fstat(fd, &st) ? errno : 0;
    close(fd);
    if (error) return error;
    if (st.st_dev != root.st_dev || st.st_ino != inode || !S_ISDIR(st.st_mode)) return ESTALE;
    if (st.st_flags & SF_DATALESS) return EPERM;
    return 0;
}

static void SHMissing(SHPartialTotals *t, uint64_t parent, const char *name) {
    // Order-independent coverage signature, kept inside the service.
    uint64_t h = parent ^ UINT64_C(14695981039346656037);
    for (; *name; name++) h = (h ^ (unsigned char)*name) * UINT64_C(1099511628211);
    t->missing++;
    t->signature += h;
}

static int SHWalkTotals(int fd, dev_t device, ino_t inode, unsigned depth,
                        uint64_t deadline, SHPartialTotals *t, SHMeasuredEntry observe, void *context) {
    struct stat identity;
    if (fstat(fd, &identity)) { int e = errno; close(fd); return e; }
    if (identity.st_dev != device || identity.st_ino != inode ||
        (identity.st_flags & SF_DATALESS)) { close(fd); return ESTALE; }
    DIR *dir = fdopendir(fd);
    if (!dir) { int e = errno; close(fd); return e; }
    int result = 0;
    for (;;) {
        if (clock_gettime_nsec_np(CLOCK_MONOTONIC) >= deadline) { result = ETIMEDOUT; break; }
        errno = 0;
        struct dirent *de = readdir(dir);
        if (!de) { result = errno; break; }
        const char *name = de->d_name;
        if (!strcmp(name, ".") || !strcmp(name, "..")) continue;
        struct stat entry;
        if (fstatat(fd, name, &entry, AT_SYMLINK_NOFOLLOW)) {
            if (errno != ENOENT) SHMissing(t, inode, name);
            continue;
        }
        if (entry.st_dev != device || (entry.st_flags & SF_FIRMLINK)) {
            SHMissing(t, inode, name);
        } else if (S_ISREG(entry.st_mode)) {
            if (entry.st_blocks < 0 || entry.st_blocks > (INT64_MAX - t->bytes) / 512 ||
                t->files == INT64_MAX) { result = EOVERFLOW; break; }
            t->bytes += entry.st_blocks * 512;
            t->files++;
            if (observe) observe(context, inode, name, entry.st_ino, entry.st_blocks * 512, entry.st_nlink, 0);
        } else if (S_ISDIR(entry.st_mode)) {
            if (depth >= 80 || (entry.st_flags & SF_DATALESS)) {
                SHMissing(t, inode, name);
                continue;
            }
            if (observe) observe(context, inode, name, entry.st_ino, 0, 0, 1);
            int sub = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            int error = sub < 0 ? errno : SHWalkTotals(sub, device, entry.st_ino, depth + 1, deadline, t, observe, context);
            if (error == EMFILE || error == ENFILE || error == ETIMEDOUT || error == EOVERFLOW) {
                result = error;
                break;
            }
            if (error && error != ENOENT) SHMissing(t, inode, name);
        }
    }
    closedir(dir);
    return result;
}

int SHMeasureIndexed(const char *path, uint64_t inode, SHPartialTotals *totals,
                     SHMeasuredEntry observe, void *context, uint64_t deadline) {
    struct stat root;
    if (stat("/", &root)) return errno;
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
    if (fd < 0) return errno;
    *totals = (SHPartialTotals){0};
    return SHWalkTotals(fd, root.st_dev, inode, 0, deadline, totals, observe, context);
}

int SHMeasureTotals(const char *path, uint64_t inode, SHPartialTotals *totals) {
    return SHMeasureIndexed(path, inode, totals, NULL, NULL,
                            clock_gettime_nsec_np(CLOCK_MONOTONIC) + UINT64_C(15000000000));
}

// A file event is a hint, never a pathname to open directly. Pin each directory
// relative to the previously verified descriptor. Never open the leaf itself.
int SHReadMeasuredFile(const char *root, uint64_t inode, const char *relative,
                       const uint64_t *ancestors, size_t count, SHFileReading *reading) {
    char components[PATH_MAX];
    if (!relative || !*relative || *relative == '/' ||
        strlcpy(components, relative, sizeof(components)) >= sizeof(components)) return EINVAL;
    struct stat startup, dir, entry;
    if (stat("/", &startup)) return errno;
    int fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
    if (fd < 0) return errno;
    int result = 0;
    char *tail = components;
    for (unsigned depth = 0; ; depth++) {
        if (fstat(fd, &dir)) { result = errno; break; }
        if (dir.st_dev != startup.st_dev || dir.st_ino != inode || (dir.st_flags & SF_DATALESS)) {
            result = ESTALE;
            break;
        }
        char *name = strsep(&tail, "/");
        if (!*name || !strcmp(name, ".") || !strcmp(name, "..")) { result = EINVAL; break; }
        if ((!tail && depth != count) || (tail && (!ancestors || depth >= count))) {
            result = ESTALE;
            break;
        }
        if (fstatat(fd, name, &entry, AT_SYMLINK_NOFOLLOW)) {
            result = errno;
            if (!tail && result == ENOENT) {
                *reading = (SHFileReading){.parent = inode};
                result = 0;
            }
            break;
        }
        if (entry.st_dev != startup.st_dev || (entry.st_flags & SF_FIRMLINK)) { result = EXDEV; break; }
        if (!tail) {
            if (!S_ISREG(entry.st_mode) || entry.st_nlink != 1 || !entry.st_ino) { result = EFTYPE; break; }
            if (entry.st_blocks < 0 || entry.st_blocks > INT64_MAX / 512) { result = EOVERFLOW; break; }
            *reading = (SHFileReading){.parent = inode, .inode = entry.st_ino, .bytes = entry.st_blocks * 512};
            break;
        }
        if (entry.st_ino != ancestors[depth]) { result = ESTALE; break; }
        if (depth >= 80 || !S_ISDIR(entry.st_mode) || (entry.st_flags & SF_DATALESS)) {
            result = EINVAL;
            break;
        }
        int next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (next < 0) { result = errno; break; }
        close(fd);
        fd = next;
        inode = entry.st_ino;
    }
    close(fd);
    return result;
}
