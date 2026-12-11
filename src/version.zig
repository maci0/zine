//! Zine version string.
//!
//! Single source of truth, kept in step with `build.zig.zon` `.version`
//! (the build fails when they disagree). Imported by every entry point.

pub const string = "0.12.0";
