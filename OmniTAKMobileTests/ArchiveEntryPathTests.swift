//
//  ArchiveEntryPathTests.swift
//  OmniTAKMobileTests
//
//  An archive names its own files, and an icon pack's manifest names the pack and its
//  images. Those names come from whoever made the file. A name such as "../x" or "/x"
//  points outside the folder the file is unpacked into, so none of them may be used as a
//  place to write without being checked.
//

import XCTest
@testable import OmniTAK

/// The rule itself: which names stay inside the folder they are resolved under.
final class ContainedPathTests: XCTestCase {

    private let folder = URL(fileURLWithPath: "/tmp/unpack/here", isDirectory: true)

    func testOrdinaryNamesStayInside() {
        for name in ["a.txt", "dir/a.txt", "./a.txt", "a..b.txt", "dir/sub/a.txt", "..a", "a..", "C:\\dir\\a.txt"] {
            XCTAssertTrue(ContainedPath.isSafe(name), "\(name) was refused")
            let url = ContainedPath.url(for: name, in: folder)
            XCTAssertNotNil(url, "\(name) was refused")
            XCTAssertTrue(url?.path.hasPrefix("/tmp/unpack/here/") ?? false, "\(name) resolved to \(url?.path ?? "nil")")
        }
        XCTAssertEqual(ContainedPath.url(for: "dir/a.txt", in: folder)?.path, "/tmp/unpack/here/dir/a.txt")
    }

    func testNamesThatPointOutsideAreRefused() {
        for name in ["", "..", "../a", "dir/../../a", "dir/../a", "a/..", "/etc/hosts", "/", "//a",
                     "..\\a", "dir\\..\\..\\a", "\\a", "a\u{0}b", "./", "////"] {
            XCTAssertFalse(ContainedPath.isSafe(name), "\(name.debugDescription) was accepted")
            XCTAssertNil(ContainedPath.url(for: name, in: folder), "\(name.debugDescription) was resolved")
        }
    }

    func testANameForOneFileOrFolder() {
        for name in ["pack", "a.b", "00000000-0000-0000-0000-000000000000", "..a"] {
            XCTAssertTrue(ContainedPath.isSingleName(name), "\(name) was refused")
        }
        for name in ["", ".", "..", "a/b", "../a", "/a", "a\\b", "a/"] {
            XCTAssertFalse(ContainedPath.isSingleName(name), "\(name.debugDescription) was accepted")
        }
    }

    /// The zip reader leaves out an entry whose name points outside, and says so, so no
    /// caller is ever handed such a name.
    func testTheZipReaderLeavesOutEntriesThatPointOutside() throws {
        let data = Data("x".utf8)
        let archive = try XCTUnwrap(ZipArchive(data: TestZip.archive([
            (name: "ok.kml", data: data),
            (name: "../evil.kml", data: data),
            (name: "/absolute.kml", data: data),
            (name: "dir/fine.kml", data: data),
        ])))

        XCTAssertEqual(archive.entries.map(\.fileName), ["ok.kml", "dir/fine.kml"])
        XCTAssertEqual(archive.rejectedEntryNames, ["../evil.kml", "/absolute.kml"])
    }

    func testAnOrdinaryArchiveHasNothingLeftOut() throws {
        let archive = try XCTUnwrap(ZipArchive(data: TestZip.archive([(name: "doc.kml", data: Data("x".utf8))])))

        XCTAssertEqual(archive.rejectedEntryNames, [])
    }
}

final class ArchiveEntryPathTests: XCTestCase {

    private var sandbox: URL!
    /// Files a test expects NOT to appear. Removed afterwards, so a failing run leaves nothing.
    private var mustNotExist: [URL] = []

    override func setUpWithError() throws {
        sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArchiveEntryPathTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
    }

