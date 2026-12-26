//! Safe PostgreSQL `COPY ... FROM stdin` text-format stream parser and
//! data-only partitioned JSONL projector.
//!
//! Archive SQL outside `COPY` blocks is ignored and never executed.
const parser = @import("parser.zig");
const projector = @import("projector.zig");

pub const IdentifierError = parser.IdentifierError;
pub const ValueError = parser.ValueError;
pub const HeaderError = parser.HeaderError;
pub const StreamError = parser.StreamError;
pub const CopyHeader = parser.CopyHeader;
pub const Row = parser.Row;
pub const TableEnd = parser.TableEnd;
pub const Event = parser.Event;
pub const Stream = parser.Stream;
pub const parseIdentifier = parser.parseIdentifier;
pub const decodeCopyValue = parser.decodeCopyValue;
pub const parseCopyHeader = parser.parseCopyHeader;
pub const forEachRow = parser.forEachRow;

pub const default_part_limit_bytes = projector.default_part_limit_bytes;
pub const default_file_mode = projector.default_file_mode;
pub const DisallowedTablePolicy = projector.DisallowedTablePolicy;
pub const TableRule = projector.TableRule;
pub const RowTransformFn = projector.RowTransformFn;
pub const ProjectorConfig = projector.ProjectorConfig;
pub const StreamOptions = projector.StreamOptions;
pub const Projector = projector.Projector;
pub const ProjectOptions = projector.ProjectOptions;
pub const PartFile = projector.PartFile;
pub const TableCount = projector.TableCount;
pub const Projection = projector.Projection;
pub const ProjectError = projector.ProjectError;
pub const project = projector.project;

test {
    _ = parser;
    _ = projector;
}
