//! IDs for server-to-client requests.
//!
//! These strings are matched again in `Server.handleResponse`, so the sender and
//! the response handler must agree on them. Keep both sides using these constants
//! to avoid silent drift.

/// `workspace/configuration` request sent by the server.
pub const configuration = "i_haz_configuration";

/// `workspace/applyEdit` request used by the autofix-on-save workaround.
pub const apply_edit = "apply_edit";

/// `workspace/semanticTokens/refresh` request.
pub const semantic_tokens_refresh = "semantic_tokens_refresh";

/// `workspace/inlayHint/refresh` request.
pub const inlay_hints_refresh = "inlay_hints_refresh";

/// `client/registerCapability` request IDs are `register-<method>`.
pub const register_prefix = "register-";
pub const register_format = register_prefix ++ "{s}";

/// Work-done-progress request IDs start with this prefix; the suffix identifies the task.
pub const progress_prefix = "s2c-wdp-";