    override func tearDown() {
        mustNotExist.forEach { try? FileManager.default.removeItem(at: $0) }
        mustNotExist = []
        try? FileManager.default.removeItem(at: sandbox)
        super.tearDown()
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func writeZip(_ entries: [(name: String, data: Data)]) throws -> URL {
        let url = sandbox.appendingPathComponent("incoming-\(UUID().uuidString).zip")
        try TestZip.archive(entries).write(to: url)
        return url
    }

    /// A package with one ordinary file and one that climbs out of the package.
    private func packageThatClimbsOut(marker: String) throws -> URL {
        try writeZip([
            (name: "overlay.kml", data: CertificateFixtures.overlayKML),
            (name: "../\(marker)", data: CertificateFixtures.overlayKML),
        ])
    }

    // MARK: Data packages

    func testADataPackageThatNamesAFileOutsideItselfIsRefused() async throws {
        let documents = sandbox.appendingPathComponent("Documents")
        let manager = DataPackageManager(documentsDirectory: documents, importServerFiles: { _ in })
        let marker = "escaped-\(UUID().uuidString).kml"
        // The package is unpacked into PackageExtraction/<id>/, so "../<marker>" is here.
        let landed = FileManager.default.temporaryDirectory.appendingPathComponent("PackageExtraction/\(marker)")
        mustNotExist.append(landed)

        do {
            _ = try await manager.importPackage(from: try packageThatClimbsOut(marker: marker))
            XCTFail("a package that names a file outside itself was imported")
        } catch {
            XCTAssertTrue(error is DataPackageError, "unexpected error: \(error)")
        }

        XCTAssertFalse(exists(landed), "a file was written outside the folder the package was unpacked into")
        XCTAssertTrue(manager.packages.isEmpty, "the refused package was recorded")
        let stored = (try? FileManager.default.subpathsOfDirectory(atPath: documents.appendingPathComponent("DataPackages").path)) ?? []
        XCTAssertEqual(stored, [], "part of the refused package was stored")
    }

    @MainActor
    func testTheServerImportRefusesSuchAPackageToo() async throws {
        let marker = "escaped-\(UUID().uuidString).kml"
        // The server import unpacks into <temporary folder>/<id>/.
        let landed = FileManager.default.temporaryDirectory.appendingPathComponent(marker)
        mustNotExist.append(landed)

        do {
            try await DataPackageImportManager().importPackage(from: try packageThatClimbsOut(marker: marker)) { _ in }
            XCTFail("a package that names a file outside itself was imported")
        } catch {
            // refused
        }

        XCTAssertFalse(exists(landed), "a file was written outside the folder the package was unpacked into")
    }

    func testAnAbsolutePathIsRefusedAsWell() async throws {
        let documents = sandbox.appendingPathComponent("Documents")
        let manager = DataPackageManager(documentsDirectory: documents, importServerFiles: { _ in })
        let target = sandbox.appendingPathComponent("absolute-\(UUID().uuidString).kml")
        mustNotExist.append(target)
        let package = try writeZip([
            (name: "overlay.kml", data: CertificateFixtures.overlayKML),
            (name: target.path, data: CertificateFixtures.overlayKML),
        ])

        do {
            _ = try await manager.importPackage(from: package)
            XCTFail("a package that names an absolute path was imported")
        } catch {
            XCTAssertTrue(error is DataPackageError, "unexpected error: \(error)")
        }
        XCTAssertFalse(exists(target))
    }

    // MARK: KMZ

    func testAKMZThatNamesAFileOutsideItselfIsRefused() {
        let kmz = TestZip.archive([
            (name: "doc.kml", data: CertificateFixtures.overlayKML),
            (name: "../evil.png", data: Data([0x89, 0x50, 0x4E, 0x47])),
        ])

        XCTAssertThrowsError(try KMZHandler.extractKML(from: kmz))
    }

    func testKMZResourcesAreNotWrittenOutsideTheirFolder() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let overlay = "ArchiveEntryPathTests-\(UUID().uuidString).kmz"
        let marker = "escaped-\(UUID().uuidString).png"
        // Resources go to KMLResources/<overlay>/, so "../<marker>" is here.
        let landed = documents.appendingPathComponent("KMLResources/\(marker)")
        mustNotExist += [landed, documents.appendingPathComponent("KMLResources/\(overlay)")]

        XCTAssertThrowsError(try KMZHandler.saveResources(["../\(marker)": Data([0x89, 0x50, 0x4E, 0x47])], forKML: overlay))

        XCTAssertFalse(exists(landed), "a KMZ resource was written outside its folder")
    }

    // MARK: Icon packs

    private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    func testAnIconPackImageCannotBeWrittenOutsideThePacksFolder() throws {
        let uid = "archive-entry-test-\(UUID().uuidString)"
        let marker = "escaped-\(UUID().uuidString).png"
        let manifest = """
            <iconset uid="\(uid)" name="Test" version="1">
              <icon name="Good" filename="Ground/good.png"/>
              <icon name="Bad" filename="../\(marker)"/>
            </iconset>
            """
        let pack = try writeZip([
            (name: "iconset.xml", data: Data(manifest.utf8)),
            (name: "Ground/good.png", data: png),
            (name: marker, data: png),
        ])
        let packFolder = IconPackRegistry.shared.packDirectory(for: uid)
        // Images go to iconpacks/<uid>/, so "../<marker>" is here.
        let landed = packFolder.deletingLastPathComponent().appendingPathComponent(marker)
        mustNotExist.append(landed)
        defer {
            _ = IconPackRegistry.shared.remove(uid: uid)
            try? FileManager.default.removeItem(at: packFolder)
        }

        guard case .success(let imported) = IconPackImporter.importZip(at: pack) else {
            return XCTFail("the pack was not imported")
        }

        XCTAssertEqual(imported.icons.map(\.name), ["Good"], "an image whose name climbs out of the pack was kept")
        XCTAssertFalse(exists(landed), "an icon was written outside the pack's folder")
        XCTAssertTrue(exists(packFolder.appendingPathComponent("Ground/good.png")), "the ordinary icon was not stored")
    }

    func testAnIconPackWhoseIdIsAPathIsRefused() throws {
        let marker = "escaped-\(UUID().uuidString)"
        let uid = "../\(marker)"
        let manifest = """
            <iconset uid="\(uid)" name="Test" version="1">
              <icon name="Good" filename="good.png"/>
            </iconset>
            """
        let pack = try writeZip([
            (name: "iconset.xml", data: Data(manifest.utf8)),
            (name: "good.png", data: png),
        ])
        // A pack's folder is iconpacks/<uid>/, so this id points beside the iconpacks folder.
        let landed = IconPackRegistry.shared.packDirectory(for: "x").deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(marker)
        mustNotExist.append(landed)
        defer { _ = IconPackRegistry.shared.remove(uid: uid) }

        if case .success = IconPackImporter.importZip(at: pack) {
            XCTFail("a pack whose id is a path was imported")
        }

        XCTAssertFalse(exists(landed), "a folder was made outside the icon pack store")
        XCTAssertFalse(IconPackRegistry.shared.allPacks().contains { $0.uid == uid }, "the refused pack was registered")
    }
}
