//! The memory entities live in: pages of 64 KiB, which every table of entity state draws on.

const pages = @import("storage").system.Pages(64 * 1024);

pub const Pages = pages;
pub const page_bytes = pages.page_bytes;
pub const Pool = pages.Pool;
pub const Array = pages.Array;
pub const IndexSet = pages.IndexSet;
