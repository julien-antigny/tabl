pub fn sum(values: []const u64) u64 {
    var total: u64 = 0;
    for (values) |value| {
        total += value;
    }
    return total;
}
