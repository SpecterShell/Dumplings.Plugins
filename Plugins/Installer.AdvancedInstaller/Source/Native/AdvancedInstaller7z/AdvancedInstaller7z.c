/* SPDX-License-Identifier: GPL-2.0-or-later */
#include <stdlib.h>
#include "7z.h"
#include "7zCrc.h"
#include "7zFile.h"

enum { Encrypted = 100, EntryLimit = 101, MaxEntries = 200000 };
#define AES_METHOD 0x06F10701
#define METADATA_BUDGET ((size_t)64 << 20)
#define DECODE_BUDGET ((size_t)512 << 20)

static int HasAes(const CSzFolder *folder)
{
  UInt32 i;
  for (i = 0; i < folder->NumCoders; ++i)
    if (folder->Coders[i].MethodID == AES_METHOD) return 1;
  return 0;
}

/* Preserve a typed AES result when the SDK encounters an encoded header.
 * Interpose only in the folder decoder; the archive catalog still reads
 * data-folder descriptors without decoding them or asking for a password. */
static SRes ReadDecoderFolder(CSzFolder *folder, CSzData *data)
{
  SRes result = SzGetNextFolderItem(folder, data);
  return result == SZ_OK && HasAes(folder) ? Encrypted : result;
}

#define SzGetNextFolderItem ReadDecoderFolder
#include "7zDec.c"
#undef SzGetNextFolderItem

typedef union { size_t size; Byte alignment[MEMORY_ALLOCATION_ALIGNMENT]; } Allocation;
typedef struct {
  ISzAlloc api;
  size_t live;
  size_t limit;
} Budget;

static void *Allocate(ISzAllocPtr api, size_t size)
{
  Budget *budget = (Budget *)api;
  Allocation *allocation;
  if (!size || size > budget->limit - budget->live) return NULL;
  allocation = (Allocation *)malloc(sizeof(Allocation) + size);
  if (!allocation) return NULL;
  allocation->size = size;
  budget->live += size;
  return allocation + 1;
}

static void Release(ISzAllocPtr api, void *memory)
{
  Budget *budget = (Budget *)api;
  Allocation *allocation;
  if (!memory) return;
  allocation = (Allocation *)memory - 1;
  budget->live -= allocation->size;
  free(allocation);
}

typedef struct {
  CSzArEx metadata;
  CFileInStream file;
  CLookToRead2 reader;
  Budget budget;
  UInt32 blockIndex;
  Byte *block;
  size_t blockSize;
  Byte *encryptedFolders;
  Byte input[65536];
} Archive;

static INIT_ONCE crcOnce = INIT_ONCE_STATIC_INIT;

static BOOL CALLBACK InitializeCrc(PINIT_ONCE once, PVOID parameter, PVOID *context)
{
  (void)once; (void)parameter; (void)context;
  CrcGenerateTable();
  return TRUE;
}

void Dump7zClose(Archive *archive)
{
  if (!archive) return;
  Release(&archive->budget.api, archive->block);
  Release(&archive->budget.api, archive->encryptedFolders);
  SzArEx_Free(&archive->metadata, &archive->budget.api);
  File_Close(&archive->file.file);
  free(archive);
}

