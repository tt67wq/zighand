# Vendored fx sources (Apache-2.0)

The following files are copied from the fx project
(https://github.com/vercel/fx, commit 2f3379336), Copyright 2025 Vercel, Inc.,
licensed under the Apache License, Version 2.0. Local modifications are
limited to import-path rewrites and replacing product-module hooks with
local stand-ins (fuzz_stubs.zig, layout.zig, session_id.zig); the logic is
unchanged.

| local file | fx origin |
| --- | --- |
| display_width.zig | src/core/shared/display_width.zig |
| unicode_display_data.zig | src/core/shared/unicode_display_data.zig |
| text_utils.zig | src/core/shared/text_utils.zig |
| ascii_case.zig | src/core/shared/ascii_case.zig |
| testing_allocator.zig | src/core/shared/testing_allocator.zig |
| vt_engine.zig | src/core/terminal/engine.zig |
| vt_contracts.zig | src/core/terminal/contracts.zig |
| sequences.zig | src/ui/terminal/terminal.zig |

A copy of the Apache-2.0 license is at LICENSE-APACHE-2.0 in this directory.
