//! Public interface to the register bytecode.
//! In-memory instructions for the register machine.
//! A method enters with its receiver in R0 and its parameters in R1 onward.

pub const Register = u32;
pub const Symbol = u32;

pub const Send = struct {
    /// Written on successful return. May overlap the input window.
    dst: Register,
    /// The receiver is in base, followed by argc consecutive arguments.
    base: Register,
    /// The selector's symbol ID. The receiver determines which method is called.
    message: Symbol,
    argc: u32,
};

pub const SuperSend = struct {
    send: Send,
    /// The register holding the lexical superclass at which lookup begins.
    /// The receiver is still in send.base.
    start_class: Register,
};

const GlobalWrite = struct { name: Symbol, src: Register };

pub const Bytecode = union(enum) {
    load_const: struct { dst: Register, index: u32 },
    move: struct { dst: Register, src: Register },
    send: Send,
    send_super: SuperSend,

    /// Branch targets are instruction indices within the current function.
    jump: u32,
    /// Branches for false and nil.
    jump_if_false: struct { cond: Register, target: u32 },
    ret: Register,

    load_global_object: Register,
    get_global: struct { dst: Register, name: Symbol },
    define_global: GlobalWrite,
    set_global: GlobalWrite,
    get_upvalue: struct { dst: Register, index: u32 },
    set_upvalue: struct { index: u32, src: Register },
    /// Close open upvalues for registers at or above this register.
    close_upvalues: Register,
    make_closure: struct { dst: Register, function: u32 },
    make_class: struct { dst: Register, name: Symbol, superclass: ?Register },
    define_method: struct { class: Register, message: Symbol, closure: Register },
};
