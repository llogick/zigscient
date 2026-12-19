const Underaligned = extern struct { a: u32, b: u64 align(4) };

extern var push: Underaligned addrspace(.push_constant);

comptime {
    _ = &push;
}

// test_error=address space
// target=spirv64-vulkan
