//! Built-in middleware facade re-exporting standard middleware modules (L5).
//!
//! All global cross-cutting concerns (`request_id`, `logger`, `Cors`, `recover`) compose
//! uniformly inside `wing.initApp`'s single middleware tuple; per-route `RouteOptions`
//! (`max_body_bytes` and `timeout`) are enforced natively on matched endpoints.

const std = @import("std");
const logger_mod = @import("middleware/logger.zig");
const request_id_mod = @import("middleware/request_id.zig");
const cors_mod = @import("middleware/cors.zig");
const recover_mod = @import("middleware/recover.zig");

pub const Logger = logger_mod.Logger;
pub const logger = logger_mod.logger;
pub const LoggerWith = logger_mod.LoggerWith;
pub const loggerWith = logger_mod.loggerWith;
pub const AccessLog = logger_mod.AccessLog;

pub const RequestId = request_id_mod.RequestId;
pub const request_id = request_id_mod.request_id;
pub const RequestIdWith = request_id_mod.RequestIdWith;
pub const requestIdWith = request_id_mod.requestIdWith;
pub const isValidRequestId = request_id_mod.isValidRequestId;

pub const Cors = cors_mod.Cors;
pub const CorsError = cors_mod.CorsError;

pub const Recover = recover_mod.Recover;
pub const RecoverDefault = recover_mod.RecoverDefault;
pub const recover = recover_mod.recover;
pub const recover_default = recover_mod.recover_default;

test {
    std.testing.refAllDecls(logger_mod);
    std.testing.refAllDecls(request_id_mod);
    std.testing.refAllDecls(cors_mod);
    std.testing.refAllDecls(recover_mod);
}
