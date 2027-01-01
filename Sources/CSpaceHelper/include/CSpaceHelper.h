#ifndef CSPACEHELPER_H
#define CSPACEHELPER_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    const char *name;
    uint32_t nameLength;
    uint64_t fileID;
    uint64_t logicalSize;
    uint64_t allocatedSize;
    uint64_t dataAllocatedSize;
    uint64_t cloneID;
    uint64_t physicalDeviceID;
    uint64_t extendedFlags;
    int64_t modificationSeconds;
    int64_t modificationNanoseconds;
    int32_t deviceID;
    uint32_t objectType;
    uint32_t linkCount;
    uint32_t flags;
    uint32_t returnedFileAttributes;
    uint32_t cloneReferenceCount;
    uint32_t error;
} SHEntry;

typedef struct {
    uint32_t nameOffset;
    uint32_t nameLength;
    uint64_t fileID;
    uint64_t logicalSize;
    uint64_t allocatedSize;
    uint64_t dataAllocatedSize;
    uint64_t cloneID;
    uint64_t physicalDeviceID;
    uint64_t extendedFlags;
    int64_t modificationSeconds;
    int64_t modificationNanoseconds;
    int32_t deviceID;
    uint32_t objectType;
    uint32_t linkCount;
    uint32_t flags;
    uint32_t cloneReferenceCount;
    uint32_t error;
} SHRecord;

typedef struct {
    SHRecord *records;
    size_t count;
    uint8_t *names;
    size_t namesCount;
    // In streamed batches, ascending indexes of directory records. This
    // storage belongs to the reader and is borrowed for the callback.
    uint16_t *directoryRows;
    size_t directoryCount;
} SHRecordBatch;

typedef void (*SHRecordBatchCallback)(const SHRecordBatch *batch, void *context);

int SHReadDirectoryBatch(const char *path, SHRecordBatchCallback callback, void *context);
typedef struct SHDirectoryReader SHDirectoryReader;
typedef struct {
    uint32_t cancelled;
} SHScanCancellation;
int SHIsScanCancelled(const SHScanCancellation *state);
void SHCancelScan(SHScanCancellation *state);
SHDirectoryReader *SHDirectoryReaderCreate(const char *root);
// The state must outlive the reader's streaming calls.
void SHDirectoryReaderSetCancellation(SHDirectoryReader *reader, const SHScanCancellation *state);
void SHDirectoryReaderDestroy(SHDirectoryReader *reader);

// Single-use. Destroy on any failure. Only lend a fully read group to
// readers, and keep it and its cancellation state alive through the scan.
typedef struct SHCalibrationGroup SHCalibrationGroup;
SHCalibrationGroup *SHCalibrationGroupCreate(const SHScanCancellation *cancel);
void SHCalibrationGroupDestroy(SHCalibrationGroup *g);
int SHCalibrationGroupAdd(SHCalibrationGroup *g, const char *path, int32_t device, uint64_t inode);
int SHCalibrationGroupRead(SHCalibrationGroup *g, size_t workers);
void SHDirectoryReaderSetGroup(SHDirectoryReader *reader, SHCalibrationGroup *group);
// Query by insertion order only after the workers have joined.
int SHCalibrationGroupRelisted(const SHCalibrationGroup *g, size_t index);
// A worker owns its reader and each batch is borrowed for the callback.
// A successful listing delivers one final callback. Its batch can be NULL
// when a previous chunk ended exactly at the last record.
typedef void (*SHDirectoryStreamCallback)(const SHRecordBatch *batch, int finalChunk, void *context);
int SHStreamDirectory(SHDirectoryReader *reader, const char *path, int32_t device, uint64_t inode,
                      SHDirectoryStreamCallback callback, int (*cancelled)(void *), void *context);
void SHRecordBatchDestroy(SHRecordBatch *batch);

typedef void (*SHEntryCallback)(const SHEntry *entry, void *context);

// Compact integer storage shared with the snapshot reader.
enum { SHCompactIntegerGroupSize = 256 };
typedef struct {
    size_t offset;
    uint64_t minimum;
    size_t width;
} SHCompactIntegerGroup;

typedef struct {
    const void *bytes;
    // NULL for a flat UInt32 offset column.
    const SHCompactIntegerGroup *groups;
} SHPackedNameOffsets;

// Offsets may be unaligned. Output has room for endRow - firstRow IDs.
size_t SHMatchPackedNames(const uint8_t *names, SHPackedNameOffsets offsets, size_t endByte,
                          uint32_t firstRow, uint32_t endRow, const uint8_t *lowerQuery,
                          size_t queryLength, uint32_t *output);
size_t SHMatchPackedNameSubsequences(const uint8_t *names, SHPackedNameOffsets offsets, size_t endByte,
                                    uint32_t firstRow, uint32_t endRow, const uint8_t *lowerQuery,
                                    size_t queryLength, uint32_t *output);

size_t SHNonASCIIPackedNames(const uint8_t *names, SHPackedNameOffsets offsets, size_t endByte,
                             uint32_t firstRow, uint32_t endRow, uint32_t *output);

typedef struct {
    size_t limit;
    int32_t deviceID;
    uint64_t fileID;
    int (*isCancelled)(void *context);
} SHDirectoryReadOptions;

// An incomplete listing returns an error; callers must discard its entries.
int SHReadDirectoryWithOptions(const char *path, SHEntryCallback callback, void *context,
                               const SHDirectoryReadOptions *options);
int SHReadDirectory(const char *path, SHEntryCallback callback, void *context);
// Set once before starting any worker in the restricted daemon.
typedef struct {
    int64_t bytes, files;
    uint64_t missing, signature;
} SHPartialTotals;
int SHStartupDirectory(uint64_t inode, char *path, size_t capacity);
int SHMeasureTotals(const char *path, uint64_t inode, SHPartialTotals *totals);
// Optional process-local observer. The name is valid only during the callback.
typedef void (*SHMeasuredEntry)(void *context, uint64_t parent, const char *name,
                               uint64_t inode, int64_t bytes, uint64_t links, int directory);
int SHMeasureIndexed(const char *path, uint64_t inode, SHPartialTotals *totals,
                     SHMeasuredEntry observe, void *context, uint64_t deadline);
typedef struct {
    uint64_t parent, inode;
    int64_t bytes;
} SHFileReading;
// An absent leaf has inode zero. Missing parents and ambiguous objects are errors.
int SHReadMeasuredFile(const char *root, uint64_t inode, const char *relative,
                       const uint64_t *ancestors, size_t count, SHFileReading *reading);
void SHDisablePathReads(void);
int SHHasNoExtendedACL(int fd);
int SHReadMetadata(const char *path, SHEntry *entry);
// Read one regular child relative to the directory being inspected. A missing
// attribute or a changed identity must not be taken as an unchanged file.
int SHInspectFile(int directory, const char *name, SHEntry *entry);
/// Writes the 16 bytes of the UUID of the volume that holds `path`.
int SHReadVolumeUUID(const char *path, uint8_t *uuid);
int SHReadPrivateAllocation(const char *path, int32_t expectedDevice, uint64_t expectedInode,
                            uint64_t *allocated, uint64_t *privateBytes, uint32_t *links);

#ifdef __cplusplus
}
#endif

#endif
