//
//  Engine.c
//  Gutenprint
//
//  Drives libgutenprint the way its own CUPS filter does: one stp_vars_t per page,
//  the raster cropped to the printable area, the command stream handed to a callback.
//

#include "config.h"
#include "Gutenprint.h"

#include <gutenprint/gutenprint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct GPJob {
    GPOutput output;
    GPMessage message;
    void *context;
    stp_vars_t *lastPage;
    stp_image_t image;
    bool started;

    GPRowProvider rows;
    int channels;
    int left;
    int top;
    int width;
    int height;
    int rasterWidth;
    int rasterHeight;
};

static void write_output(void *data, const char *buffer, size_t bytes) {
    GPJob *job = data;
    job->output(job->context, buffer, bytes);
}

static void write_message(void *data, const char *buffer, size_t bytes) {
    GPJob *job = data;
    if (!job->message || bytes == 0) return;
    char *text = malloc(bytes + 1);
    memcpy(text, buffer, bytes);
    text[bytes] = 0;
    job->message(job->context, text);
    free(text);
}

static void image_init(stp_image_t *image) {}
static void image_reset(stp_image_t *image) {}
static void image_conclude(stp_image_t *image) {}
static int image_width(stp_image_t *image) { return ((GPJob *)image->rep)->width; }
static int image_height(stp_image_t *image) { return ((GPJob *)image->rep)->height; }
static const char *image_appname(stp_image_t *image) { return "PixmaBridge"; }

static stp_image_status_t image_get_row(stp_image_t *image, unsigned char *data, size_t byte_limit, int row) {
    GPJob *job = image->rep;
    size_t count = (size_t)job->width * job->channels;
    if (count > byte_limit) count = byte_limit;
    memset(data, 0xff, count);

    int source = row + job->top;
    if (source < 0 || source >= job->rasterHeight) return STP_IMAGE_STATUS_OK;
    const unsigned char *line = job->rows(job->context, source);
    if (!line) return STP_IMAGE_STATUS_ABORT;

    size_t available = (size_t)(job->rasterWidth - job->left) * job->channels;
    memcpy(data, line + (size_t)job->left * job->channels, count < available ? count : available);
    return STP_IMAGE_STATUS_OK;
}

bool GPInitialize(const char *dataPath) {
    setenv("STP_DATA_PATH", dataPath, 1);
    return stp_init() == 0;
}

static void set_string(stp_vars_t *v, const char *name, const char *value) {
    if (value && stp_check_string_parameter(v, name, STP_PARAMETER_DEFAULTED) != 0) {
        stp_set_string_parameter(v, name, value);
    } else if (value) {
        stp_set_string_parameter(v, name, value);
    }
}

/// Fresh settings for `driver` with the printer's defaults, or NULL for an unknown driver.
static stp_vars_t *make_vars(const char *driver, const stp_printer_t **printer) {
    stp_vars_t *v = stp_vars_create();
    stp_set_driver(v, driver);
    *printer = stp_get_printer(v);
    if (!*printer) {
        stp_vars_destroy(v);
        return NULL;
    }
    stp_set_printer_defaults(v, *printer);
    return v;
}

GPJob *GPJobCreate(GPOutput output, GPMessage message, void *context) {
    GPJob *job = calloc(1, sizeof(GPJob));
    job->output = output;
    job->message = message;
    job->context = context;
    job->image.init = image_init;
    job->image.reset = image_reset;
    job->image.width = image_width;
    job->image.height = image_height;
    job->image.get_row = image_get_row;
    job->image.get_appname = image_appname;
    job->image.conclude = image_conclude;
    job->image.rep = job;
    return job;
}

