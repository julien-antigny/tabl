pub const CacheError = error{
    OutOfMemory,
    Unreadable,
    NotFound,
    Undeletable,
};
