// Declarations for the parts of macOS's own libarchive that SIDCatalog uses.
// The SDK ships the library to link against (libarchive.tbd) but not its
// headers. These signatures are libarchive's stable public C API.

#ifndef SIDPLAYER_CLIBARCHIVE_SHIM_H
#define SIDPLAYER_CLIBARCHIVE_SHIM_H

#include <stddef.h>
#include <sys/types.h>

struct archive;
struct archive_entry;

#define ARCHIVE_EOF    1
#define ARCHIVE_OK     0
#define ARCHIVE_WARN (-20)

struct archive *archive_read_new(void);
int archive_read_support_format_7zip(struct archive *);
int archive_read_open_filename(struct archive *, const char *filename, size_t block_size);
int archive_read_next_header(struct archive *, struct archive_entry **);
ssize_t archive_read_data(struct archive *, void *buffer, size_t size);
int archive_read_free(struct archive *);
const char *archive_error_string(struct archive *);

const char *archive_entry_pathname_utf8(struct archive_entry *);
mode_t archive_entry_filetype(struct archive_entry *);

#endif
