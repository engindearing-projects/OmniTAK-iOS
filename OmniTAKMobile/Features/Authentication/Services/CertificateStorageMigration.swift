//
//  CertificateStorageMigration.swift
//  OmniTAKMobile
//
//  Certificates belong in the keychain. The app's Documents folder is shown in the Files
//  app and is part of every backup, so a client certificate file there can be copied off
//  the phone, and a data package's preference file there carries the certificate
//  passwords with it.
//
//  Builds up to 2.49.0 left both in Documents: the certificate enrollment screen kept a copy
//  of each .p12 it downloaded in Documents/Certificates, and an imported data package was
//  stored whole under Documents/DataPackages. Nothing writes them there any more. This
//  removes what those builds left behind. A client certificate that a saved server names is
//  put in the keychain first when the keychain does not have it; a file that no saved
//  password opens is removed without that, because no connection could use it either.
//

import Foundation
import Security
import os

// MARK: - Whether saved data can be read

/// Between a restart of the phone and its first unlock, nothing the app has saved can be
/// read, and the saved servers and certificates read as "none". That is not the same as
/// there being none, so nothing here may be decided on it.
enum ProtectedData {

    /// The app's own preferences file: it holds the saved servers and the certificate list.
    static var preferencesFile: URL? {
        guard let identifier = Bundle.main.bundleIdentifier,
              let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else {
            return nil
        }
        return library.appendingPathComponent("Preferences/\(identifier).plist")
    }

    /// Whether what the app has saved can be read right now. A preferences file that does not
    /// exist means nothing has been saved, which can be relied on. One that exists and will
    /// not open means the phone has not been unlocked since it started.
    static func isReadable(preferencesFile: URL? = ProtectedData.preferencesFile,
                           fileManager: FileManager = .default) -> Bool {
        guard let file = preferencesFile else { return false }
        guard fileManager.fileExists(atPath: file.path) else { return true }
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            _ = try handle.read(upToCount: 1)
            return true
        } catch {
            return false
        }
    }
}

// MARK: - The certificate store, as the move sees it

/// The part of the certificate store the move needs. `CertificateManager` is the real one. The
/// tests use a stand-in, so they can say what the keychain holds and whether the phone is locked.
protocol CertificateVault {
    /// What is saved under that name: loadable now, saved but not readable now (the phone is
    /// locked), or absent.
    func storedState(ofCertificateNamed name: String) -> StoredCertificateState
    /// Gives the certificate saved under that name the protection that lets a connection load
    /// it with the phone locked. False when that could not be done now.
    func makeCertificateReadableAfterFirstUnlock(named name: String) -> Bool
    /// Saves a .p12 under that name. Throws `CertificateError.invalidCertificate` when the
    /// password does not open it, and another error when the keychain refuses it.
    func saveCertificate(name: String, serverURL: String, username: String, p12Data: Data, password: String) throws
    /// The same change of protection for every saved certificate. False when any could not be
    /// changed now.
    @discardableResult
    func makeStoredItemsReadableAfterFirstUnlock() -> Bool
    /// Whether the keychain holds an identity under that label. CSR enrollment and data package
    /// import store one, and a connection finds it by label.
    func hasIdentity(labelled label: String) -> Bool
    /// Stores the identity in a .p12 under that label. Throws
    /// `CertificateError.invalidCertificate` when the password does not open it or it holds no
    /// key, and another error when the keychain refuses it.
    func storeIdentity(fromP12 data: Data, password: String, label: String) throws
}

extension CertificateManager: CertificateVault {
    func hasIdentity(labelled label: String) -> Bool {
        resolveCSREnrolledSecIdentity(label: label) != nil
    }

    func storeIdentity(fromP12 data: Data, password: String, label: String) throws {
        guard CertificateImportPipeline.parseIdentity(data, password: password) != nil else {
            throw CertificateError.invalidCertificate
        }
        do {
            _ = try CertificateImportPipeline().directImport(data, password: password, label: label)
        } catch {
            throw CertificateError.keychainError(error.localizedDescription)
        }
    }
}

// MARK: - The move

enum CertificateStorageMigration {

    /// What one run did.
    struct Report: Equatable {
        /// Certificate files removed from Documents/Certificates.
        var removedCertificateFiles: [String] = []
        /// Certificates that were only in a file and went into the keychain before the file was
        /// removed.
        var movedIntoKeychain: [String] = []
        /// Files left for the next run, because the keychain could not be read or written just
        /// now (the phone is locked).
        var waiting: [String] = []
        /// Files and folders removed from stored data packages.
        var removedPackageItems = 0
        /// Whether every saved certificate is readable after the first unlock.
        var storeIsReadableAfterFirstUnlock = false

