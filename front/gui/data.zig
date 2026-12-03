const std = @import("std");

const tabl = @import("tabl");

/// Les données affichées par la GUI : vide à la création, rempli par `load`.
pub const Data = struct {
    result: ?tabl.PreviewResult = null,
    /// Augmente à chaque chargement réussi : la grille s'en sert pour
    /// repartir d'un état neuf (largeurs, défilement) avec un nouveau fichier.
    version: usize = 0,

    /// Lit les premières lignes du fichier, à la place des données déjà chargées.
    /// En cas d'échec, les données précédentes sont gardées et `diagnostics`
    /// explique pourquoi.
    pub fn load(
        self: *Data,
        io: std.Io,
        gpa: std.mem.Allocator,
        path: []const u8,
        size: usize,
        diagnostics: *tabl.diagnostic.Diagnostics,
    ) !void {
        var reader = tabl.CsvReader.new(io, gpa, std.Io.Dir.cwd(), path);
        defer reader.close();

        const result = try tabl.Preview.new(reader.reader()).run(
            size,
            gpa,
            diagnostics,
        );

        self.free();
        self.result = result;
        self.version += 1;
    }

    pub fn deinit(self: *Data) void {
        self.free();
    }

    fn free(self: *Data) void {
        if (self.result) |result| result.deinit();
        self.result = null;
    }
};
