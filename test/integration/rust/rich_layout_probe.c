/* C-vs-Rust ABI layout probe for rich.idl. */
#include "rich.h"
#include <stddef.h>
#include <stdint.h>

typedef struct RichLayoutMetrics {
    size_t sz_config;
    size_t off_config_name;
    size_t off_config_threads;
    size_t off_config_run_mode;
    size_t off_config_token;

    size_t sz_extra;
    size_t off_extra_present;
    size_t off_extra_ch;
    size_t off_extra_wch;
    size_t off_extra_wmsg;
    size_t off_extra_matrix;
    size_t off_extra_nested_mat;
    size_t off_extra_raw4;
    size_t off_extra_perm_flags;
    size_t off_extra_opt_num;

    size_t sz_listener;
    size_t off_listener_data;
    size_t off_listener_on_longs;
    size_t off_listener_release;
    size_t off_listener_identity;
    size_t off_listener_retain;
} RichLayoutMetrics;

void rich_probe_c_layout(RichLayoutMetrics *out) {
    out->sz_config = sizeof(Rich_Config);
    out->off_config_name = offsetof(Rich_Config, name);
    out->off_config_threads = offsetof(Rich_Config, threads);
    out->off_config_run_mode = offsetof(Rich_Config, run_mode);
    out->off_config_token = offsetof(Rich_Config, token);

    out->sz_extra = sizeof(Rich_Extra);
    out->off_extra_present = offsetof(Rich_Extra, _present);
    out->off_extra_ch = offsetof(Rich_Extra, ch);
    out->off_extra_wch = offsetof(Rich_Extra, wch);
    out->off_extra_wmsg = offsetof(Rich_Extra, wmsg);
    out->off_extra_matrix = offsetof(Rich_Extra, matrix);
    out->off_extra_nested_mat = offsetof(Rich_Extra, nested_mat);
    out->off_extra_raw4 = offsetof(Rich_Extra, raw4);
    out->off_extra_perm_flags = offsetof(Rich_Extra, perm_flags);
    out->off_extra_opt_num = offsetof(Rich_Extra, opt_num);

    out->sz_listener = sizeof(Rich_DataListener);
    out->off_listener_data = offsetof(Rich_DataListener, listener_data);
    out->off_listener_on_longs = offsetof(Rich_DataListener, on_longs);
    out->off_listener_release = offsetof(Rich_DataListener, release_listener_data);
    out->off_listener_identity = offsetof(Rich_DataListener, listener_identity);
    out->off_listener_retain = offsetof(Rich_DataListener, retain_listener_data);
}