        /// Nothing is left for another run.
        var isComplete: Bool { waiting.isEmpty && storeIsReadableAfterFirstUnlock }
    }

    // MARK: When it runs

    /// What this launch has done about the move.
    enum Progress: Equatable {
        case notRun
        /// Done, at this launch or an earlier one. Nothing runs again.
        case finished
        /// It ran and left files for later: the keychain could not be read with the phone
        /// locked. It runs again when the app comes to the front.
        case waiting
        /// The phone had not been unlocked since it started, so saved data could not be read.
        /// Nothing was touched, and nothing will be until the next launch.
        case notThisLaunch
    }

    private(set) static var progress: Progress = .notRun

    private static let finishedKey = "certificate_storage_move_finished_v1"

    /// Whether the move has finished on this phone. Once it has, a certificate file in
    /// Documents is never read again (see `DirectTCPSender.loadClientCertificate`).
    static func hasFinished(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: finishedKey)
    }

    /// The app calls this first thing at launch, before anything can dial a server.
    static func runAtLaunch() {
        progress = launch(defaults: .standard, protectedDataIsReadable: ProtectedData.isReadable(), run: runOnTheAppsOwnStores)
    }

    /// The app calls this when it comes to the front, where the phone is unlocked. It does
    /// something only after a launch that left files waiting.
    static func runAgainIfWaiting() {
        guard progress == .waiting else { return }
        progress = launch(defaults: .standard, protectedDataIsReadable: ProtectedData.isReadable(), run: runOnTheAppsOwnStores)
    }

    /// Whether to run, and what to remember afterwards. Apart from the app's own stores, so the
    /// rule can be tested: `run` is not called, and so no store is opened, when the move has
    /// finished or when saved data cannot be read.
    static func launch(defaults: UserDefaults, protectedDataIsReadable: @autoclosure () -> Bool, run: () -> Report) -> Progress {
        if hasFinished(defaults: defaults) { return .finished }
        guard protectedDataIsReadable() else { return .notThisLaunch }
        let report = run()
        guard report.isComplete else { return .waiting }
        defaults.set(true, forKey: finishedKey)
        return .finished
    }

    private static func runOnTheAppsOwnStores() -> Report {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let report = run(documents: documents,
                         servers: ServerManager.shared.servers,
                         passwordsNotRead: ServerManager.shared.serversWhosePasswordsWereNotRead,
                         vault: CertificateManager.shared)
        let removed = report.removedCertificateFiles.count
        let moved = report.movedIntoKeychain.count
        let packageItems = report.removedPackageItems
        let waiting = report.waiting.count
        Logger.authEnrollment.info("Certificate storage move: \(removed, privacy: .public) files removed, \(moved, privacy: .public) put in the keychain first, \(packageItems, privacy: .public) package items removed, \(waiting, privacy: .public) waiting")
        return report
    }

    /// One run over a Documents folder. The caller has made sure that saved data can be read:
    /// `servers` is taken to be the whole list, and a file that none of them names is removed.
    ///
    /// `passwordsNotRead` names the servers whose passwords the keychain would not give when
    /// the list was loaded. Such a server has no password in memory, which says nothing about
    /// the one that is stored for it, so a file that only its password could open is left for
    /// the next run.
    @discardableResult
    static func run(documents: URL,
                    servers: [TAKServer],
                    passwordsNotRead: Set<UUID> = [],
                    vault: CertificateVault,
                    fileManager: FileManager = .default) -> Report {
        var report = Report()
        report.storeIsReadableAfterFirstUnlock = vault.makeStoredItemsReadableAfterFirstUnlock()
        moveCertificateFiles(in: documents, servers: servers, passwordsNotRead: passwordsNotRead,
                             vault: vault, fileManager: fileManager, report: &report)
        cleanStoredPackages(in: documents, servers: servers, passwordsNotRead: passwordsNotRead,
                            vault: vault, fileManager: fileManager, report: &report)
        return report
    }

    // MARK: Documents/Certificates

    /// The folder the certificate enrollment screen used to copy its downloads into.
    static func certificatesFolder(in documents: URL) -> URL {
        documents.appendingPathComponent("Certificates", isDirectory: true)
    }

    private enum Fate {
        /// Leave the file for the next run.
        case wait
        /// Remove the file. `movedIntoKeychain` when the keychain did not have it and it was
        /// saved there first.
        case remove(movedIntoKeychain: Bool)
    }

    private static func moveCertificateFiles(in documents: URL,
                                             servers: [TAKServer],
                                             passwordsNotRead: Set<UUID>,
                                             vault: CertificateVault,
                                             fileManager: FileManager,
                                             report: inout Report) {
        let folder = certificatesFolder(in: documents)
        guard let entries = try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            return
        }

        for file in entries where file.pathExtension.lowercased() == "p12" {
            let fileName = file.lastPathComponent
            let name = file.deletingPathExtension().lastPathComponent
            let fate = enrolledCertificateFate(of: file, named: name, servers: servers,
                                               passwordsNotRead: passwordsNotRead, vault: vault)
            if carryOut(fate, on: file, called: fileName, fileManager: fileManager, report: &report) {
                report.removedCertificateFiles.append(fileName)
            }
        }

        // The folder goes too, once it is known to be empty.
        if let left = try? fileManager.contentsOfDirectory(atPath: folder.path),
           left.allSatisfy({ $0 == ".DS_Store" }) {
            try? fileManager.removeItem(at: folder)
        }
    }

    /// Carries out a fate and notes in the report what was moved into the keychain and what
    /// is left waiting. True when the file is gone, for the caller to count where it belongs.
    private static func carryOut(_ fate: Fate, on file: URL, called name: String,
                                 fileManager: FileManager, report: inout Report) -> Bool {
        switch fate {
        case .wait:
            report.waiting.append(name)
            return false
        case .remove(let movedIntoKeychain):
            if movedIntoKeychain { report.movedIntoKeychain.append(name) }
            do {
                try fileManager.removeItem(at: file)
                return true
            } catch {
                report.waiting.append(name)
                return false
            }
        }
    }

    /// A file in Documents/Certificates. A connection looks for a certificate under a name in
    /// three places, in this order: the certificate store, a keychain identity with that label,
    /// then this file. So the file matters only when the first two have nothing.
    private static func enrolledCertificateFate(of file: URL,
                                                named name: String,
                                                servers: [TAKServer],
                                                passwordsNotRead: Set<UUID>,
                                                vault: CertificateVault) -> Fate {
        switch vault.storedState(ofCertificateNamed: name) {
        case .loadable:
            // The certificate store has it. The file goes once that copy can be read with the
            // phone locked as well; until then the file is what a re-dial behind a locked
            // screen falls back on.
            return vault.makeCertificateReadableAfterFirstUnlock(named: name) ? .remove(movedIntoKeychain: false) : .wait
        case .unreadable:
            // The phone is locked, so there is no telling yet. The next run decides.
            return .wait
        case .absent:
            break
        }

        if vault.hasIdentity(labelled: name) {
            // A connection already loads that identity, ahead of any file. Saving the file into
            // the certificate store would put it ahead of the identity in use.
            return .remove(movedIntoKeychain: false)
        }

        let users = servers.filter { $0.certificateName == name }
        guard let server = users.first else {
            // No saved server names it: the copy of a truststore, or the certificate of a
            // server that has been deleted. Nothing can load it.
            return .remove(movedIntoKeychain: false)
        }

        // The file is all there is of a certificate a saved server uses, as on a phone restored
        // from a backup that did not carry the keychain. Into the keychain first, then it goes.
        guard let data = try? Data(contentsOf: file) else { return .wait }
        return storing(data, passwords: users.map { $0.certificatePassword ?? "" },
                       aPasswordWasNotRead: users.contains { passwordsNotRead.contains($0.id) }) { password in
            try vault.saveCertificate(name: name,
                                      serverURL: "https://\(server.host)",
                                      username: "enrolled-user",
                                      p12Data: data,
                                      password: password)
        }
    }

    /// Tries each saved password once. Stored with one of them: the file can go. No password
    /// opens it: no connection could have used it either, so it goes too. The keychain refuses
    /// it: nothing is lost by trying again at the next run.
    ///
    /// `aPasswordWasNotRead`: a server that names the file has passwords the keychain would not
    /// give when the list was loaded. Then "no password opens it" is not known, because the one
    /// that does may be the one that was not read, and the file waits for the next run.
    private static func storing(_ data: Data, passwords: [String], aPasswordWasNotRead: Bool,
                                with store: (String) throws -> Void) -> Fate {
        var tried: Set<String> = []
        for password in passwords where tried.insert(password).inserted {
            do {
                try store(password)
                return .remove(movedIntoKeychain: true)
            } catch CertificateError.invalidCertificate {
                continue
            } catch {
                return .wait
            }
        }
        return aPasswordWasNotRead ? .wait : .remove(movedIntoKeychain: false)
    }

    // MARK: Documents/DataPackages

    /// The names an imported package's own copy was stored under: "original" and the extension
    /// of the file that was imported, with no dot.
    private static let packageCopyNames: Set<String> = ["originalzip", "originaldpkg", "originaltak"]

    /// An imported package used to be stored whole in a folder named by its id: its certificate
    /// files under `certs`, its preference and config files (the certificate passwords are in
    /// those) under `configs`, and a copy of the package itself. The app reads none of them
    /// back. The overlays, icons and map caches of a package stay where they are, and so does
    /// any folder that is not a stored package.
    private static func cleanStoredPackages(in documents: URL,
                                            servers: [TAKServer],
                                            passwordsNotRead: Set<UUID>,
                                            vault: CertificateVault,
                                            fileManager: FileManager,
                                            report: inout Report) {
        let packages = documents.appendingPathComponent("DataPackages", isDirectory: true)
        guard let folders = try? fileManager.contentsOfDirectory(at: packages, includingPropertiesForKeys: nil) else {
            return
        }

        for folder in folders where UUID(uuidString: folder.lastPathComponent) != nil && isDirectory(folder, fileManager) {
            // Certificates first: a client certificate that a saved server names, and that the
            // keychain does not have, is stored there before its file goes.
            let certificates = folder.appendingPathComponent("certs", isDirectory: true)
            if let files = try? fileManager.contentsOfDirectory(at: certificates, includingPropertiesForKeys: nil) {
                for file in files {
                    let name = "\(folder.lastPathComponent)/certs/\(file.lastPathComponent)"
                    let fate = packageCertificateFate(of: file, servers: servers,
                                                      passwordsNotRead: passwordsNotRead, vault: vault)
                    if carryOut(fate, on: file, called: name, fileManager: fileManager, report: &report) {
                        report.removedPackageItems += 1
                    }
                }
                // The folder itself, once it is known to be empty.
                if let left = try? fileManager.contentsOfDirectory(atPath: certificates.path), left.isEmpty {
                    try? fileManager.removeItem(at: certificates)
                }
            }

            // Preference and config files and the package copy go whatever happened above: the
            // password a waiting certificate needs is the one saved with its server.
            var unwanted = [folder.appendingPathComponent("configs", isDirectory: true)]
            unwanted += packageCopyNames.map { folder.appendingPathComponent($0) }
            for item in unwanted where fileManager.fileExists(atPath: item.path) {
                if (try? fileManager.removeItem(at: item)) != nil {
                    report.removedPackageItems += 1
                }
            }
        }
    }

    /// A certificate file kept with a stored package. A connection never read these: a package's
    /// client certificate is loaded from the keychain identity under the file's base name.
    private static func packageCertificateFate(of file: URL, servers: [TAKServer],
                                               passwordsNotRead: Set<UUID>, vault: CertificateVault) -> Fate {
        // .pem, .crt and .cer hold certificates and no key.
        guard ["p12", "pfx"].contains(file.pathExtension.lowercased()) else {
            return .remove(movedIntoKeychain: false)
        }
        let label = file.deletingPathExtension().lastPathComponent
        let users = servers.filter { $0.certificateName == label }
        // No saved server names it as its client certificate (a truststore is in this case),
        // or its identity is in the keychain, where the import put it.
        guard !users.isEmpty, !vault.hasIdentity(labelled: label) else {
            return .remove(movedIntoKeychain: false)
        }
        // A saved server names it and the keychain has no such identity: a phone restored from
        // a backup that did not carry the keychain. This file is then all there is of it.
        guard let data = try? Data(contentsOf: file) else { return .wait }
        return storing(data, passwords: users.map { $0.certificatePassword ?? "" },
                       aPasswordWasNotRead: users.contains { passwordsNotRead.contains($0.id) }) { password in
            try vault.storeIdentity(fromP12: data, password: password, label: label)
        }
    }

    private static func isDirectory(_ url: URL, _ fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
