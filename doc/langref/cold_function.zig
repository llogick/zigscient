fn abort() noreturn {
    @branchHint(.cold);
    while (true) {}
}

// syntax