int Dump7zOpen(const WCHAR *path, Archive **output)
{
  Archive *archive;
  SRes result;
  UInt32 i;
  *output = NULL;
  if (!InitOnceExecuteOnce(&crcOnce, InitializeCrc, NULL, NULL)) return SZ_ERROR_FAIL;
  archive = (Archive *)calloc(1, sizeof(Archive));
  if (!archive) return SZ_ERROR_MEM;
  archive->budget.api.Alloc = Allocate;
  archive->budget.api.Free = Release;
  archive->budget.limit = METADATA_BUDGET;
  archive->blockIndex = (UInt32)-1;
  File_Construct(&archive->file.file);
  SzArEx_Init(&archive->metadata);
  if (InFile_OpenW(&archive->file.file, path) != 0) {
    Dump7zClose(archive);
    return SZ_ERROR_READ;
  }
  FileInStream_CreateVTable(&archive->file);
  LookToRead2_CreateVTable(&archive->reader, 0);
  archive->reader.realStream = &archive->file.vt;
  archive->reader.buf = archive->input;
  archive->reader.bufSize = sizeof(archive->input);
  LookToRead2_INIT(&archive->reader)

  result = SzArEx_Open(&archive->metadata, &archive->reader.vt, &archive->budget.api, &archive->budget.api);
  if (result == SZ_OK && archive->metadata.NumFiles > MaxEntries) result = EntryLimit;
  if (result == SZ_OK && archive->metadata.db.NumFolders != 0) {
    const CSzAr *db = &archive->metadata.db;
    archive->encryptedFolders = (Byte *)Allocate(&archive->budget.api, db->NumFolders);
    if (!archive->encryptedFolders) result = SZ_ERROR_MEM;
    for (i = 0; result == SZ_OK && i < db->NumFolders; ++i) {
      CSzFolder folder;
      CSzData descriptor;
      descriptor.Data = db->CodersData + db->FoCodersOffsets[i];
      descriptor.Size = db->FoCodersOffsets[i + 1] - db->FoCodersOffsets[i];
      result = SzGetNextFolderItem(&folder, &descriptor);
      if (result == SZ_OK) archive->encryptedFolders[i] = (Byte)HasAes(&folder);
    }
  }
  if (result != SZ_OK) {
    Dump7zClose(archive);
    return result;
  }
  archive->budget.limit = DECODE_BUDGET;
  *output = archive;
  return SZ_OK;
}

UInt32 Dump7zCount(const Archive *archive) { return archive->metadata.NumFiles; }

/* Flags: 1 directory, 2 encrypted data, 4 link or other nonregular entry. */
int Dump7zEntry(const Archive *archive, UInt32 index, UInt64 *size, UInt32 *flags, UInt32 *nameLength)
{
  const CSzArEx *metadata = &archive->metadata;
  UInt32 folder, attributes, mode;
  size_t length;
  if (index >= metadata->NumFiles) return SZ_ERROR_PARAM;
  length = SzArEx_GetFileNameUtf16(metadata, index, NULL);
  if (!length || length > 32768) return SZ_ERROR_ARCHIVE;
  folder = metadata->FileToFolder[index];
  if (folder != (UInt32)-1 && folder >= metadata->db.NumFolders) return SZ_ERROR_ARCHIVE;
  *size = SzArEx_GetFileSize(metadata, index);
  *nameLength = (UInt32)length;
  *flags = SzArEx_IsDir(metadata, index) ? 1 : 0;
  if (folder != (UInt32)-1 && archive->encryptedFolders[folder]) *flags |= 2;
  if (SzBitWithVals_Check(&metadata->Attribs, index)) {
    attributes = metadata->Attribs.Vals[index];
    mode = (attributes >> 16) & 0xF000;
    if ((attributes & FILE_ATTRIBUTE_REPARSE_POINT) || (mode && mode != 0x8000 && mode != 0x4000)) *flags |= 4;
  }
  return SZ_OK;
}

void Dump7zName(const Archive *archive, UInt32 index, UInt16 *name)
{
  SzArEx_GetFileNameUtf16(&archive->metadata, index, name);
}

int Dump7zDecode(Archive *archive, UInt32 index, const Byte **bytes, size_t *size)
{
  size_t offset;
  SRes result;
  if (index >= archive->metadata.NumFiles || SzArEx_IsDir(&archive->metadata, index)) return SZ_ERROR_PARAM;
  result = SzArEx_Extract(&archive->metadata, &archive->reader.vt, index, &archive->blockIndex,
      &archive->block, &archive->blockSize, &offset, size, &archive->budget.api, &archive->budget.api);
  if (result == SZ_OK && (*size != SzArEx_GetFileSize(&archive->metadata, index) ||
      offset > archive->blockSize || *size > archive->blockSize - offset)) result = SZ_ERROR_DATA;
  if (result != SZ_OK) {
    /* The SDK may leave its solid cache allocated when decoding or CRC fails. */
    Release(&archive->budget.api, archive->block);
    archive->block = NULL;
    archive->blockSize = 0;
    archive->blockIndex = (UInt32)-1;
    return result;
  }
  *bytes = *size ? archive->block + offset : NULL;
  return SZ_OK;
}
