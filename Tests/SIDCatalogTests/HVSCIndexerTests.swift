import XCTest
@testable import SIDCatalog

final class HVSCIndexerTests: XCTestCase {

    /// Builds a synthetic HVSC tree in a temp dir using the gitignored Commando
    /// fixture, then indexes it end-to-end. Skips when the fixture isn't present.
    func testIndexesSyntheticHVSCTree() async throws {
        let fixture = URL(fileURLWithPath: "Tests/Fixtures/Commando.sid")
        guard FileManager.default.fileExists(atPath: fixture.path) else {
            throw XCTSkip("Tests/Fixtures/Commando.sid not present (gitignored)")
        }

        // Lay out a minimal HVSC root: <tmp>/MUSICIANS/H/Hubbard_Rob/Commando.sid
        // plus DOCUMENTS/Songlengths.md5 with one matching entry.
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("hvsc-test-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }

        let tunePath = root.appendingPathComponent("MUSICIANS/H/Hubbard_Rob/Commando.sid")
        try fm.createDirectory(at: tunePath.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: fixture, to: tunePath)

        // Commando's HVSC#68+ MD5, computed via libsidplayfp in Phase 1.
        let songlengths = """
            ; HVSC fake songlengths
            ; /MUSICIANS/H/Hubbard_Rob/Commando.sid
            6d019ecba831a9f853675aac29a61c10=3:05 0:55 1:01
            """
        let docs = root.appendingPathComponent("DOCUMENTS")
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        try songlengths.write(to: docs.appendingPathComponent("Songlengths.md5"),
                              atomically: true, encoding: .utf8)

        let source = HVSCSource(root: root)
        try source.validate()

        let db = try CatalogDB()
        let indexer = HVSCIndexer()
        let inserted = try await indexer.reindex(source: source, into: db)

        XCTAssertEqual(inserted, 1)
        XCTAssertEqual(try db.count(), 1)

        // Hit the real metadata path: PSID parser extracted the right fields,
        // and libsidplayfp's MD5 matched the songlengths entry.
        let row = try XCTUnwrap(try db.tune(path: "MUSICIANS/H/Hubbard_Rob/Commando.sid"))
        XCTAssertEqual(row.title, "Commando")
        XCTAssertEqual(row.author, "Rob Hubbard")
        XCTAssertEqual(row.clock, "PAL")
        XCTAssertEqual(row.model, "6581")
        XCTAssertEqual(row.songs, 19)
        XCTAssertEqual(row.md5, "6d019ecba831a9f853675aac29a61c10")
        XCTAssertEqual(row.defaultLengthMs, 185_000)  // 3:05

        // Songlengths array stored.
        let lens = try db.lengths(tuneId: row.id!)
        XCTAssertEqual(lens.map(\.durationMs), [185_000, 55_000, 61_000])

        // FTS5 search reaches the row.
        let hits = try db.search("hubbard")
        XCTAssertEqual(hits.first?.id, row.id)
    }

    /// Re-indexing must keep tune ids stable so playlist and play-history
    /// references (which key on tune id) survive. Regression for the old
    /// clear-and-reinsert behaviour that silently emptied both.
    func testReindexPreservesPlaylistAndHistory() async throws {
        let path = "MUSICIANS/H/Hubbard_Rob/Commando.sid"
        let root = try makeSyntheticRoot(relPaths: [path])
        defer { try? FileManager.default.removeItem(at: root) }

        let source = HVSCSource(root: root)
        let db = try CatalogDB()
        let indexer = HVSCIndexer()

        _ = try await indexer.reindex(source: source, into: db)
        let firstID = try XCTUnwrap(try db.tune(path: path)?.id)

        // User state keyed on the tune id.
        let playlist = try db.createPlaylist(name: "Mix")
        try db.addToPlaylist(playlistId: playlist.id!, tuneId: firstID)
        try db.recordPlay(tuneId: firstID)

        // Re-index the unchanged tree.
        _ = try await indexer.reindex(source: source, into: db)

        let secondID = try XCTUnwrap(try db.tune(path: path)?.id)
        XCTAssertEqual(secondID, firstID, "re-index must preserve tune ids")
        XCTAssertEqual(try db.playlistTracks(id: playlist.id!).compactMap(\.id), [firstID],
                       "playlist membership must survive a re-index")
        XCTAssertEqual(try db.recentlyPlayed().compactMap(\.id), [firstID],
                       "play history must survive a re-index")
    }

    /// A file that disappears between indexes is dropped; survivors keep their
    /// ids, and the cascaded playlist removal is re-densified so removal-by-
    /// index still targets the right row.
    func testReindexDropsRemovedFilesAndRepacksPlaylist() async throws {
        let gone = "MUSICIANS/H/Hubbard_Rob/Commando_Old.sid"
        let keep = "MUSICIANS/H/Hubbard_Rob/Commando.sid"
        let root = try makeSyntheticRoot(relPaths: [gone, keep])
        defer { try? FileManager.default.removeItem(at: root) }

        let source = HVSCSource(root: root)
        let db = try CatalogDB()
        let indexer = HVSCIndexer()

        _ = try await indexer.reindex(source: source, into: db)
        XCTAssertEqual(try db.count(), 2)
        let goneID = try XCTUnwrap(try db.tune(path: gone)?.id)
        let keepID = try XCTUnwrap(try db.tune(path: keep)?.id)

        // Playlist: removed tune at position 0, survivor at position 1.
        let pl = try db.createPlaylist(name: "Mix")
        try db.addToPlaylist(playlistId: pl.id!, tuneId: goneID)
        try db.addToPlaylist(playlistId: pl.id!, tuneId: keepID)

        // Delete one file, then re-index.
        try FileManager.default.removeItem(at: root.appendingPathComponent(gone))
        _ = try await indexer.reindex(source: source, into: db)

        XCTAssertEqual(try db.count(), 1)
        XCTAssertNil(try db.tune(path: gone), "removed file should be dropped")
        XCTAssertEqual(try db.tune(path: keep)?.id, keepID, "survivor id must be stable")
        XCTAssertEqual(try db.playlistTracks(id: pl.id!).compactMap(\.id), [keepID])

        // Survivor must have been re-packed from position 1 to position 0;
        // removing position 0 should empty the playlist. (If positions still
        // had a gap, position 0 wouldn't exist and the survivor would remain.)
        try db.removeFromPlaylist(playlistId: pl.id!, position: 0)
        XCTAssertTrue(try db.playlistTracks(id: pl.id!).isEmpty,
                      "playlist positions must be re-densified after a cascade")
    }

    /// A file that still exists but fails to parse on a later pass (corrupt,
    /// transient read error) must NOT be deleted from the catalog — only
    /// confirmed-absent files are dropped. Regression for re-index silently
    /// cascading such tunes out of playlists and play history.
    func testReindexKeepsTuneWhenFileFailsToParse() async throws {
        let path = "MUSICIANS/H/Hubbard_Rob/Commando.sid"
        let root = try makeSyntheticRoot(relPaths: [path])
        defer { try? FileManager.default.removeItem(at: root) }

        let source = HVSCSource(root: root)
        let db = try CatalogDB()
        let indexer = HVSCIndexer()

        _ = try await indexer.reindex(source: source, into: db)
        let id = try XCTUnwrap(try db.tune(path: path)?.id)

        // Corrupt the file in place so the header parse fails (bad magic).
        try Data("garbage, not a SID".utf8)
            .write(to: root.appendingPathComponent(path))
        _ = try await indexer.reindex(source: source, into: db)

        XCTAssertEqual(try db.tune(path: path)?.id, id,
                       "a parse failure must not delete a previously indexed tune")
    }

    /// Builds a synthetic HVSC root with the Commando fixture copied to each of
    /// `relPaths`, plus a matching DOCUMENTS/Songlengths.md5. Skips when the
    /// gitignored fixture isn't present.
    private func makeSyntheticRoot(relPaths: [String]) throws -> URL {
        let fixture = URL(fileURLWithPath: "Tests/Fixtures/Commando.sid")
        guard FileManager.default.fileExists(atPath: fixture.path) else {
            throw XCTSkip("Tests/Fixtures/Commando.sid not present (gitignored)")
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("hvsc-test-\(UUID().uuidString)")
        for rel in relPaths {
            let dest = root.appendingPathComponent(rel)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: fixture, to: dest)
        }
        let songlengths = """
            ; HVSC fake songlengths
            6d019ecba831a9f853675aac29a61c10=3:05 0:55 1:01
            """
        let docs = root.appendingPathComponent("DOCUMENTS")
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        try songlengths.write(to: docs.appendingPathComponent("Songlengths.md5"),
                              atomically: true, encoding: .utf8)
        return root
    }

    // MARK: - Archive extraction

    /// HVSC #86 switched to PPMd and BCJ2, which broke the download. Each
    /// archive holds the same two-file synthetic tree, packed with one of them.
    func testExtractsCompressionMethodsUsedByHVSC() throws {
        var tune = Data("PSID".utf8)
        for _ in 0..<40 {
            tune.append(contentsOf: [0xE8, 1, 2, 0, 0, 0x0F, 0x84, 3, 0, 0, 0, 0x90])
        }
        for (method, archive) in [("PPMd", Self.ppmdArchive), ("BCJ2", Self.bcj2Archive)] {
            let out = try extract(archive)
            defer { try? FileManager.default.removeItem(at: out.deletingLastPathComponent()) }
            let root = try HVSCDownloader.locateHVSCRoot(under: out)
            XCTAssertEqual(root.lastPathComponent, "C64Music", method)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("MUSICIANS/Tune.sid")), tune, method)
            XCTAssertEqual(
                try String(contentsOf: root.appendingPathComponent("DOCUMENTS/Songlengths.md5"), encoding: .utf8),
                "[Database]\n; /MUSICIANS/Tune.sid\n", method
            )
        }
    }

    func testExtractionRejectsDamagedArchives() throws {
        var damaged = try XCTUnwrap(Data(base64Encoded: Self.ppmdArchive, options: .ignoreUnknownCharacters))
        damaged[60] ^= 0xFF  // inside the packed data, past the 32-byte header
        XCTAssertThrowsError(try extract(damaged.base64EncodedString()))
        XCTAssertThrowsError(try extract(Data("not an archive".utf8).base64EncodedString()))
    }

    /// The archive's only entry is "../evil.txt".
    func testExtractionRejectsPathsOutsideDestination() throws {
        XCTAssertThrowsError(try extract(Self.escapingArchive)) { error in
            XCTAssertEqual(error as? HVSCError, .extractionFailed("rejected unsafe path: ../evil.txt"))
        }
    }

    /// Unpacks into `<unique temp dir>/out`. On failure, checks that nothing
    /// was written beside `out` and cleans up.
    private func extract(_ base64: String) throws -> URL {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("hvsc-extract-\(UUID().uuidString)")
        let out = work.appendingPathComponent("out")
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        let archive = work.appendingPathComponent("test.7z")
        do {
            try XCTUnwrap(Data(base64Encoded: base64, options: .ignoreUnknownCharacters)).write(to: archive)
            try HVSCDownloader.extractArchive(at: archive, into: out)
            return out
        } catch {
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: work.path).sorted(), ["out", "test.7z"])
            try? fm.removeItem(at: work)
            throw error
        }
    }

    private static let ppmdArchive = """
        N3q8ryccAAT8cjFj9AAAAAAAAAAiAAAAAAAAANBcK+4AWuguRfRc7SY80dzcjcBpFvmWMaDZ9v1EsQbrJXo/IUcWMiu8UaVmYwfz
        JMRM05Ggj+wAAAAAAACBMweuD9FqxaCgkKB3sP76/VBDE7yePTF62ZCfZUUAkhyVvGOYb4QP7+SDfNQ1DnRtbcBQsWuQsPNXqyj8
        Zl7Mp+BPGfGmL0c1K+lUvt827MVfdnbjnJukU/HIjt7rYca3noJg2c6fWSkjthpZ8IB/jTfUnGydF6AS7lYdPqIqduyxjEWwo2kK
        JpLF9TFK8qL8gJOxLuX2pbKMHdyQb0jRQtudAPlne4SW39t17e6Gx7mIvXG0q4rAAAAAFwY3AQmAvQAHCwEAASMDAQEFXQAQAAAM
        gWIKAdy3BzEAAA==
        """

    private static let bcj2Archive = """
        N3q8ryccAAQiAfFgZwEAAAAAAAAjAAAAAAAAAAo1hM8ALZEIiXo4aiz4AmfO19SYQpUhCl5hV3j8B3mfOzUMqYA5cxqMGRWtiUUb
        33+oKdo05ppbQqKVpG4AKsAAAFUJco3Ax3ArtgAAAAAAAABoC0DZA4hbS6E3yq2Hi2VFJm3Z5ivqcE5Fy1mF4/NkuxuEQ5ah5E64
        oKDfjoMZmxX/ySafN2KoZTZoLMep4Ypqc3y3AAAAgTMHrm3CI6E6jKCKFEy9uv8qoHDd7DnbjUYFULvM72UZ660u3bxmnD09f6cO
        vnKcLvi+b3ojQ9QPCpQ74PffGcwUIBjj9CTUGqzuspmnlNaOLgJC+YVEs5wJtft9bGWAt68C9X1r9lgYr7o1+lNWElrnP08SiDW8
        gqOFFrQiQmDglsNydi5mCVKGyaGaGQdA5nR1WwGe31vXkNAcb0xmMNodXuJ7H7ZKPeOlIhJVpgTdDrF67j1EEoBhyuyONc6IQGlB
        4HYcEIG/Ob75gjRAFkAAABcGgJIBCYDVAAcLAQABIwMBAQVdABAAAAyBkgoBi2fH9gAA
        """

    private static let escapingArchive = """
        N3q8ryccAAO13t8RDwAAAAAAAABuAAAAAAAAACphgr4AMp2JVl6w8N7///17cAABBAYAAQkPAAcLAQABIwMBAQVdAACAAAwFAAgK
        AXrNP7cAAAUBERkALgAuAC8AZQB2AGkAbAAuAHQAeAB0AAAAFAoBAMtxec/Mmd0BEgoBAMtxec/Mmd0BEwoBALhwec/Mmd0BFQYB
        ACCApIEAAA==
        """
}