bool GPJobPrintPage(GPJob *job, const GPPage *page, GPRowProvider rows) {
    const stp_printer_t *printer;
    stp_vars_t *v = make_vars(page->driver, &printer);
    if (!v) return false;

    stp_set_outfunc(v, write_output);
    stp_set_outdata(v, job);
    stp_set_errfunc(v, write_message);
    stp_set_errdata(v, job);

    stp_set_float_parameter(v, "AppGamma", 1.0);
    set_string(v, "PageSize", page->pageSize);
    set_string(v, "MediaType", page->mediaType);
    set_string(v, "InputSlot", page->inputSlot);
    set_string(v, "Resolution", page->resolution);
    set_string(v, "Duplex", page->duplex);
    set_string(v, "ChannelBitDepth", "8");
    set_string(v, "PrintingMode", page->color ? "Color" : "BW");
    set_string(v, "InputImageType", page->color ? "RGB" : "Whitescale");
    set_string(v, "JobMode", "Job");
    stp_set_int_parameter(v, "PageNumber", page->pageNumber);

    stp_dimension_t width, height, left, right, bottom, top;
    stp_get_media_size(v, &width, &height);
    stp_set_page_width(v, width);
    stp_set_page_height(v, height);
    stp_get_imageable_area(v, &left, &right, &bottom, &top);
    stp_set_left(v, left);
    stp_set_top(v, top);
    stp_set_width(v, right - left);
    stp_set_height(v, bottom - top);

    job->rows = rows;
    job->channels = page->color ? 3 : 1;
    job->rasterWidth = page->rasterWidth;
    job->rasterHeight = page->rasterHeight;
    job->left = (int)(page->dpi * left / 72);
    job->top = (int)(page->dpi * top / 72);
    job->width = (int)(page->dpi * (right - left) / 72);
    job->height = (int)(page->dpi * (bottom - top) / 72);

    stp_merge_printvars(v, stp_printer_get_defaults(printer));
    if (!stp_verify(v)) {
        stp_vars_destroy(v);
        return false;
    }
    if (!job->started) {
        stp_start_job(v, &job->image);
        job->started = true;
    }
    bool printed = stp_print(v, &job->image) != 0;

    if (job->lastPage) stp_vars_destroy(job->lastPage);
    job->lastPage = v;
    return printed;
}

void GPJobFinish(GPJob *job) {
    if (job->lastPage) {
        if (job->started) stp_end_job(job->lastPage, &job->image);
        stp_vars_destroy(job->lastPage);
    }
    free(job);
}

bool GPGetGeometry(const char *driver, const char *pageSize, GPGeometry *geometry) {
    const stp_printer_t *printer;
    stp_vars_t *v = make_vars(driver, &printer);
    if (!v) return false;
    stp_set_string_parameter(v, "PageSize", pageSize);

    stp_dimension_t width, height, left, right, bottom, top;
    stp_get_media_size(v, &width, &height);
    stp_set_page_width(v, width);
    stp_set_page_height(v, height);
    stp_get_imageable_area(v, &left, &right, &bottom, &top);
    stp_vars_destroy(v);

    geometry->width = width;
    geometry->height = height;
    geometry->left = left;
    geometry->top = top;
    geometry->right = right;
    geometry->bottom = bottom;
    return width > 0 && height > 0;
}

char *GPCopyOptions(const char *driver) {
    const stp_printer_t *printer;
    stp_vars_t *v = make_vars(driver, &printer);
    if (!v) return NULL;

    size_t capacity = 16384, length = 0;
    char *text = malloc(capacity);
    text[0] = 0;

    stp_parameter_list_t parameters = stp_get_parameter_list(v);
    size_t count = stp_parameter_list_count(parameters);
    for (size_t index = 0; index < count; index++) {
        const stp_parameter_t *parameter = stp_parameter_list_param(parameters, index);
        if (parameter->p_type != STP_PARAMETER_TYPE_STRING_LIST) continue;

        stp_parameter_t description;
        stp_describe_parameter(v, parameter->name, &description);
        if (description.is_active && description.bounds.str) {
            size_t choices = stp_string_list_count(description.bounds.str);
            size_t needed = strlen(parameter->name) + 2 + (description.deflt.str ? strlen(description.deflt.str) : 0);
            for (size_t choice = 0; choice < choices; choice++) {
                needed += strlen(stp_string_list_param(description.bounds.str, choice)->name) + 1;
            }
            if (length + needed + 2 > capacity) {
                capacity = (length + needed + 2) * 2;
                text = realloc(text, capacity);
            }
            length += snprintf(text + length, capacity - length, "%s=%s", parameter->name, description.deflt.str ? description.deflt.str : "");
            for (size_t choice = 0; choice < choices; choice++) {
                length += snprintf(text + length, capacity - length, "|%s", stp_string_list_param(description.bounds.str, choice)->name);
            }
            length += snprintf(text + length, capacity - length, "\n");
        }
        stp_parameter_description_destroy(&description);
    }
    stp_parameter_list_destroy(parameters);
    stp_vars_destroy(v);
    return text;
}
