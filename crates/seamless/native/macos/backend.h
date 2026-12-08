#pragma once
#include <stddef.h>
#include <stdint.h>
// status 0 = ok, 1 = not found, 2 = permission denied, 3 = unsupported, 4 = failed.
typedef struct {
    int32_t status;
    uint32_t width, height, stride;
    void *bytes;
    size_t length;
} RdMacResult;

RdMacResult rd_mac_window(int32_t op, uint32_t window, int32_t pid, int64_t a, int64_t b,
                          const char *bundle);
RdMacResult rd_mac_capture_frame(uint32_t window, int32_t pid, void **handle);
int32_t rd_mac_capture_stop(void *handle);
void rd_mac_free(void *bytes);

RdMacResult rd_mac_background(uint32_t window,int32_t pid,int32_t x,int32_t y,const char *json,
                              void *previous,void **selected_field);
RdMacResult rd_mac_key(uint32_t window,int32_t pid,const char *json,void *selected_field);
void rd_mac_release_field(void *field);
RdMacResult rd_mac_window_input(uint32_t window, int32_t pid, const char *json);
