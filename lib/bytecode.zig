//! Public interface to the register bytecode.

const impl = @import("bytecode/bytecode.zig");

pub const Compiler = @import("bytecode/Compiler.zig");
pub const Register = impl.Register;
pub const Symbol = impl.Symbol;
pub const Send = impl.Send;
pub const SuperSend = impl.SuperSend;
pub const Bytecode = impl.Bytecode;
