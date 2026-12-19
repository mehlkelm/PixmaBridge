//
//  Gutenprint.h
//  Gutenprint
//
//  A narrow C interface to the vendored Gutenprint engine: page rasters in,
//  printer command stream out.
//

#ifndef GUTENPRINT_FRAMEWORK_H
#define GUTENPRINT_FRAMEWORK_H

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Returns the full-width raster row, or NULL to abort the page.
typedef const unsigned char * _Nullable (* GPRowProvider)(void * _Nullable context, int row);
/// Receives printer data.
typedef void (* GPOutput)(void * _Nullable context, const char * _Nonnull bytes, size_t count);
/// Receives the engine's diagnostics.
typedef void (* GPMessage)(void * _Nullable context, const char * _Nonnull text);

typedef struct {
    /// Gutenprint driver name, e.g. "bjc-MX880-series".
    const char * _Nonnull driver;
    /// Gutenprint names; NULL keeps the driver's default.
    const char * _Nullable pageSize;
    const char * _Nullable mediaType;
    const char * _Nullable inputSlot;
    const char * _Nullable resolution;
    const char * _Nullable duplex;
    /// Rows hold sRGB (3 bytes per pixel) when set, else gray with 255 = white (1 byte).
    bool color;
    /// The raster covers the whole sheet at this resolution.
    int dpi;
    int rasterWidth;
    int rasterHeight;
    /// Zero-based page index within the job.
    int pageNumber;
} GPPage;

/// Page size and printable area in points, origin at the top left.
typedef struct {
    double width;
    double height;
    double left;
    double top;
    double right;
    double bottom;
} GPGeometry;

typedef struct GPJob GPJob;

/// Loads the engine; `dataPath` is the folder holding its XML data. Call once.
bool GPInitialize(const char * _Nonnull dataPath);

GPJob * _Nullable GPJobCreate(GPOutput _Nonnull output, GPMessage _Nullable message, void * _Nullable context);
bool GPJobPrintPage(GPJob * _Nonnull job, const GPPage * _Nonnull page, GPRowProvider _Nonnull rows);
/// Writes the end of the job and releases it.
void GPJobFinish(GPJob * _Nonnull job);

bool GPGetGeometry(const char * _Nonnull driver, const char * _Nonnull pageSize, GPGeometry * _Nonnull geometry);

/// One line per option: `Name=default|choice|choice...`. The caller frees the result.
char * _Nullable GPCopyOptions(const char * _Nonnull driver);

#ifdef __cplusplus
}
#endif

#endif
