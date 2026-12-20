//! Compile-time gating for test-hook instrumentation.
//!
//! Unit tests enable hooks via `builtin.is_test`; the integration harness
//! enables them via the `test_hooks` build option while keeping
//! `builtin.is_test` false, so production behavior (build-system check,
//! runtime selection, analysis checks) stays unchanged in the harness.
//!
//! This gate is comptime: when false, hook types, fields, and call sites
//! are compiled out with no trace. When true, hooks exist but stay inert —
//! each is a nullable pointer/event/counter that defaults to unset and only
//! test code installs — so flipping the gate alone changes no behavior.

const builtin = @import("builtin");
const build_options = @import("build_options");

pub const enabled: bool = builtin.is_test or build_options.test_hooks;
