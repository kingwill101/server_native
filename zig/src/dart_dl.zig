//! The one place that posts integers to a Dart isolate port. Wraps the
//! function pointers from dart_api_dl.h (installed by Dart_InitializeApiDL)
//! so callers never touch the DL table directly.

const c = @cImport({
    @cInclude("dart_api_dl.h");
});

pub fn postInteger(port: i64, value: i64) void {
    if (port == 0) return;
    const post = c.Dart_PostInteger_DL orelse return;
    _ = post(port, value);
}
